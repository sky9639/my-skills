#!/usr/bin/env python3
"""
Zero-dependency on-demand LAN mobile speed & room probe server.
Python 3.8+ standard library only.

Usage:
  python3 mobile_probe.py [--port 0] [--timeout 300] [--out /tmp/home_net_mobile_probe.json] [--qr-png /tmp/home_net_mobile_probe_qr.png] [--no-qr]
"""

from __future__ import annotations

import argparse
import html
import json
import os
import platform
import secrets
import shutil
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
import urllib.parse
import zlib
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Dict, List, Optional, Tuple


# ---------------------------------------------------------------------------
# Pure-Python ISO/IEC 18004 QR Code Encoder (Byte mode, ECC Level L, V2..V6)
# ---------------------------------------------------------------------------

_QR_SPECS: Dict[int, Tuple[int, int, int, int, List[int]]] = {
    # version: (size, total_codewords, ec_codewords_per_block, num_blocks, alignment_positions)
    # Level L specs from ISO/IEC 18004 Table 9
    2: (25, 44, 10, 1, [6, 18]),
    3: (29, 70, 15, 1, [6, 22]),
    4: (33, 100, 20, 1, [6, 26]),
    5: (37, 134, 26, 1, [6, 30]),
    6: (41, 172, 18, 2, [6, 34]),
}

# Precompute GF(256) exp/log tables with primitive polynomial 0x11D
_GF_EXP = [0] * 512
_GF_LOG = [0] * 256
_x = 1
for _i in range(255):
    _GF_EXP[_i] = _x
    _GF_LOG[_x] = _i
    _x <<= 1
    if _x & 0x100:
        _x ^= 0x11D
for _i in range(255, 512):
    _GF_EXP[_i] = _GF_EXP[_i - 255]


def _gf_mul(a: int, b: int) -> int:
    if a == 0 or b == 0:
        return 0
    return _GF_EXP[_GF_LOG[a] + _GF_LOG[b]]


def _rs_generator_poly(degree: int) -> List[int]:
    poly = [1]
    for i in range(degree):
        # multiply poly by (x + alpha^i)
        next_poly = [0] * (len(poly) + 1)
        factor = _GF_EXP[i]
        for j, coef in enumerate(poly):
            next_poly[j] ^= coef
            next_poly[j + 1] ^= _gf_mul(coef, factor)
        poly = next_poly
    return poly


def _rs_remainder(data: List[int], ec_len: int) -> List[int]:
    gen = _rs_generator_poly(ec_len)
    buf = list(data) + [0] * ec_len
    for i in range(len(data)):
        coef = buf[i]
        if coef != 0:
            for j in range(1, len(gen)):
                buf[i + j] ^= _gf_mul(gen[j], coef)
    return buf[len(data) :]


def _encode_qr_codewords(payload: bytes) -> Tuple[int, List[int]]:
    n = len(payload)
    chosen_ver: Optional[int] = None
    for ver in sorted(_QR_SPECS):
        _, total_cw, ec_cw, blocks, _ = _QR_SPECS[ver]
        data_cw = total_cw - ec_cw * blocks
        # Byte mode header: 4 bits mode (0100) + 8 bits length = 12 bits -> 2 bytes overhead (plus 4-bit terminator)
        if n + 2 <= data_cw:
            chosen_ver = ver
            break
    if chosen_ver is None:
        raise ValueError(f"Payload too long for V2-V6 Level L QR encoder ({n} bytes)")

    _, total_cw, ec_cw, num_blocks, _ = _QR_SPECS[chosen_ver]
    data_cw_total = total_cw - ec_cw * num_blocks

    bits: List[int] = []

    def push_bits(val: int, count: int) -> None:
        for shift in range(count - 1, -1, -1):
            bits.append((val >> shift) & 1)

    push_bits(0b0100, 4)  # Byte mode
    push_bits(n, 8)       # 8-bit char count for V1..V9
    for b in payload:
        push_bits(b, 8)

    max_bits = data_cw_total * 8
    term_len = min(4, max_bits - len(bits))
    push_bits(0, term_len)
    while len(bits) % 8 != 0:
        bits.append(0)

    data_bytes: List[int] = []
    for i in range(0, len(bits), 8):
        byte_val = 0
        for j in range(8):
            byte_val = (byte_val << 1) | bits[i + j]
        data_bytes.append(byte_val)

    pad_bytes = (0xEC, 0x11)
    idx = 0
    while len(data_bytes) < data_cw_total:
        data_bytes.append(pad_bytes[idx % 2])
        idx += 1

    # Split into blocks and compute Reed-Solomon EC codewords
    base_len, extra = divmod(data_cw_total, num_blocks)
    data_blocks: List[List[int]] = []
    ec_blocks: List[List[int]] = []
    offset = 0
    for b_idx in range(num_blocks):
        blen = base_len + (1 if b_idx >= num_blocks - extra else 0)
        blk = data_bytes[offset : offset + blen]
        offset += blen
        data_blocks.append(blk)
        ec_blocks.append(_rs_remainder(blk, ec_cw))

    final_cw: List[int] = []
    max_data_len = max(len(b) for b in data_blocks)
    for i in range(max_data_len):
        for blk in data_blocks:
            if i < len(blk):
                final_cw.append(blk[i])
    for i in range(ec_cw):
        for ec in ec_blocks:
            final_cw.append(ec[i])

    return chosen_ver, final_cw


def _format_bits(ecc_bits: int, mask_id: int) -> int:
    # ecc_bits for L = 0b01
    data = (ecc_bits << 3) | mask_id
    rem = data << 10
    gen = 0b10100110111
    for shift in range(4, -1, -1):
        if rem & (1 << (shift + 10)):
            rem ^= gen << shift
    raw = (data << 10) | rem
    return raw ^ 0x5412


