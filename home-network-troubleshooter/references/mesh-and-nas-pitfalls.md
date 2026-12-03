# Home Network, Mesh, NAS & Proxy Pitfalls Reference

Battle-tested engineering notes for diagnosing gigabit home networks.

## 1. The "100 Mbps Cable" Trap (`100baseTX`)
- **Symptom**: Wired speed test caps cleanly at `94–100 Mbps` (`~11 MB/s`) even though both the computer and router have Gigabit ports.
- **Root Cause**: Gigabit Ethernet (`1000baseT`) requires all **8 copper wires** intact. Many bundled short cables are 4-wire Cat5 cables, or ultra-thin flat cables with poor crimping that auto-negotiate down to `100baseTX`.
- **Fix**: Visually inspect the RJ45 connector (must have 8 wires) and use a standard **Cat6 8-wire unshielded round cable** (avoid ultra-thin flat cables; Cat6A is stiffer for short desk runs and offers zero extra benefit under 5 meters at 1G/2.5G).

## 2. Dual-Band Wireless Mesh vs. Wireless Repeater
- **The Dual-Band Mesh Penalty**:
  - A dual-band router has only one 5GHz radio. In wireless Mesh mode, it must time-share that single 5GHz radio between backhaul (to the main router) and serving local clients (cutting throughput roughly in half and spiking jitter to `30–50 ms`).
  - Connecting a stationary desktop (e.g., Mac mini) via Ethernet to the child router eliminates the second wireless hop and drops local jitter dramatically.
- **The Apple Sticky-Client Problem**:
  - macOS and iOS typically refuse to roam until RSSI drops below roughly `-70 dBm`.
  - When both routers run at max ("穿墙") power, a study child router can still reach the living room at `-62 dBm`. Living-room phones and MacBooks stay glued to the study child router, saturating the study's wireless backhaul and tanking speeds for both rooms.
  - Many consumer Mesh firmwares (e.g., Xiaomi) do not expose a configurable RSSI kick threshold.
- **High-Impact Zero-Cost Fix**:
  - Break wireless Mesh and configure the secondary router in **Wireless Repeater mode with a distinct SSID** (e.g., `Home_Study`).
  - Devices keep the same `192.168.x.x` LAN subnet (NAS and LAN remote desktop still work seamlessly), living-room devices permanently lock onto the main router, and removing Mesh overhead often lowers cross-room latency and jitter significantly.

## 3. Bandwidth Selection: `80MHz` vs. `160MHz` (and Why There Is No `120MHz`)
- Wi-Fi channel widths double in powers of two: `20 / 40 / 80 / 160 MHz` (plus `320 MHz` on 6GHz where permitted). There is no `120MHz` standard.
- **Through-Wall Reality**:
  - `160MHz` halves power spectral density (`-3 dB` SNR penalty) and spans 8 contiguous 5GHz channels (including DFS radar channels `52–64`).
  - During evening peak hours, interference on any single sub-channel can collapse a `160MHz` wireless backhaul from `500+ Mbps` down to `< 100 Mbps` with `> 100 ms` latency spikes.
  - Locking the through-wall backhaul to **`80MHz` on a clean channel (e.g., Channel `36`)** frequently doubles real-world evening throughput and cuts jitter by 5–10x.

## 4. Tri-Band Mesh vs. Invisible Fiber
- **Never buy a single tri-band router** to pair with an existing dual-band main router: dedicated 5G-2 backhaul requires **both** routers to be tri-band.
- **Cost-Effectiveness**:
  - Upgrading to a pair of tri-band routers costs `1000–2500 RMB` and still suffers from reinforced-concrete wall attenuation.
  - A **0.9mm transparent invisible fiber kit + pair of gigabit media converters** (`~150–200 RMB`) runs discreetly along baseboards without drilling walls, turning existing dual-band routers into full `900+ Mbps`, `< 1 ms` wired Mesh.

## 5. NAS / Smart Storage & LAN Remote Desktop (UU Remote)
- **Check Connection Mode**:
  - In UU Remote, **`UDP LAN`** confirms optimal direct LAN streaming; if it still stutters under `UDP LAN`, the culprit is almost always Wi-Fi jitter (resolved by wiring the host) or macOS headless mode without a display/HDMI dummy plug.
- **Proxy Interference (Clash Verge / Mihomo)**:
  - Electron desktop apps (such as Xiaomi Smart Storage and UU Remote) respect macOS system proxies. Always add LAN CIDRs (`192.168.0.0/16`) and vendor control domains (e.g., `*.mijia.tech`, `*.mieco.net`, `*.mi.com`, `*.uu.163.com`) plus `PROCESS-NAME` rules to `DIRECT` and `system_proxy_bypass`.
- **NAS Stalls After Network Reconfiguration**:
  - After switching the router from DHCP to PPPoE, reboot NAS appliances so stale cloud/LAN daemons reset cleanly.
  - On iOS, if photo backup stalls at a few bytes/sec while desktop uploads are fast, check **iCloud Photos -> Optimize iPhone Storage** (the phone may be stalled downloading originals from iCloud before uploading to NAS) and disable mobile VPN/proxy apps.
