# Consumer Router, ISP Optical Modem & Proxy Bypass Quick Reference

Multi-vendor reference for diagnosing Chinese home broadband and multi-router setups without vendor lock-in.

## 1. Mainstream Consumer Router Admin Quick Guide

| Brand | Default Admin URL | Where to Check WAN Speed & Uplink | Where to Check Per-Device Traffic | Mesh / Repeater / Width Settings |
| :--- | :--- | :--- | :--- | :--- |
| **小米 / Redmi** | `http://192.168.31.1` or `miwifi.com` | 常用设置 → 上网设置 (check WAN rate & PPPoE/DHCP) | 终端设备 → sort by 实时网速 | 常用设置 → Wi-Fi 设置 (disable "双频合一" for testing, set `80MHz`); Mesh vs 无线中继 |
| **华硕 ASUS** | `http://192.168.50.1` or `router.asus.com` | 网络地图 → 互联网状态 (WAN link rate & DDNS/IPv6) | 流量分析 → 流量监控 / 客户端列表 | 无线网络 → 专业设置 / AiMesh 节点绑定 (supports Roaming Assistant RSSI threshold!) |
| **TP-Link / 水星** | `http://tplogin.cn` or `192.168.1.1` | 路由设置 → 上网设置 / WAN 口状态 | 终端管理 → 实时速率排序 | 无线设置 → 频宽 `80MHz`; 易展 Mesh 状态页 |
| **华为 / 荣耀** | `http://192.168.3.1` | 我要上网 / 路由器信息 (WAN 协商速率) | 终端管理 → 查看实时上下行 | Wi-Fi 管理 → 5G 优选关闭以做测试，信道与频宽 |
| **中兴 ZTE** | `http://192.168.5.1` | 网络状态 → 宽带信息 / 端口协商 | 终端设备 → 实时速率 | Wi-Fi 设置 → 频宽 `80MHz` / Mesh 拓扑图 |
| **OpenWrt / iStoreOS** | `http://192.168.1.1` | 网络 → 接口 → WAN (`1000Mb/s` or `2500Mb/s`) | 状态 → 实时信息 / `nlbwmon` | 网络 → 无线 → 编辑 5GHz (`VHT80` / `HE80`), check SQM/QoS |

---

## 2. ISP Optical Modem (光猫) Pitfalls (移动 / 电信 / 联通)

1. **The Wrong LAN Port Trap**:
   - Many ISP optical modems have **only ONE Gigabit port (`LAN1` or marked `千兆口 / 1000M`)**. `LAN2`/`LAN3`/`LAN4` or `iTV` ports are often capped at **`100 Mbps`**.
   - If WAN peak speed caps cleanly at `94–99 Mbps` while paying for `300M/500M/1000M`, check the optical modem port label and cable first.
2. **Double NAT vs Bridge Mode**:
   - If the optical modem dials PPPoE and the main router uses `DHCP`, you have Double NAT (`192.168.1.1 -> 192.168.31.1`). Usually fine for browsing, bad for remote desktop, P2P, and IPv6 inbound.
   - **Rule**: Never switch the main router to `PPPoE` until you confirm the optical modem is in **Bridge Mode (桥接模式)** and you hold your exact PPPoE username & password.
3. **Asymmetric Upload Ceiling**:
   - Standard Chinese residential gigabit plans (`1000 Mbps` download) typically have **`30–50 Mbps` (`~4–6 MB/s`) upload**.
   - Any background iCloud / Baidu Netdisk / NAS cloud backup uploading at `4 MB/s` will saturate the entire household upload pipe and push gaming/remote desktop latency over `100 ms`.
4. **Cross-Province / Evening Peak Jitter**:
   - If Segment 1 (`< 1 ms`) and Segment 2 (`1–3 ms`) are spotless, but Segment 3 (`223.5.5.5` vs `119.29.29.29` / `1.1.1.1`) spikes only between `20:00–23:00`, the bottleneck is ISP regional congestion, cross-carrier routing, or international egress — hardware swaps inside the home will not fix it.
5. **Optical Power Attenuation (光衰过大 < `-27 dBm`) & Weak-Box Overheating**:
   - Check the optical modem admin page (`光功率信息 / PON Status`): normal RX optical power is roughly `-8 dBm` to `-24 dBm`. Readings below `-27 dBm` (e.g., `-29 dBm`) or a sealed metal weak-current box overheating cause intermittent packet drops and speed collapses — fix fiber bend/connector dust or open the box door rather than buying a new router.