def _build_qr_matrix(text: str) -> List[List[int]]:
    ver, codewords = _encode_qr_codewords(text.encode("utf-8"))
    size, _, _, _, align_pos = _QR_SPECS[ver]

    # matrix: -1 unset, 0 light, 1 dark
    grid = [[-1] * size for _ in range(size)]
    is_func = [[False] * size for _ in range(size)]

    def set_func(r: int, c: int, val: int) -> None:
        if 0 <= r < size and 0 <= c < size:
            grid[r][c] = val
            is_func[r][c] = True

    def place_finder(top: int, left: int) -> None:
        for r in range(-1, 8):
            for c in range(-1, 8):
                rr, cc = top + r, left + c
                if not (0 <= rr < size and 0 <= cc < size):
                    continue
                if r in (-1, 7) or c in (-1, 7):
                    set_func(rr, cc, 0)
                elif r in (0, 6) or c in (0, 6) or (2 <= r <= 4 and 2 <= c <= 4):
                    set_func(rr, cc, 1)
                else:
                    set_func(rr, cc, 0)

    place_finder(0, 0)
    place_finder(0, size - 7)
    place_finder(size - 7, 0)

    # Alignment patterns
    for ar in align_pos:
        for ac in align_pos:
            if is_func[ar][ac]:
                continue
            for dr in range(-2, 3):
                for dc in range(-2, 3):
                    val = 1 if (abs(dr) == 2 or abs(dc) == 2 or (dr == 0 and dc == 0)) else 0
                    set_func(ar + dr, ac + dc, val)

    # Timing patterns
    for i in range(8, size - 8):
        val = 1 if i % 2 == 0 else 0
        if not is_func[6][i]:
            set_func(6, i, val)
        if not is_func[i][6]:
            set_func(i, 6, val)

    # Dark module & reserve format info areas
    set_func(size - 8, 8, 1)
    for i in range(9):
        if i != 6:
            is_func[8][i] = True
            is_func[i][8] = True
    for i in range(8):
        is_func[8][size - 1 - i] = True
        is_func[size - 1 - i][8] = True

    # Convert codewords to bit stream (+ remainder bits for V2..V6: 7 remainder bits)
    bitstream: List[int] = []
    for cw in codewords:
        for shift in range(7, -1, -1):
            bitstream.append((cw >> shift) & 1)
    rem_bits = 7 if 2 <= ver <= 6 else 0
    bitstream.extend([0] * rem_bits)

    # Zig-zag placement of data bits
    data_coords: List[Tuple[int, int]] = []
    col = size - 1
    upward = True
    while col > 0:
        if col == 6:
            col -= 1
        rows = range(size - 1, -1, -1) if upward else range(size)
        for row in rows:
            for dc in (0, -1):
                cc = col + dc
                if not is_func[row][cc]:
                    data_coords.append((row, cc))
        upward = not upward
        col -= 2

    for idx, (r, c) in enumerate(data_coords):
        grid[r][c] = bitstream[idx] if idx < len(bitstream) else 0

    def mask_cond(mask_id: int, r: int, c: int) -> bool:
        if mask_id == 0:
            return (r + c) % 2 == 0
        if mask_id == 1:
            return r % 2 == 0
        if mask_id == 2:
            return c % 3 == 0
        if mask_id == 3:
            return (r + c) % 3 == 0
        if mask_id == 4:
            return ((r // 2) + (c // 3)) % 2 == 0
        if mask_id == 5:
            return ((r * c) % 2 + (r * c) % 3) == 0
        if mask_id == 6:
            return (((r * c) % 2) + ((r * c) % 3)) % 2 == 0
        return (((r + c) % 2) + ((r * c) % 3)) % 2 == 0

    def apply_mask_and_format(mask_id: int) -> List[List[int]]:
        m = [row[:] for row in grid]
        for r, c in data_coords:
            if mask_cond(mask_id, r, c):
                m[r][c] ^= 1
        fmt = _format_bits(0b01, mask_id)
        # Format bits placed from bit 14 (MSB) down to bit 0 (LSB)
        # Top-left horizontal & vertical
        h_coords = [0, 1, 2, 3, 4, 5, 7, 8]
        for i, c in enumerate(h_coords):
            m[8][c] = (fmt >> (14 - i)) & 1
        v_coords = [7, 5, 4, 3, 2, 1, 0]
        for i, r in enumerate(v_coords):
            m[r][8] = (fmt >> (6 - i)) & 1
        # Bottom-left vertical (bits 14..8)
        for i in range(7):
            m[size - 1 - i][8] = (fmt >> (14 - i)) & 1
        # Top-right horizontal (bits 7..0)
        for i in range(8):
            m[8][size - 8 + i] = (fmt >> (7 - i)) & 1
        return m

    def penalty_score(m: List[List[int]]) -> int:
        score = 0
        # Rule 1: runs of >= 5 same color
        for r in range(size):
            run = 1
            for c in range(1, size):
                if m[r][c] == m[r][c - 1]:
                    run += 1
                    if run == 5:
                        score += 3
                    elif run > 5:
                        score += 1
                else:
                    run = 1
        for c in range(size):
            run = 1
            for r in range(1, size):
                if m[r][c] == m[r - 1][c]:
                    run += 1
                    if run == 5:
                        score += 3
                    elif run > 5:
                        score += 1
                else:
                    run = 1
        # Rule 2: 2x2 blocks
        for r in range(size - 1):
            for c in range(size - 1):
                s = m[r][c] + m[r][c + 1] + m[r + 1][c] + m[r + 1][c + 1]
                if s in (0, 4):
                    score += 3
        # Rule 4: dark ratio balance
        dark = sum(sum(row) for row in m)
        pct = (dark * 100) // (size * size)
        score += (abs(pct - 50) // 5) * 10
        return score

    best_matrix = None
    best_score = 10**9
    for mid in range(8):
        cand = apply_mask_and_format(mid)
        sc = penalty_score(cand)
        if sc < best_score:
            best_score = sc
            best_matrix = cand
    assert best_matrix is not None
    return best_matrix


def render_qr_terminal(matrix: List[List[int]], quiet: int = 2) -> str:
    size = len(matrix)
    padded_size = size + quiet * 2
    padded = [[0] * padded_size for _ in range(padded_size)]
    for r in range(size):
        for c in range(size):
            padded[r + quiet][c + quiet] = matrix[r][c]

    lines: List[str] = []
    # Half-block rendering: light=white background / dark=black module
    # Note: terminals are usually dark-mode; invert visually (1 -> space/dark module, 0 -> white module)
    # Using standard black-on-white QR appearance so phone cameras in both light & dark terminal themes scan cleanly:
    # 0 (light module) = white pixel (██ / ▀ / ▄), 1 (dark module) = black pixel
    for r in range(0, padded_size, 2):
        row_chars: List[str] = []
        for c in range(padded_size):
            top_light = padded[r][c] == 0
            bot_light = (padded[r + 1][c] == 0) if (r + 1 < padded_size) else True
            if top_light and bot_light:
                row_chars.append("█")
            elif top_light and not bot_light:
                row_chars.append("▀")
            elif not top_light and bot_light:
                row_chars.append("▄")
            else:
                row_chars.append(" ")
        lines.append("".join(row_chars))
    return "\n".join(lines)


def write_qr_png(matrix: List[List[int]], out_path: str, scale: int = 8, quiet: int = 4) -> None:
    size = len(matrix)
    img_mod = size + quiet * 2
    px = img_mod * scale

    raw_rows = bytearray()
    for mr in range(img_mod):
        row_bytes = bytearray(1 + px)  # filter type 0 + grayscale 8-bit pixels
        row_bytes[0] = 0
        for mc in range(img_mod):
            is_dark = (
                quiet <= mr < quiet + size
                and quiet <= mc < quiet + size
                and matrix[mr - quiet][mc - quiet] == 1
            )
            val = 0 if is_dark else 255
            start = 1 + mc * scale
            for k in range(scale):
                row_bytes[start + k] = val
        for _ in range(scale):
            raw_rows.extend(row_bytes)

    def png_chunk(chunk_type: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(chunk_type + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + chunk_type + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", px, px, 8, 0, 0, 0, 0)
    idat = zlib.compress(bytes(raw_rows), level=6)
    png_data = (
        b"\x89PNG\r\n\x1a\n"
        + png_chunk(b"IHDR", ihdr)
        + png_chunk(b"IDAT", idat)
        + png_chunk(b"IEND", b"")
    )
    Path(out_path).write_bytes(png_data)


# ---------------------------------------------------------------------------
# Host LAN IP & Link Type Detection
# ---------------------------------------------------------------------------


def _is_lan_ipv4(ip: str) -> bool:
    try:
        parts = [int(p) for p in ip.split(".")]
        if len(parts) != 4 or any(p < 0 or p > 255 for p in parts):
            return False
    except ValueError:
        return False
    a, b = parts[0], parts[1]
    if a == 10:
        return True
    if a == 172 and 16 <= b <= 31:
        return True
    if a == 192 and b == 168:
        return True
    return False


def detect_lan_ip() -> str:
    sys_name = platform.system()
    # 1. On macOS, prefer default route interface (avoids TUN/Clash 198.18.x.x fake-IP)
    if sys_name == "Darwin":
        try:
            route_out = subprocess.check_output(
                ["route", "-n", "get", "-inet", "default"],
                stderr=subprocess.DEVNULL,
                text=True,
                timeout=2,
            )
            for line in route_out.splitlines():
                parts = line.strip().split(":", 1)
                if len(parts) == 2 and parts[0].strip() == "interface":
                    iface = parts[1].strip()
                    ip = subprocess.check_output(
                        ["ipconfig", "getifaddr", iface],
                        stderr=subprocess.DEVNULL,
                        text=True,
                        timeout=2,
                    ).strip()
                    if _is_lan_ipv4(ip):
                        return ip
        except Exception:
            pass

    # 2. Try probing LAN gateway ranges first (avoids public/TUN routing), then public fallback
    for probe_ip in ("192.168.31.1", "192.168.1.1", "192.168.0.1", "10.0.0.1", "223.5.5.5"):
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sock.settimeout(0.5)
            sock.connect((probe_ip, 80))
            ip = sock.getsockname()[0]
            if _is_lan_ipv4(ip):
                return ip
        except OSError:
            pass
        finally:
            sock.close()
    try:
        ip = socket.gethostbyname(socket.gethostname())
        if _is_lan_ipv4(ip):
            return ip
    except OSError:
        pass
    return "127.0.0.1"


def detect_host_link() -> Dict[str, str]:
    sys_name = platform.system()
    info = {
        "os": sys_name,
        "interface": "unknown",
        "link_type": "unknown",  # wired | wifi | unknown
        "link_label": "未知接入方式（若主机本身连 Wi-Fi，测得为双无线叠加速度）",
    }
    try:
        if sys_name == "Darwin":
            route_out = subprocess.check_output(
                ["route", "-n", "get", "-inet", "default"],
                stderr=subprocess.DEVNULL,
                text=True,
                timeout=2,
            )
            iface = ""
            for line in route_out.splitlines():
                parts = line.strip().split(":", 1)
                if len(parts) == 2 and parts[0].strip() == "interface":
                    iface = parts[1].strip()
                    break
            if iface:
                info["interface"] = iface
                hw_out = subprocess.check_output(
                    ["networksetup", "-listallhardwareports"],
                    stderr=subprocess.DEVNULL,
                    text=True,
                    timeout=2,
                )
                wifi_devs = set()
                lines = hw_out.splitlines()
                for idx, line in enumerate(lines):
                    if "Hardware Port: Wi-Fi" in line or "Hardware Port: AirPort" in line:
                        if idx + 1 < len(lines) and "Device:" in lines[idx + 1]:
                            wifi_devs.add(lines[idx + 1].split(":", 1)[1].strip())
                if iface in wifi_devs:
                    info["link_type"] = "wifi"
                    info["link_label"] = f"主机当前连 Wi-Fi ({iface})：结果为双无线叠加，适合做各房间相对对比"
                elif iface.startswith(("en", "bridge")):
                    info["link_type"] = "wired"
                    info["link_label"] = f"主机当前为有线直连 ({iface})：测得即为纯手机 Wi-Fi 真实吞吐"
        elif sys_name == "Linux":
            route_out = subprocess.check_output(
                ["ip", "route", "get", "223.5.5.5"],
                stderr=subprocess.DEVNULL,
                text=True,
                timeout=2,
            )
            tokens = route_out.split()
            if "dev" in tokens:
                iface = tokens[tokens.index("dev") + 1]
                info["interface"] = iface
                if Path(f"/sys/class/net/{iface}/wireless").exists():
                    info["link_type"] = "wifi"
                    info["link_label"] = f"主机当前连 Wi-Fi ({iface})：适合做各房间相对对比"
                else:
                    info["link_type"] = "wired"
                    info["link_label"] = f"主机当前为有线直连 ({iface})：测得即为纯手机 Wi-Fi 真实吞吐"
    except Exception:
        pass
    return info


# ---------------------------------------------------------------------------
# Embedded Mobile HTML5 Speed & Room Probe Page
# ---------------------------------------------------------------------------

_HTML_TEMPLATE = """<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no" />
  <title>家庭内网 Wi-Fi 实测探针</title>
  <style>
    :root {
      --bg: #0b1120;
      --card: #131c31;
      --border: #23304d;
      --text: #f1f5f9;
      --muted: #94a3b8;
      --accent: #38bdf8;
      --good: #22c55e;
      --warn: #f59e0b;
      --bad: #ef4444;
    }
    * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
    body {
      margin: 0;
      padding: 14px;
      font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", "Helvetica Neue", sans-serif;
      background: var(--bg);
      color: var(--text);
      line-height: 1.45;
    }
    .wrap { max-width: 520px; margin: 0 auto; }
    .banner {
      display: none;
      background: #422006;
      border: 1px solid #d97706;
      color: #fde68a;
      border-radius: 10px;
      padding: 10px 12px;
      font-size: 13px;
      margin-bottom: 12px;
    }
    .card {
      background: var(--card);
      border: 1px solid var(--border);
      border-radius: 14px;
      padding: 14px;
      margin-bottom: 12px;
    }
    h1 { font-size: 18px; margin: 0 0 6px 0; }
    .sub { font-size: 12.5px; color: var(--muted); }
    .badge {
      display: inline-block;
      margin-top: 8px;
      padding: 5px 9px;
      border-radius: 8px;
      font-size: 12px;
      background: #172554;
      color: #93c5fd;
      border: 1px solid #1d4ed8;
    }
    .badge.wifi {
      background: #451a03;
      color: #fcd34d;
      border-color: #b45309;
    }
    .rooms { display: flex; flex-wrap: wrap; gap: 8px; margin: 10px 0 8px; }
    .pill {
      border: 1px solid var(--border);
      background: #0f172a;
      color: var(--text);
      border-radius: 999px;
      padding: 6px 12px;
      font-size: 13px;
      cursor: pointer;
    }
    .pill.active {
      background: #0284c7;
      border-color: #38bdf8;
      font-weight: 600;
    }
    input[type="text"], input[type="number"] {
      width: 100%;
      background: #0f172a;
      border: 1px solid var(--border);
      color: var(--text);
      border-radius: 8px;
      padding: 8px 10px;
      font-size: 14px;
    }
    .btn-row { display: grid; grid-template-columns: 1fr 1fr; gap: 10px; margin-top: 12px; }
    button.primary {
      background: linear-gradient(135deg, #0284c7, #2563eb);
      color: #fff;
      border: none;
      border-radius: 10px;
      padding: 12px 10px;
      font-size: 15px;
      font-weight: 600;
      cursor: pointer;
    }
    button.secondary {
      background: #1e293b;
      color: var(--text);
      border: 1px solid var(--border);
      border-radius: 10px;
      padding: 12px 10px;
      font-size: 14px;
      font-weight: 600;
      cursor: pointer;
    }
    button:disabled { opacity: 0.55; }
    .status { font-size: 13px; color: var(--accent); margin-top: 10px; min-height: 18px; }
    .metrics {
      display: grid;
      grid-template-columns: 1fr 1fr;
      gap: 10px;
      margin-top: 10px;
    }
    .metric {
      background: #0f172a;
      border: 1px solid var(--border);
      border-radius: 10px;
      padding: 10px;
    }
    .metric .label { font-size: 12px; color: var(--muted); }
    .metric .val { font-size: 22px; font-weight: 700; margin-top: 2px; }
    .metric .unit { font-size: 12px; color: var(--muted); font-weight: 400; margin-left: 2px; }
    .verdict {
      margin-top: 10px;
      padding: 9px 11px;
      border-radius: 10px;
      font-size: 13px;
      background: #0f172a;
      border: 1px solid var(--border);
    }
    canvas {
      width: 100%;
      height: 110px;
      background: #0f172a;
      border: 1px solid var(--border);
      border-radius: 10px;
      margin-top: 10px;
      display: block;
    }
    table { width: 100%; border-collapse: collapse; font-size: 12.5px; margin-top: 8px; }
    th, td { border-bottom: 1px solid var(--border); padding: 7px 4px; text-align: left; }
    th { color: var(--muted); font-weight: 500; }
    details summary { cursor: pointer; font-size: 13.5px; font-weight: 600; color: var(--accent); }
    .pub-grid { display: grid; grid-template-columns: 1fr 1fr 1fr; gap: 8px; margin: 10px 0; }
    a { color: var(--accent); text-decoration: none; }
  </style>
</head>
<body>
<div class="wrap">
  <div id="wxBanner" class="banner">
    检测到正在使用微信内置浏览器：为避免内置容器限流或拦截下载流，建议点击右上角「… → 在浏览器 / Safari 中打开」再测速。
  </div>

  <div class="card">
    <h1>家庭内网 Wi-Fi 实测探针</h1>
    <div class="sub">只测「手机 ↔ 家里这台电脑」的局域网纯链路速度与抖动，不走宽带与代理。</div>
    <div id="hostBadge" class="badge __HOST_BADGE_CLASS__">__HOST_LABEL__</div>
  </div>

  <div class="card">
    <div style="font-size:13.5px;font-weight:600;">1. 选择当前所在位置</div>
    <div class="rooms" id="roomPills">
      <button class="pill active" data-room="主路由旁">主路由旁</button>
      <button class="pill" data-room="客厅">客厅</button>
      <button class="pill" data-room="卧室">卧室</button>
      <button class="pill" data-room="书房">书房</button>
      <button class="pill" data-room="卫生间">卫生间</button>
    </div>
    <input id="customRoom" type="text" placeholder="或手动输入点位名称（如：次卧床头）" />

    <div class="btn-row">
      <button id="btnRun" class="primary">一键测内网 (~8秒)</button>
      <button id="btnWalk" class="secondary">走动延迟监测</button>
    </div>
    <div id="statusText" class="status">准备就绪。建议先在「主路由旁」测一次基准，再去卡顿房间复测。</div>

    <div class="metrics">
      <div class="metric"><div class="label">内网下载</div><div class="val" id="mDown">--<span class="unit">Mbps</span></div></div>
      <div class="metric"><div class="label">内网上传</div><div class="val" id="mUp">--<span class="unit">Mbps</span></div></div>
      <div class="metric"><div class="label">空闲延迟 / 抖动</div><div class="val" id="mPing">--<span class="unit">ms</span></div></div>
      <div class="metric"><div class="label">下载时负载延迟</div><div class="val" id="mLoad">--<span class="unit">ms</span></div></div>
    </div>
    <div id="verdictBox" class="verdict" style="display:none;"></div>
  </div>

  <div class="card" id="walkCard" style="display:none;">
    <div style="font-size:13.5px;font-weight:600;">走动延迟实时曲线（每 0.4 秒采样）</div>
    <div id="walkStats" class="sub" style="margin-top:4px;">拿着手机从客厅走到目标房间，观察是否跳红或断流。</div>
    <canvas id="walkCanvas" width="460" height="110"></canvas>
  </div>

  <div class="card">
    <div style="font-size:13.5px;font-weight:600;">2. 多房间实测对比（自动回传给 AI）</div>
    <table>
      <thead><tr><th>位置</th><th>下载</th><th>上传</th><th>空闲/负载延迟</th></tr></thead>
      <tbody id="historyBody"><tr><td colspan="4" style="color:#94a3b8;">暂无记录</td></tr></tbody>
    </table>
  </div>

  <div class="card">
    <details>
      <summary>可选：补充外网测速结果做「内网 vs 宽带」对比</summary>
      <div class="sub" style="margin-top:8px;">
        若需同机比对公网速度，可用浏览器打开无广告测速：
        <a href="https://test.ustc.edu.cn" target="_blank" rel="noopener">中科大测速网</a> /
        <a href="https://speed.cloudflare.com" target="_blank" rel="noopener">Cloudflare</a>，
        测完可顺手记在下方一并传回：
      </div>
      <div class="pub-grid">
        <input id="pubDown" type="number" step="0.1" placeholder="公网下载 Mbps" />
        <input id="pubUp" type="number" step="0.1" placeholder="公网上传 Mbps" />
        <input id="pubPing" type="number" step="1" placeholder="公网延迟 ms" />
      </div>
      <button id="btnSavePub" class="secondary" style="width:100%;">保存公网参考数据</button>
    </details>
  </div>
</div>

<script>
(() => {
  const BASE = "__BASE_PATH__";
  const HOST_LINK_TYPE = "__HOST_LINK_TYPE__";

  if (/MicroMessenger/i.test(navigator.userAgent)) {
    document.getElementById("wxBanner").style.display = "block";
  }

  let selectedRoom = "主路由旁";
  document.querySelectorAll("#roomPills .pill").forEach(btn => {
    btn.addEventListener("click", () => {
      document.querySelectorAll("#roomPills .pill").forEach(b => b.classList.remove("active"));
      btn.classList.add("active");
      selectedRoom = btn.dataset.room;
      document.getElementById("customRoom").value = "";
    });
  });

  function currentRoom() {
    const c = document.getElementById("customRoom").value.trim();
    return c || selectedRoom;
  }

  const sleep = ms => new Promise(r => setTimeout(r, ms));

  async function singlePing() {
    const t0 = performance.now();
    const res = await fetch(`${BASE}/api/ping?t=${Date.now()}_${Math.random()}`, { cache: "no-store" });
    if (!res.ok) throw new Error("ping failed");
    await res.text();
    return performance.now() - t0;
  }

  function stats(arr) {
    if (!arr.length) return { min: 0, avg: 0, max: 0, jitter: 0 };
    const s = [...arr].sort((a, b) => a - b);
    const avg = s.reduce((a, b) => a + b, 0) / s.length;
    let diffSum = 0;
    for (let i = 1; i < arr.length; i++) diffSum += Math.abs(arr[i] - arr[i - 1]);
    const jitter = arr.length > 1 ? diffSum / (arr.length - 1) : 0;
    return {
      min: +s[0].toFixed(1),
      avg: +avg.toFixed(1),
      max: +s[s.length - 1].toFixed(1),
      jitter: +jitter.toFixed(1)
    };
  }

  // Safari-safe streaming download over ~3.8s, discarding first 0.5s slow-start
  async function measureDownload() {
    const controller = new AbortController();
    const totalMs = 3800;
    const warmupMs = 500;
    const tStart = performance.now();
    let countedBytes = 0;
    let warmupEndedAt = null;
    let running = true;
    const loadedPings = [];

    const pingTimer = setInterval(async () => {
      if (!running) return;
      try {
        const ms = await singlePing();
        loadedPings.push(ms);
      } catch (_) {}
    }, 280);

    const stopTimer = setTimeout(() => {
      running = false;
      controller.abort();
    }, totalMs);

    async function worker() {
      while (running) {
        try {
          const res = await fetch(`${BASE}/api/download?bytes=16777216&r=${Math.random()}`, {
            cache: "no-store",
            signal: controller.signal
          });
          const reader = res.body.getReader();
          while (running) {
            const { done, value } = await reader.read();
            if (done) break;
            const now = performance.now();
            if (now - tStart >= warmupMs) {
              if (warmupEndedAt === null) warmupEndedAt = now;
              countedBytes += value.byteLength;
            }
          }
        } catch (err) {
          if (!running) break;
        }
      }
    }

    await Promise.all([worker(), worker(), worker(), worker()]);
    clearTimeout(stopTimer);
    clearInterval(pingTimer);
    const elapsedSec = Math.max(0.5, (performance.now() - (warmupEndedAt || tStart + warmupMs)) / 1000);
    const mbps = +((countedBytes * 8) / (elapsedSec * 1e6)).toFixed(1);
    return { mbps, loaded: stats(loadedPings) };
  }

  // Upload test with pre-allocated 2MB chunk (no per-loop allocations)
  const uploadChunk = new Uint8Array(2 * 1024 * 1024);
  for (let off = 0; off < uploadChunk.length; off += 65536) {
    crypto.getRandomValues(uploadChunk.subarray(off, off + 65536));
  }

  async function measureUpload() {
    const controller = new AbortController();
    const totalMs = 3000;
    const tStart = performance.now();
    let totalBytes = 0;
    let running = true;

    const stopTimer = setTimeout(() => {
      running = false;
      controller.abort();
    }, totalMs);

    async function worker() {
      while (running) {
        try {
          const res = await fetch(`${BASE}/api/upload?r=${Math.random()}`, {
            method: "POST",
            body: uploadChunk,
            signal: controller.signal,
            cache: "no-store"
          });
          if (res.ok) totalBytes += uploadChunk.byteLength;
        } catch (_) {
          if (!running) break;
        }
      }
    }

    await Promise.all([worker(), worker()]);
    clearTimeout(stopTimer);
    const elapsedSec = Math.max(0.5, (performance.now() - tStart) / 1000);
    return +((totalBytes * 8) / (elapsedSec * 1e6)).toFixed(1);
  }

  function renderVerdict(down, up, idle, loaded) {
    const box = document.getElementById("verdictBox");
    box.style.display = "block";
    const delta = +(loaded.avg - idle.avg).toFixed(1);
    let msg = "";
    if (down < 65) {
      msg = `当前点位内网下载仅 ${down} Mbps：极可能粘在 2.4GHz 频段或隔墙过厚，手机无线侧已成瓶颈。`;
    } else if (down < 180) {
      msg = `当前点位内网 ${down} Mbps：可满足 4K 视频，但千兆宽带跑不满；对比主路由旁结果即可判断是否穿墙掉速。`;
    } else {
      msg = `当前点位内网 ${down} Mbps（上传 ${up} Mbps）：手机局域网 Wi-Fi 吞吐充足${HOST_LINK_TYPE === "wifi" ? "（注意主机也连 Wi-Fi，实际单跳能力通常更高）" : ""}。`;
    }
    if (delta > 35 || loaded.max > 80) {
      msg += ` 负载时延迟飙升 +${delta} ms（峰值 ${loaded.max} ms），游戏/通话在并发下载时易 460ms 卡顿。`;
    }
    box.textContent = msg;
  }

  function renderHistory(rows) {
    const tb = document.getElementById("historyBody");
    if (!rows || !rows.length) return;
    tb.innerHTML = rows.map(r => {
      if (r.kind === "walk") {
        return `<tr><td>${r.room} (走动)</td><td colspan="2">采样 ${r.samples} 次 / 尖刺 ${r.spikes} 次</td><td>${r.idle_avg_ms} / 峰值 ${r.max_ms} ms</td></tr>`;
      }
      if (r.kind === "public_ref") {
        return `<tr><td>外网对照 (${r.room})</td><td>${r.down_mbps || "-"} M</td><td>${r.up_mbps || "-"} M</td><td>${r.idle_avg_ms || "-"} ms</td></tr>`;
      }
      return `<tr><td>${r.room}</td><td>${r.down_mbps} M</td><td>${r.up_mbps} M</td><td>${r.idle_avg_ms} / ${r.loaded_avg_ms} ms</td></tr>`;
    }).join("");
  }

  async function saveReport(payload) {
    const res = await fetch(`${BASE}/api/report`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload)
    });
    if (res.ok) {
      const hist = await (await fetch(`${BASE}/api/results`, { cache: "no-store" })).json();
      renderHistory(hist.results || []);
    }
  }

  const btnRun = document.getElementById("btnRun");
  const btnWalk = document.getElementById("btnWalk");
  const statusEl = document.getElementById("statusText");

  btnRun.addEventListener("click", async () => {
    btnRun.disabled = true;
    btnWalk.disabled = true;
    const room = currentRoom();
    try {
      statusEl.textContent = `[${room}] 第 1/3 步：测量空闲延迟与抖动...`;
      const pings = [];
      for (let i = 0; i < 11; i++) {
        const ms = await singlePing();
        if (i > 0) pings.push(ms); // discard first warmup ping
        await sleep(60);
      }
      const idle = stats(pings);
      document.getElementById("mPing").innerHTML = `${idle.avg}<span class="unit">ms (抖动 ${idle.jitter})</span>`;

      statusEl.textContent = `[${room}] 第 2/3 步：测量内网下载与并发负载延迟...`;
      const dl = await measureDownload();
      document.getElementById("mDown").innerHTML = `${dl.mbps}<span class="unit">Mbps</span>`;
      document.getElementById("mLoad").innerHTML = `${dl.loaded.avg}<span class="unit">ms (峰值 ${dl.loaded.max})</span>`;

      statusEl.textContent = `[${room}] 第 3/3 步：测量内网上传速度...`;
      const upMbps = await measureUpload();
      document.getElementById("mUp").innerHTML = `${upMbps}<span class="unit">Mbps</span>`;

      renderVerdict(dl.mbps, upMbps, idle, dl.loaded);
      await saveReport({
        kind: "lan_speed",
        room,
        down_mbps: dl.mbps,
        up_mbps: upMbps,
        idle_avg_ms: idle.avg,
        idle_jitter_ms: idle.jitter,
        loaded_avg_ms: dl.loaded.avg,
        loaded_max_ms: dl.loaded.max,
        ua: navigator.userAgent.slice(0, 120)
      });
      statusEl.textContent = `[${room}] 实测完成，结果已自动回传给电脑上的 AI。`;
    } catch (e) {
      statusEl.textContent = `测试中断：${e.message || e}`;
    } finally {
      btnRun.disabled = false;
      btnWalk.disabled = false;
    }
  });

  // Walk-around continuous latency monitor
  let walkTimer = null;
  let walkSamples = [];
  let walkTimeouts = 0;

  function drawWalkChart() {
    const canvas = document.getElementById("walkCanvas");
    const ctx = canvas.getContext("2d");
    const w = canvas.width, h = canvas.height;
    ctx.clearRect(0, 0, w, h);
    ctx.strokeStyle = "#1e293b";
    ctx.beginPath();
    ctx.moveTo(0, h * 0.5);
    ctx.lineTo(w, h * 0.5);
    ctx.stroke();

    const recent = walkSamples.slice(-60);
    if (!recent.length) return;
    const maxVal = Math.max(50, ...recent);
    ctx.strokeStyle = "#38bdf8";
    ctx.lineWidth = 2;
    ctx.beginPath();
    recent.forEach((v, idx) => {
      const x = (idx / Math.max(1, recent.length - 1)) * (w - 16) + 8;
      const y = h - 10 - (Math.min(v, maxVal) / maxVal) * (h - 20);
      if (idx === 0) ctx.moveTo(x, y);
      else ctx.lineTo(x, y);
    });
    ctx.stroke();

    recent.forEach((v, idx) => {
      if (v > 30) {
        const x = (idx / Math.max(1, recent.length - 1)) * (w - 16) + 8;
        const y = h - 10 - (Math.min(v, maxVal) / maxVal) * (h - 20);
        ctx.fillStyle = "#ef4444";
        ctx.beginPath();
        ctx.arc(x, y, 3, 0, Math.PI * 2);
        ctx.fill();
      }
    });
  }

  btnWalk.addEventListener("click", async () => {
    if (walkTimer) {
      clearInterval(walkTimer);
      walkTimer = null;
      btnWalk.textContent = "走动延迟监测";
      btnRun.disabled = false;
      const room = currentRoom();
      const s = stats(walkSamples);
      const spikes = walkSamples.filter(v => v > 30).length;
      await saveReport({
        kind: "walk",
        room,
        samples: walkSamples.length,
        timeouts: walkTimeouts,
        spikes,
        idle_avg_ms: s.avg,
        max_ms: s.max
      });
      statusEl.textContent = `[${room}] 走动监测已保存（均值 ${s.avg} ms，>30ms 尖刺 ${spikes} 次）。`;
      return;
    }

    walkSamples = [];
    walkTimeouts = 0;
    document.getElementById("walkCard").style.display = "block";
    btnRun.disabled = true;
    btnWalk.textContent = "停止并保存";
    statusEl.textContent = "走动监测中：请拿着手机走进卡顿房间...";

    walkTimer = setInterval(async () => {
      try {
        const ms = await singlePing();
        walkSamples.push(ms);
        const s = stats(walkSamples);
        const spikes = walkSamples.filter(v => v > 30).length;
        document.getElementById("walkStats").textContent =
          `采样 ${walkSamples.length} 次 | 当前 ${ms.toFixed(1)} ms | 均值 ${s.avg} ms | 峰值 ${s.max} ms | >30ms 尖刺 ${spikes} 次 | 超时 ${walkTimeouts}`;
        drawWalkChart();
      } catch (_) {
        walkTimeouts += 1;
      }
    }, 400);
  });

  document.getElementById("btnSavePub").addEventListener("click", async () => {
    const down = parseFloat(document.getElementById("pubDown").value || "0");
    const up = parseFloat(document.getElementById("pubUp").value || "0");
    const ping = parseFloat(document.getElementById("pubPing").value || "0");
    if (!down && !up && !ping) return;
    await saveReport({
      kind: "public_ref",
      room: currentRoom(),
      down_mbps: down || null,
      up_mbps: up || null,
      idle_avg_ms: ping || null
    });
    statusEl.textContent = "已保存公网对照数据。";
  });
})();
</script>
</body>
</html>
"""


# ---------------------------------------------------------------------------
# HTTP Server & Idle Watchdog
# ---------------------------------------------------------------------------


class ProbeState:
    def __init__(self, token: str, out_path: str, host_info: Dict[str, str], html_bytes: bytes):
        self.token = token
        self.out_path = Path(out_path)
        self.host_info = host_info
        self.html_bytes = html_bytes
        self.random_chunk = os.urandom(262144)  # 256 KB incompressible payload
        self.lock = threading.Lock()
        self.results: List[dict] = []
        self.last_activity = time.monotonic()

    def touch(self) -> None:
        with self.lock:
            self.last_activity = time.monotonic()

    def add_result(self, item: dict) -> int:
        with self.lock:
            item["ts"] = time.strftime("%Y-%m-%d %H:%M:%S")
            self.results.append(item)
            payload = {
                "host": self.host_info,
                "updated_at": item["ts"],
                "results": self.results,
            }
            tmp_path = self.out_path.with_suffix(".tmp")
            tmp_path.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
            tmp_path.replace(self.out_path)
            return len(self.results)

    def snapshot(self) -> dict:
        with self.lock:
            return {
                "host": self.host_info,
                "results": list(self.results),
            }


def make_handler(state: ProbeState):
    prefix = f"/{state.token}"

    class ProbeHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt: str, *args) -> None:
            return  # keep stdout clean for QR & structured summaries

        def _send_json(self, code: int, obj: dict) -> None:
            body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def _check_prefix(self) -> Optional[str]:
            parsed = urllib.parse.urlsplit(self.path)
            path = parsed.path
            if path == prefix or path == prefix + "/":
                state.touch()
                return "/"
            if path.startswith(prefix + "/"):
                state.touch()
                return path[len(prefix) :]
            self._send_json(HTTPStatus.FORBIDDEN, {"error": "invalid token"})
            return None

        def do_GET(self) -> None:
            sub = self._check_prefix()
            if sub is None:
                return
            if sub == "/":
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(state.html_bytes)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(state.html_bytes)
                return

            if sub == "/api/ping":
                self._send_json(HTTPStatus.OK, {"ok": True, "t": time.time()})
                return

            if sub == "/api/results":
                self._send_json(HTTPStatus.OK, state.snapshot())
                return

            if sub == "/api/download":
                qs = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
                try:
                    req_bytes = int(qs.get("bytes", ["16777216"])[0])
                except ValueError:
                    req_bytes = 16777216
                total = max(65536, min(req_bytes, 64 * 1024 * 1024))
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(total))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                remaining = total
                chunk = state.random_chunk
                chunk_len = len(chunk)
                try:
                    while remaining > 0:
                        if remaining >= chunk_len:
                            self.wfile.write(chunk)
                            remaining -= chunk_len
                        else:
                            self.wfile.write(chunk[:remaining])
                            remaining = 0
                except (BrokenPipeError, ConnectionResetError):
                    pass
                return

            self._send_json(HTTPStatus.NOT_FOUND, {"error": "not found"})

        def do_POST(self) -> None:
            sub = self._check_prefix()
            if sub is None:
                return
            try:
                content_len = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                content_len = 0

            if sub == "/api/upload":
                max_upload = 32 * 1024 * 1024
                if content_len > max_upload:
                    self._send_json(HTTPStatus.REQUEST_ENTITY_TOO_LARGE, {"error": "too large"})
                    return
                received = 0
                try:
                    while received < content_len:
                        to_read = min(262144, content_len - received)
                        data = self.rfile.read(to_read)
                        if not data:
                            break
                        received += len(data)
                except (BrokenPipeError, ConnectionResetError):
                    return
                self._send_json(HTTPStatus.OK, {"received": received})
                return

            if sub == "/api/report":
                if content_len <= 0 or content_len > 65536:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": "invalid payload size"})
                    return
                raw = self.rfile.read(content_len)
                try:
                    item = json.loads(raw.decode("utf-8"))
                    if not isinstance(item, dict):
                        raise ValueError("must be object")
                except Exception:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": "invalid json"})
                    return
                count = state.add_result(item)
                kind = item.get("kind", "unknown")
                room = item.get("room", "-")
                if kind == "lan_speed":
                    print(
                        f"[RESULT #{count}] 位置={room} | 下载={item.get('down_mbps')} Mbps | "
                        f"上传={item.get('up_mbps')} Mbps | 空闲延迟={item.get('idle_avg_ms')} ms "
                        f"(抖动 {item.get('idle_jitter_ms')} ms) | 负载延迟={item.get('loaded_avg_ms')} ms "
                        f"(峰值 {item.get('loaded_max_ms')} ms)",
                        flush=True,
                    )
                else:
                    print(f"[RESULT #{count}] 类型={kind} | 位置={room} | 数据={json.dumps(item, ensure_ascii=False)}", flush=True)
                self._send_json(HTTPStatus.OK, {"saved": True, "count": count})
                return

            self._send_json(HTTPStatus.NOT_FOUND, {"error": "not found"})

    return ProbeHandler


def main() -> int:
    parser = argparse.ArgumentParser(description="On-demand LAN mobile Wi-Fi speed probe server")
    parser.add_argument("--port", type=int, default=0, help="TCP port (default: 0 auto)")
    parser.add_argument("--timeout", type=int, default=300, help="Idle auto-shutdown seconds (default: 300)")
    parser.add_argument("--out", default="/tmp/home_net_mobile_probe.json", help="JSON output file path")
    parser.add_argument("--qr-png", default="/tmp/home_net_mobile_probe_qr.png", help="QR PNG output path")
    parser.add_argument("--no-qr", action="store_true", help="Do not print terminal QR code")
    args = parser.parse_args()

    lan_ip = detect_lan_ip()
    host_info = detect_host_link()
    host_info["lan_ip"] = lan_ip
    token = secrets.token_hex(3)

    # Create server first so port=0 resolves to actual port
    dummy_state = ProbeState(token, args.out, host_info, b"")
    server = ThreadingHTTPServer(("0.0.0.0", args.port), make_handler(dummy_state))
    actual_port = server.server_address[1]
    base_path = f"/{token}"
    url = f"http://{lan_ip}:{actual_port}{base_path}"

    badge_class = "wifi" if host_info["link_type"] == "wifi" else ""
    page_html = (
        _HTML_TEMPLATE.replace("__BASE_PATH__", base_path)
        .replace("__HOST_BADGE_CLASS__", badge_class)
        .replace("__HOST_LABEL__", html.escape(host_info["link_label"]))
        .replace("__HOST_LINK_TYPE__", html.escape(host_info["link_type"]))
    )
    dummy_state.html_bytes = page_html.encode("utf-8")

    # Initialize clean output file with host metadata
    Path(args.out).write_text(
        json.dumps({"host": host_info, "url": url, "results": []}, ensure_ascii=False, indent=2),
        encoding="utf-8",
    )

    matrix = _build_qr_matrix(url)
    if args.qr_png:
        write_qr_png(matrix, args.qr_png)

    print("=== 局域网手机 Wi-Fi 实测探针已启动 ===", flush=True)
    print(f"手机浏览器访问地址: {url}", flush=True)
    print(f"主机接入状态: {host_info['link_label']}", flush=True)
    print(f"结果保存路径: {args.out}", flush=True)
    if args.qr_png:
        print(f"二维码图片: {args.qr_png}", flush=True)
    print(f"无操作将在 {args.timeout} 秒后自动关闭。", flush=True)

    if not args.no_qr:
        print("\n请用手机系统相机扫码（避免微信内置容器限流）：", flush=True)
        print(render_qr_terminal(matrix), flush=True)

    stop_event = threading.Event()

    def handle_sig(_signum, _frame):
        stop_event.set()
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGINT, handle_sig)
    signal.signal(signal.SIGTERM, handle_sig)

    def watchdog() -> None:
        while not stop_event.is_set():
            time.sleep(1.0)
            with dummy_state.lock:
                idle = time.monotonic() - dummy_state.last_activity
            if idle >= args.timeout:
                print(f"\n超过 {args.timeout} 秒无请求，探针已自动退出。", flush=True)
                stop_event.set()
                server.shutdown()
                break

    threading.Thread(target=watchdog, daemon=True).start()
    try:
        server.serve_forever(poll_interval=0.5)
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
