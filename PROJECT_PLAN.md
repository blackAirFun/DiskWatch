# DiskWatch 项目规划与 v0.2.0 RC 状态

**一句话：SSD 的烟雾报警器。** 菜单栏一个图标，平时无感；点开看今天磁盘写了多少、谁写得最多；异常亮红点报警，每天 21:00 推一条大白话日报。

**定位说明：** 本项目为纯免费、用爱发电的轻量工具——不考虑盈利或 Pro 收费，唯一目标是在存储昂贵的当下，以零多余权限、极低开销提供“SSD 安心感”。**当前版本为 v0.2.0 发布候选（RC），开源许可证：[MIT License](LICENSE)。**

---

## 1. 已拍板决策

| 决策 | 内容 |
|---|---|
| 平台顺序 | Mac 先行（Universal Binary: `arm64` + `x86_64`），Windows 按需后做 |
| 技术栈 | Swift 原生（AppKit + SwiftUI）+ 零依赖 C 模块 `CNVMeSMART` |
| 形态 | 菜单栏单图标（异常亮彩色红点），点击弹出三页签卡片（今天 / 7 天 / SSD 寿命），右上角齿轮切换极简设置区 |
| 权限与隐私 | 无 root、无内核扩展、无遥测、默认零联网；通知权限延迟到首次打开卡片/开启日报/发报警时请求；Webhook 严格仅允许 `https://` |
| 落盘与回填 | `today.json`（每 1 小时 / 增量 ≥1 GB / 报警触发 / 休眠·关机·退出同步落盘，含同一时刻 `bootTime + DiskCounter + SMART` 快照）+ `history.jsonl`（仅存每日汇总，跨天追加、防半行、防重复，旧 `history.json` 保留 `.bak`） |
| 跨午夜规则 | 严格按系统时间 `00:00` 切天；合盖过夜（`sleep` 且 `bootTime` 未变）不误标 `incomplete`；残缺日仅在统计页显示极简 `ⓘ`（悬停提示）并排除出 7 天日均，不主动推送打扰 |
| 年写盘口径 | 透明标注为**账本逻辑写入量**：1 小时落盘、12–16h/天约 **5–12 MB/年**（24h 常开约 **9–18 MB/年**），`history.jsonl` 约 **22 KB/年**（APFS 物理写放大另计） |

## 2. v0.2.0 RC 已完成与实测项

| 模块 | 状态与实测 |
|---|---|
| `CNVMeSMART` 原生读寿命 | ✅ 免 root、免 `smartmontools`；本机读出 `15.52 TB` / 已用 `0%` / 备用块 `100%` |
| `DiskCounter` 内置盘过滤 | ✅ 校验子 `IOMedia` + 父链 `Internal`（兜底 `disk0`），与 `ioreg` 0 字节误差 |
| SMART 独立对照 | ✅ 1.5 GiB 随机写 + `F_FULLFSYNC` 对照，原始误差 `0.008%`、扣背景净误差 `0.010%` |
| `kill -9` 崩溃回填 | ✅ 强杀期间写入 300 MiB，重启回填增量与基线差值 **0 字节**，缺口归入“其他” |
| 同步落盘耗时 | ✅ `willSleep` / `willPowerOff` / `willTerminate` 均改 `assumeIsolated` 同步执行，平均 **`21.66 ms`**（最大 `29.90 ms`） |
| `incomplete` 边界与 `history.jsonl` | ✅ 首装半天标 `true`；手动 21:00 退出跨夜标 `true`；同 `bootTime` 合盖过夜不误标；迁移保留 `.bak`、半行跳过、同日去重取最后一行 |
| 极简设置区 | ✅ 警告/危险 GB 阈值、严格 `https://` Webhook（明文 `http://` 红字拦截）、主动测试按钮 |
| Universal Binary + 图标 | ✅ `x86_64 arm64` 双架构编译通过，包体 **`1.9 MB`**（含 `AppIcon.icns`）；Intel 未在真机实跑 |
| 10 分钟空闲基线 | ✅ `footprint 16–17 MB`、单核 CPU 均值 `0.054%`（8 核折算全机 `0.0068%`）、零网络套接字 |

## 3. 待办（发布正式版前）

- [x] 确定开源许可证（MIT License）
- [ ] Developer ID 签名、公证、DMG 打包与 Homebrew cask（若决定面向公众分发）
- [ ] 实机确认临时签名下首次通知横幅弹出表现
- [ ] Intel Mac 真机冒烟测试（可选）
- [ ] Windows 托盘版（Rust，按需）
