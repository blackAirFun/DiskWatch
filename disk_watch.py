#!/usr/bin/env python3
"""
Disk Watch - 监控磁盘每日写入量,每天推送日报,异常报警。
零依赖,Python 3.9+ 标准库。

原理(不占资源,不需要管理员权限):
  macOS : 读 IORegistry 里 IOBlockStorageDriver 的 Bytes (Write) 计数器
          (开机以来累计,和 iostat 同源),定时采样,增量记到当天。
  Linux : 读 /proc/diskstats 的 sectors_written。
  寿命  : 如果装了 smartmontools,顺带读 NVMe SMART 的
          Data Units Written / Percentage Used(brew install smartmontools)。

用法:
  python3 disk_watch.py sample            # 采一次样(定时任务调用)
  python3 disk_watch.py report            # 看今天的日报
  python3 disk_watch.py report --notify   # 日报 + 系统通知 + webhook 推送
  python3 disk_watch.py run               # 常驻:每15分钟采样,21:00推日报
  python3 disk_watch.py demo              # 用模拟数据演示日报长什么样
  python3 disk_watch.py install-mac       # 生成 launchd 开机自启配置

推送到手机:设置环境变量 DISK_WATCH_WEBHOOK 为你的 webhook 地址
(Bark / Server酱 / 企业微信 / Telegram 中转均可,POST JSON {title, body})。
"""
import argparse, json, os, platform, re, subprocess, sys, time
import urllib.request
from datetime import datetime, date, timedelta
from pathlib import Path

DATA_DIR = Path(os.environ.get("DISK_WATCH_HOME", Path.home() / ".disk-watch"))
STATE = DATA_DIR / "history.json"
WARN_GB = float(os.environ.get("DISK_WATCH_WARN_GB", "50"))     # 日写入警告线
DANGER_GB = float(os.environ.get("DISK_WATCH_DANGER_GB", "200"))  # 日写入危险线
GB = 1024 ** 3
TB = 1024 ** 4


# ---------- 采样:读系统累计计数器 ----------
def sample_macos(disk_prefix="disk0"):
    out = subprocess.run(["ioreg", "-c", "IOBlockStorageDriver", "-r"],
                         capture_output=True, text=True, timeout=15).stdout
    # 按驱动条目切块,尽量只统计内置盘(disk0*),找不到名字就全部相加
    blocks = re.split(r"\n(?=\s*\+-o )", out)
    total_r = total_w = 0
    matched = False
    for b in blocks:
        m_w = re.search(r'"Bytes \(Write\)"\s*=\s*(\d+)', b)
        if not m_w:
            continue
        name = re.search(r'"BSD Name"\s*=\s*"([^"]+)"', b)
        if name and not name.group(1).startswith(disk_prefix):
            continue
        matched = True
        total_w += int(m_w.group(1))
        m_r = re.search(r'"Bytes \(Read\)"\s*=\s*(\d+)', b)
        if m_r:
            total_r += int(m_r.group(1))
    if not matched:
        raise RuntimeError("ioreg 没读到 IOBlockStorageDriver 计数器")
    return total_r, total_w


def sample_linux():
    total_r = total_w = 0
    whole = re.compile(r"^(sd[a-z]|nvme\d+n\d+|vd[a-z]|xvd[a-z]|mmcblk\d+)$")
    for line in Path("/proc/diskstats").read_text().splitlines():
        p = line.split()
        if len(p) >= 14 and whole.match(p[2]):
            total_r += int(p[5]) * 512   # sectors read
            total_w += int(p[9]) * 512   # sectors written
    return total_r, total_w


def sample_smart():
    """可选:读 SSD 一生总写入和寿命百分比,没装 smartmontools 就返回 None。"""
    dev = "/dev/disk0" if platform.system() == "Darwin" else "/dev/nvme0"
    try:
        out = subprocess.run(["smartctl", "-j", "-A", dev],
                             capture_output=True, text=True, timeout=15).stdout
        log = json.loads(out).get("nvme_smart_health_information_log", {})
        if "data_units_written" in log:
            return {"lifetime_write_bytes": log["data_units_written"] * 512_000,
                    "percentage_used": log.get("percentage_used")}
    except Exception:
        pass
    return None


