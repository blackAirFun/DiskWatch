# DiskWatch · Mac 版 v0.3.0 RC（Swift 原生）

菜单栏一个图标，异常亮红点；点开是今日总写入 + 进程排行 + 诊断一句话，右上角齿轮可配警戒线与 `https://` 推送 Webhook。后台每分钟醒一次读计数器，其余时间睡觉。

## 编译运行

前置：macOS 13+、Xcode 或命令行工具（`xcode-select --install`）。

```bash
cd mac-app
bash build-app.sh     # 编译 Universal Binary (arm64 + x86_64) + 组装 DiskWatch.app
open DiskWatch.app    # 菜单栏出现硬盘图标
```

> 当前为本地临时签名（ad-hoc），跨机分享首次打开需右键「打开」或执行 `xattr -dr com.apple.quarantine DiskWatch.app`。如需长期开机自启，建议拖入 `/Applications/`。

## 代码地图

| 文件 | 作用 |
|---|---|
| `DiskWatchApp.swift` | 菜单栏图标 + 彩色红点（非模板绘制），首次启动/再次双击自动展开卡片，不进 Dock |
| `PopoverView.swift` | 点击卡片：今天（含单应用静音）/ 7 天 / SSD 寿命 + 右上角齿轮极简设置区（含 1h 突发阈值与已静音管理） |
| `Monitor.swift` | 账本核心：1h / ≥1GB / 报警 / 同步休眠关机退出落盘、1h 内存滑动窗口突发报警与冷却、静音持久化、`history.jsonl` |
| `DiskCounter.swift` | 读内核内置盘计数器（校验 `Internal` / `disk0`），排除外置盘与 DMG |
| `ProcessSampler.swift` | `proc_pid_rusage` + `proc_pidpath` 按 `.app` 聚合、`kern.boottime`、免权限 swap 增量 |
| `Diagnosis.swift` | 已知元凶识别（Antigravity / Codex / Claude / swap / iCloud / Docker / Chrome） |
| `Sources/CNVMeSMART/` | 零依赖 C 模块：原生调用系统 `NVMeSMARTLib.plugin` 免 root 读内置 NVMe SMART |
| `Resources/AppIcon.icns` | 极简深灰/银色硬盘图标 |

## 已知边界（v0.2.0 RC）

- 进程排行只能读自己用户的进程，系统进程归入“其他”（免管理员权限的必然代价）。
- 账本年逻辑写入量：按 12–16h/天、每 1h 落盘推算约 **5–12 MB/年**（24h 常开约 **9–18 MB/年**），`history.jsonl` 约 **22 KB/年**（APFS 物理写放大另计）。
- 下午重启电脑后 30 分钟内首次安装本 App 时，因 `uptime < 30m` 会漏标当天 `incomplete`，属可接受误差。
- 开源许可证：[MIT License](../LICENSE)。