6. **ISP PCDN Anti-Abuse Upload Cap (`5 Mbps` / `10 Mbps` flat ceiling)**:
   - Domestic ISPs increasingly enforce automated PCDN limits that lock residential upload cleanly to `5` or `10 Mbps`. Verify with a wired direct connection to the optical modem after pausing NAS/P2P uploads; if the flat cap persists, contact the ISP to inspect/lift the upload limit.
7. **UDP / QUIC (HTTP/3) QoS Throttling & DFS Radar Channels (`52–144`)**:
   - If TCP speedtests look fast (`> 300 Mbps`) while short videos or meetings stall, test disabling QUIC (`chrome://flags/#enable-quic` -> Disabled) to rule out UDP QoS shaping.
   - If 5GHz Wi-Fi drops cleanly for ~60 seconds intermittently, check if the router picked a DFS radar channel (`52–144`) and lock it to a non-DFS channel (`36–48` or `149–161`).
8. **USB 3.0 Peripheral 2.4GHz Interference**:
   - Unshielded USB 3.0 SSDs/hubs emit broadband noise across `2.4–2.5 GHz`, simultaneously degrading 2.4GHz Wi-Fi and Bluetooth mice/audio on nearby laptops/minis. Unplug to verify in 5 seconds, move peripherals onto a shielded extension cable, or lock clients to `5GHz`.

---

## 3. Proxy / VPN LAN Bypass Cheat Sheet

Keep local traffic (`192.168.0.0/16`, `10.0.0.0/8`, `172.16.0.0/12`, `*.local`) and domestic storage/remote apps out of the proxy tunnel:

- **Clash Verge / Mihomo**:
  - Enable `SKIP` / system bypass for `192.168.0.0/16`, `10.0.0.0/8`, `localhost`, `*.local`.
  - Add top-priority `DIRECT` rules for NAS control domains, Baidu Netdisk (`DOMAIN-SUFFIX,baidupcs.com,DIRECT`, `PROCESS-NAME,BaiduNetdisk,DIRECT`), and remote tools (`PROCESS-NAME,UURemote,DIRECT`).
- **Surge / Shadowrocket**:
  - Verify `skip-proxy` includes `192.168.0.0/16, 10.0.0.0/8, 172.16.0.0/12, localhost, *.local`.
- **v2rayN (Windows)**:
  - Ensure routing mode is **绕过大陆 (Bypass Mainland & LAN)** rather than Global mode.

---

## 4. NAS / Cloud Drive Sync over Wireless Bridge

- **Symptom**: Downloading from Baidu Netdisk / cloud drive directly onto an SMB-mounted NAS over a wireless Mesh/repeater slows to `< 18 MB/s` and stalls the entire room's Wi-Fi.
- **Root Cause**: Multi-thread random disk writes (`p2p` / segmented `.downloading` temp files) amplified across a half-duplex wireless backhaul + SMB metadata overhead.
- **Fix**: Download to the computer's **local SSD staging folder** first (often `35–40+ MB/s`), then run a sequential **`rsync -avh --ignore-existing`** (or robocopy) to the NAS over SMB. This cuts airtime contention and prevents duplicate downloads.

---

## 5. 运营商报修 / 改桥接证据单模板（10086 / 10000 / 10010）

当已排除家庭内网与网线问题（确认直连千兆网口），直接替换以下括号字段生成话术给客服/装维师傅，要求转高级装维或核查线路：

```text
【家庭宽带故障排查与装维核查请求】
- 宽带套餐：<如 千兆下行 / 50M 上行>
- 排障环境：电脑六类网线直连光猫/主路由千兆口（已关闭所有代理/VPN，已暂停后台上传）
- 实测证据：
  1. 国内直连测速：下载 <XX Mbps> / 单线程 <YY Mbps> / 上传 <ZZ Mbps>（Bufferbloat <评级>）
  2. 长时延迟监控：本机到网关 P99 = <A ms>（正常），公网 223.5.5.5 丢包 <B%> / P99 = <C ms>
  3. 具体故障特征：<光猫收光功率偏低（如 -28.5 dBm 接近临界）/ 上行被精准锁死 5M 疑似误限速 / 晚高峰丢包 / 申请光猫改桥接>
- 诉求：<请派装维上门实测入户光衰并重做冷接或法兰 / 核查后台上行限速模板 / 协助光猫切换桥接并提供宽带拨号账号>
```