def take_sample():
    system = platform.system()
    if system == "Darwin":
        r, w = sample_macos()
    elif system == "Linux":
        r, w = sample_linux()
    else:
        raise RuntimeError(f"暂不支持 {system},Windows 版走性能计数器,见 README 路线图")
    return {"ts": datetime.now().isoformat(timespec="seconds"),
            "read_bytes": r, "write_bytes": w, "smart": sample_smart()}


# ---------- 存储与按天汇总 ----------
def load_history():
    if STATE.exists():
        return json.loads(STATE.read_text())
    return {"samples": []}


def save_history(hist):
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    STATE.write_text(json.dumps(hist, ensure_ascii=False, indent=1))


def daily_totals(samples):
    """把累计计数器的增量按天归账;计数器因重启归零时,当前值全算新增。"""
    days = {}
    prev = None
    for s in sorted(samples, key=lambda x: x["ts"]):
        if prev is not None:
            dw = s["write_bytes"] - prev["write_bytes"]
            dr = s["read_bytes"] - prev["read_bytes"]
            if dw < 0: dw = s["write_bytes"]   # 重启后计数器从 0 开始
            if dr < 0: dr = s["read_bytes"]
            d = s["ts"][:10]
            days.setdefault(d, {"write": 0, "read": 0})
            days[d]["write"] += dw
            days[d]["read"] += dr
        prev = s
    return days


def top_writers_linux(limit=5):
    rows = []
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            io = Path(f"/proc/{pid}/io").read_text()
            wb = int(re.search(r"write_bytes:\s*(\d+)", io).group(1))
            name = Path(f"/proc/{pid}/comm").read_text().strip()
            if wb > 0:
                rows.append((wb, name))
        except Exception:
            continue
    return sorted(rows, reverse=True)[:limit]


# ---------- 日报 ----------
def fmt(n):
    if n >= TB: return f"{n/TB:.2f} TB"
    if n >= GB: return f"{n/GB:.1f} GB"
    return f"{n/1024**2:.0f} MB"


def build_report(hist, day=None):
    day = day or date.today().isoformat()
    days = daily_totals(hist["samples"])
    today = days.get(day, {"write": 0, "read": 0})
    past = [v["write"] for k, v in sorted(days.items()) if k < day][-7:]
    avg7 = sum(past) / len(past) if past else None

    lines = [f"📀 磁盘日报 {day}",
             f"今天写入:{fmt(today['write'])}   读取:{fmt(today['read'])}"]
    if avg7:
        ratio = today["write"] / avg7 if avg7 else 0
        lines.append(f"近7天日均写入:{fmt(avg7)}(今天是日均的 {ratio:.1f} 倍)")
        lines.append(f"按这个速度,一年约写 {fmt(avg7*365)}")
    smart = next((s["smart"] for s in reversed(hist["samples"]) if s.get("smart")), None)
    if smart:
        lines.append(f"SSD 一生总写入:{fmt(smart['lifetime_write_bytes'])}"
                     + (f",寿命已用 {smart['percentage_used']}%" if smart.get("percentage_used") is not None else ""))
    if platform.system() == "Linux":
        tops = top_writers_linux()
        if tops:
            lines.append("累计写入最多的进程:" + "、".join(f"{n} {fmt(b)}" for b, n in tops[:3]))

    w_gb = today["write"] / GB
    if w_gb >= DANGER_GB:
        lines.append(f"🔴 危险:今天写了 {w_gb:.0f} GB,远超正常水平。打开活动监视器→磁盘,按“已写入字节数”排序,先揪出是谁在狂写(常见元凶:AI 工具日志、swap、同步软件)。")
    elif w_gb >= WARN_GB or (avg7 and today["write"] > 3 * avg7 and w_gb > 10):
        lines.append(f"🟡 注意:今天写入偏高({w_gb:.0f} GB),留意是不是某个程序在后台反复写日志。")
    else:
        lines.append("🟢 写入量正常,放心用。")
    return "\n".join(lines)


def push(title, body):
    if platform.system() == "Darwin":
        script = f'display notification {json.dumps(body.splitlines()[1] if len(body.splitlines())>1 else body)} with title {json.dumps(title)}'
        subprocess.run(["osascript", "-e", script], capture_output=True)
    hook = os.environ.get("DISK_WATCH_WEBHOOK")
    if hook:
        req = urllib.request.Request(
            hook, data=json.dumps({"title": title, "body": body, "text": body}).encode(),
            headers={"Content-Type": "application/json"})
        urllib.request.urlopen(req, timeout=10)
        print("已推送 webhook")


