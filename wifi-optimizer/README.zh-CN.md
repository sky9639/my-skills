# wifi-optimizer · Wi-Fi 深度排查与优化 Skill

[English](README.md) | 简体中文

让 AI 助手（Claude Code / Codex / OpenClaw 等）像网络工程师一样排查 Wi-Fi：**先只读采集数据，再定位根因，最后用最小改动优化，并用同口径复测证明效果。**

适用症状：打游戏/视频会议时延迟忽高忽低、远程桌面卡顿、Wi-Fi 信号满格但网速慢、偶尔断流、不知道路由器信道和频宽该怎么设。

## 使用

把这个链接发给你的 AI 助手（Claude Code / Codex / OpenClaw 等），说一句就行：

```
按 https://raw.githubusercontent.com/zemul/wifi-optimizer/main/SKILL.md 帮我排查优化 Wi-Fi
```

想长期装成 Skill，就让它把这个文件存到自己的 skills 目录（如 `~/.claude/skills/wifi-optimizer/SKILL.md`）。

## 能做什么

- **只读诊断**（macOS / Windows）：agent 直接运行系统自带的查询命令和 ping，不装任何东西，引用数据时把 SSID、MAC/BSSID、IP 打码。
- **分段排查**：先测「设备 ↔ 网关」这一段无线最后一跳，再看宽带、VPN/TUN 代理、DNS，不混在一起猜。
- **看长尾**：重点看网关 ping 的 max、stddev、p95 和尖峰次数，而不是平均值。
- **交叉定位常见根因**：隔空投送 / 附近共享 / 华为分享 / 小米互传 / 投屏等近场功能离频带来约 0.5s 一次的周期尖峰（不限于苹果）、周边 160MHz 邻居占用 36-64 信道、DFS 雷达信道、路由器「自动」模式为保 160MHz 避开了干净的 149 信道、终端网卡只支持 80MHz、VPN/TUN 接管路由等。
- **没有路由器权限也能优化**（校园网、合租、公司）：给出本机能做的兜底方案。
- **复测对比**：改动后用同样的命令复测，填优化前后对比表。

## 实测效果

一次真实排查（MacBook + 小米路由器，5GHz）：路由器「自动」选了 48 信道（160MHz），撞上一个 -52 dBm 的 160MHz 强邻居，再叠加 macOS AWDL 周期性跳到 149 信道，网关 ping 每 ~0.5 秒出现一次 50–92 ms 尖峰。改为固定 **149 信道 · 80MHz** 后同口径复测（网关 40 包 × 0.1s）：

| 指标 | 优化前（自动 48 · 160MHz） | 优化后（固定 149 · 80MHz） | 变化 |
|---|---|---|---|
| 网关平均延迟 avg | 22.62 ms | 2.77 ms | ↓ 87.8% |
| 网关峰值延迟 max | 92.47 ms | 4.02 ms | ↓ 95.7% |
| 抖动 stddev | 31.26 ms | 0.50 ms | ↓ 98.4% |
| 底噪 / 信噪比 | -87 dBm / SNR 30 dB | -92 dBm / SNR 38 dB | SNR +8 dB |

**优化前：频谱冲突与周期性延迟尖峰**

![优化前：5GHz 频谱占用与网关延迟尖峰](https://img.divin.cc/posts/wifi-opt-20261129-spectrum-before.jpeg)

**优化前后对比**

![优化前后网关延迟对比](https://img.divin.cc/posts/wifi-opt-20261129-comparison-after.jpeg)

> 你的网络环境会不一样，以上是单次实测结果，仅供参考。

## 隐私

- 诊断输出里含真实 SSID、MAC/BSSID、IP。Skill 要求 AI 引用时打码（SSID → `<SSID-n>`，MAC → `xx:xx:xx:xx:xx:xx`，网关 → 192.168.x.1）。
- **分享或贴到公开场合前，请自己再检查一遍，把 MAC 和 SSID 打码。**

## 免责声明

- 诊断**只读**：只运行查询类命令和 ping，不修改系统、网卡或路由器配置。
- Skill 要求 AI 在任何改动（改路由器设置、改网卡属性、`sudo ifconfig awdl0 down` 等）之前**先说明影响和回滚方法，并取得你的明确同意**；涉及 sudo 或路由器后台的操作建议你自己执行。
- 改无线设置可能导致短暂断网，或让只支持 2.4GHz 的智能家居设备掉线。请在可接受的时间操作，并记下原设置。
- 校园网、公司网请遵守所在网络的管理规定。
- 本项目按 MIT 许可证「按原样」提供，不对使用后果承担责任。

---

如果这套排查清单帮到了你，欢迎在 [Ko-fi](https://ko-fi.com/zemul) 请我喝杯咖啡（纯自愿）。
