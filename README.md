# DiskWatch · SSD 写入烟雾报警器

> 你的 AI 工具可能正在偷偷写爆你的 SSD。菜单栏一个图标，平时无感；异常亮红点报警，每天 21:00 推一条大白话日报。

**当前状态：v0.2.0 发布候选（RC）** — 纯免费、用爱发电，不考虑盈利或 Pro 收费，只求存储昂贵时用得安心。

> [!NOTE]
> **开源许可证：[MIT License](LICENSE)** — Copyright (c) 2026 blackAirFun。

## 为什么做这个工具

- 2026 年接连爆出 AI 工具狂写硬盘的 bug：Codex 日志 21 天写约 37 TB；Antigravity（`agy`）一个 25 MB 日志被每秒重写，3.5 小时写 287 GB。文件大小不变，用户毫无察觉。
- Mac 的 SSD 焊在主板上，写坏了不是换块盘，是换主板；且苹果不公布 TBW 寿命指标。
- 系统自带工具都要“想起来去看”，没有一个会**按天记账 + 主动提醒 + 给中文大白话结论**。

## 竞品与定位

| 工具 | 平台 | 每日量 | 进程归因 | 每日推送 | 备注 |
|---|---|---|---|---|---|
| Disk-O-Meter | Mac（仅 macOS 26+） | ✅ 菜单栏 | ✅ | ❌ 超限才通知 | 免费开源，英文 |
| DriveDx | Mac | ❌ 看健康度 | ❌ | ❌ | 付费 |
| CrystalDiskInfo | Windows | ❌ 看总写入 | ❌ | ❌ | 免费，无每日曲线/日报 |
| Stats / iStat Menus | Mac | 实时速率 | 部分 | ❌ | 全能监控，不是按天记账 |

**DiskWatch 的形态与原则：**
- 菜单栏只放**一个图标**（不常驻数字），异常时亮**彩色红点**；
- 点击弹出三页签卡片：**今天 / 7 天 / SSD 寿命**，右上角齿轮内含极简设置（警告/危险线、`https://` Webhook、主动测试按钮）；
- **零多余权限、零外部依赖**：无需 `root`、无需内核扩展、无需安装 `smartmontools`；通过 IOKit 原生调用系统 `NVMeSMARTLib.plugin` 读取内置 SSD 寿命；
- **默认零联网**：无账号、无云、无遥测；唯一网络出口是用户自填的 **`https://`** Webhook（已拦截明文 `http://`）；
- **延迟通知授权**：首次启动不弹窗，仅在用户首次打开卡片、开启日报开关或实际触发报警时申请系统通知权限。

## 轻量化实测与年写盘透明度

实测环境：MacBook Pro M1 Pro（macOS 15.8.2）。

| 指标 | 实测值 | 说明 |
|---|---|---|
| 安装包（Universal Binary） | **`1.9 MB`** | 含 `arm64` + `x86_64` 双架构与 `AppIcon.icns`（Intel 仅完成编译与 `lipo` 校验，未在 Intel 真机运行） |
| 物理内存 `footprint` | **`16–17 MB`** | 10 分钟空闲实测稳定（v0.1/v0.2 同内核） |
| 10 分钟空闲 CPU | 单核平均 **`0.054%`** | 8 核折算全机约 **`0.0068%`** |
| 同步落盘耗时（休眠/退出） | 平均 **`21.66 ms`**（最大 `29.90 ms`） | 359 个进程 + `DiskCounter` + `NVMeSMART` + 原子写，无感不拖慢合盖 |
| `DiskCounter` vs `NVMe SMART` | 净误差 **`0.010%`** | 1.5 GiB 随机写 + `fsync` + `F_FULLFSYNC` 对照（原始误差 `0.008%`） |
| 崩溃恢复精度 | **`0` 字节误差** | `kill -9` 后同日重启通过持久化基线精确回填（缺口归入“其他”） |
| 网络连接 | **0 个套接字** | 默认不填 Webhook 时完全离线 |