# ---------- 命令 ----------
def cmd_sample(_):
    hist = load_history()
    s = take_sample()
    hist["samples"].append(s)
    hist["samples"] = hist["samples"][-5000:]  # 约够 50 天(15分钟一次)
    save_history(hist)
    print(f"采样完成 {s['ts']} 累计写入 {fmt(s['write_bytes'])}")


def cmd_report(args):
    hist = load_history()
    if len(hist["samples"]) < 2:
        print("样本还太少:先跑一次 sample,过一会儿再 sample 一次,日报才有增量可算。")
        print("(常驻模式 run 会自动每15分钟采样)")
        return
    report = build_report(hist)
    print(report)
    if args.notify:
        push("磁盘日报", report)


def cmd_run(args):
    print(f"Disk Watch 常驻中:每 {args.interval//60} 分钟采样,{args.report_at} 推日报。Ctrl+C 退出。")
    last_report_day = None
    alerted = set()  # (日期, 级别),同一天同一级别只报一次
    while True:
        try:
            cmd_sample(args)
            # 不等日报:今天写入一旦越线,立刻报警
            today_w = daily_totals(load_history()["samples"]).get(
                date.today().isoformat(), {"write": 0})["write"] / GB
            for level, line in (("danger", DANGER_GB), ("warn", WARN_GB)):
                key = (date.today().isoformat(), level)
                if today_w >= line and key not in alerted:
                    alerted.add(key)
                    msg = f"今天已写入 {today_w:.0f} GB,超过{line:.0f} GB 警戒线,去活动监视器→磁盘看看谁在狂写。"
                    print("⚠️", msg)
                    push("磁盘写入报警", "磁盘写入报警\n" + msg)
                    break
        except Exception as e:
            print("采样失败:", e)
        now = datetime.now()
        if now.strftime("%H:%M") >= args.report_at and last_report_day != now.date():
            report = build_report(load_history())
            print(report)
            push("磁盘日报", report)
            last_report_day = now.date()
        time.sleep(args.interval)


def cmd_demo(_):
    """模拟 8 天数据,含一天 agy 式狂写,演示日报和报警。"""
    base_w, samples = 40 * TB, []
    daily_gb = [28, 35, 31, 42, 30, 38, 33, 287]  # 最后一天模拟日志狂写
    for i, gb in enumerate(daily_gb):
        d = date.today() - timedelta(days=len(daily_gb) - 1 - i)
        samples.append({"ts": f"{d}T09:00:00", "read_bytes": 0,
                        "write_bytes": base_w, "smart": None})
        base_w += int(gb * GB)
        samples.append({"ts": f"{d}T21:00:00", "read_bytes": int(gb * GB * 2),
                        "write_bytes": base_w,
                        "smart": {"lifetime_write_bytes": base_w, "percentage_used": 4}})
    print(build_report({"samples": samples}))


def cmd_install_mac(_):
    plist = f"""<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.diskwatch.agent</string>
  <key>ProgramArguments</key><array>
    <string>/usr/bin/python3</string>
    <string>{Path(__file__).resolve()}</string>
    <string>run</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>{DATA_DIR}/disk-watch.log</string>
  <key>StandardErrorPath</key><string>{DATA_DIR}/disk-watch.log</string>
</dict></plist>
"""
    target = Path.home() / "Library/LaunchAgents/com.diskwatch.agent.plist"
    target.parent.mkdir(parents=True, exist_ok=True)
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    target.write_text(plist)
    print(f"已写入 {target}\n启用:launchctl load {target}\n停用:launchctl unload {target}")


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description="磁盘写入量监控 + 每日推送")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("sample").set_defaults(fn=cmd_sample)
    r = sub.add_parser("report"); r.add_argument("--notify", action="store_true"); r.set_defaults(fn=cmd_report)
    run = sub.add_parser("run")
    run.add_argument("--interval", type=int, default=900)
    run.add_argument("--report-at", default="21:00")
    run.set_defaults(fn=cmd_run)
    sub.add_parser("demo").set_defaults(fn=cmd_demo)
    sub.add_parser("install-mac").set_defaults(fn=cmd_install_mac)
    args = ap.parse_args()
    args.fn(args)