### 账本逻辑年写盘推算（口径透明）

本工具不再喊“绝对 `<5 MB`”的满口承诺，直接摊开算账：

| 文件 | 单次大小 | 写入频率 | 每天开机 12–16h / 年 | 24h 常开 / 年 |
|---|---|---|---|---|
| `today.json` | 约 1–2 KB（完整运行一天） | 每 **1 小时**（+ 增量 ≥1 GB / 报警 / 休眠关机退出） | **~4.5–11.7 MB** | **~8.8–17.5 MB** |
| `history.jsonl` | 约 60–75 B / 行（仅存每日汇总） | 每天跨天追加 **1 行**（超 120 行压缩一次） | **~22 KB** | **~22 KB** |
| **合计（逻辑写入量）** | — | — | **~5–12 MB / 年** | **~9–18 MB / 年** |

> 注：以上为**账本文件逻辑写入量**（不含 APFS 文件系统元数据与块级物理写放大）。一年约 10 MB 相当于刷几秒短视频的写入量，对现代 SSD 可忽略不计。

## 统计连续性与 `incomplete` 规则

- **严格按用户电脑系统时间 `00:00` 切天**：昨天的归昨天，今天的归今天。
- **同日崩溃/断电重启**：落盘时同步保存同一时刻的 `bootTime + DiskCounter + NVMe SMART` 快照。同日 App 崩溃用 `DiskCounter` 精确回填；同日断电重启（`bootTime` 变化）用 `NVMe SMART` 兜底。
- **跨午夜缺口**：不把未知归属的写入硬塞进今天；昨日按退出原因判定是否标记极简 `ⓘ`（悬停提示“当天统计未计全”），并排除在「近 7 天日均」之外：
  - 正常跨零点（`rollover`）、正常关机（`powerOff`）、**正常合盖过夜（`sleep` 且 `bootTime` 未变）** → 视为完整日；
  - 手动退出（`terminate` 且早于 23:50）、崩溃/断电（`running`）、睡到彻底没电关机、以及首次安装当天（`uptime > 30m` 且已过 `00:30`）→ 标记 `ⓘ`（仅统计界面可见，不主动推送打扰）。

## 编译与安装（v0.2.0 RC，当前为临时签名）

前置：macOS 13+，已安装 Xcode 或命令行工具（`xcode-select --install`）。

```bash
cd mac-app
bash build-app.sh     # 编译 Universal Binary (arm64 + x86_64) + 组装 App + 临时签名
open DiskWatch.app    # 菜单栏出现硬盘图标
```

> [!WARNING]
> **关于 Gatekeeper 拦截（当前未做 Developer ID 公证）：**
> 现阶段为本地临时签名（`codesign --sign -`），若将编译好的 `DiskWatch.app` 发给他人，macOS 会拦截提示“无法验证开发者”。临时解决方法：
> 1. **右键点击 `DiskWatch.app` →「打开」**，在弹窗中再次点击「打开」；或
> 2. 终端执行解除隔离命令：`xattr -dr com.apple.quarantine /Applications/DiskWatch.app`。
>
> 如需长期开机自启，建议先拖入 `/Applications/` 再打开卡片底部的「开机自启」开关。

## 代码结构

- `mac-app/`：正式版 Swift 原生工程（macOS 13+，Universal Binary）
  - `Sources/CNVMeSMART/`：零依赖 C 模块，原生调用系统 `NVMeSMARTLib.plugin`
  - `Sources/DiskWatch/`：菜单栏 App、采样、诊断、账本、极简设置区
  - `Resources/AppIcon.icns`：极简深灰钛金属硬盘图标
- `disk_watch.py`：早期 Python 逻辑验证原型（仅供参考，正式版以 `mac-app/` 为准）

## 后续可选方向

- 正式签名前若需面向公众分发，可后续补 Developer ID 签名、公证、DMG 打包与 Homebrew cask
- 按需扩展 Windows 托盘版（Rust，共享账本与诊断规则规范）
