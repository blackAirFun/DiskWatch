import Foundation

/// 已知"狂写元凶"诊断:不只报数字,给大白话结论和处理办法。
/// 仅包含免管理员权限下实际可观测到的进程与系统指标(含 vm.swapusage/pageouts)。
enum Diagnosis {
    struct Finding: Equatable, Sendable {
        var isAlert: Bool
        var text: String
    }

    private struct Rule {
        let label: String
        let advice: String
        let matches: (_ lowerName: String, _ lowerPath: String) -> Bool
    }

    private static let known: [Rule] = [
        Rule(
            label: "Antigravity",
            advice: "像日志反复重写的已知 bug。建议先停掉它的长任务,再更新到最新版。",
            matches: { name, path in
                hasToken("antigravity", in: name)
                    || hasToken("agy", in: name)
                    || name.contains("language_server_macos")
                    || path.contains("/antigravity")
                    || path.contains("/.gemini/antigravity")
                    || path.contains("language_server_macos")
            }
        ),
        Rule(
            label: "Codex",
            advice: "可能是日志数据库在反复写入。建议更新 Codex 到最新版,留意 ~/.codex/logs_2.sqlite。",
            matches: { name, path in
                hasToken("codex", in: name)
                    || path.contains("/.codex/")
                    || hasPathExecutable("codex", in: path)
            }
        ),
        Rule(
            label: "Claude Code",
            advice: "可能是状态文件被高频重写。建议更新到最新版。",
            matches: { name, path in
                hasToken("claude", in: name)
                    || path.contains("/.claude/")
                    || hasPathExecutable("claude", in: path)
            }
        ),
        Rule(
            label: "iCloud 同步",
            advice: "iCloud 在同步文件。一直不停的话,检查是不是某个大文件夹在反复同步。",
            matches: { name, path in
                name == "cloudd" || name == "bird" || name == "fileproviderd"
                    || path.hasSuffix("/cloudd")
                    || path.hasSuffix("/bird")
                    || path.hasSuffix("/fileproviderd")
            }
        ),
        Rule(
            label: "Docker",
            advice: "容器在写日志或数据卷。检查容器的日志轮转设置。",
            matches: { name, path in
                hasToken("docker", in: name) || path.contains("docker.app") || path.contains("com.docker")
            }
        ),
        Rule(
            label: "Chrome",
            advice: "浏览器缓存和标签页在写盘。标签开太多或某个页面在刷数据。",
            matches: { name, path in
                name.contains("google chrome") || hasToken("chrome", in: name) || path.contains("google chrome.app")
            }
        ),
    ]

    private static let gbBytes: Double = 1_073_741_824

    /// topName/topBytes: 今日写入最多的进程(已按 App 聚合);
    /// topPath: 该进程或组内写入最多项的可执行路径;
    /// todayBytes: 今日总写入; avg7: 近7天日均; swapDeltaToday: 今日 swap/pageouts 写入增量估算。
    static func evaluate(
        topName: String?,
        topPath: String? = nil,
        topBytes: UInt64,
        todayBytes: UInt64,
        avg7: UInt64?,
        swapDeltaToday: UInt64 = 0
    ) -> Finding? {
        let gb = Double(todayBytes) / gbBytes
        let topShare = todayBytes > 0 ? Double(topBytes) / Double(todayBytes) : 0
        let swapShare = todayBytes > 0 ? Double(swapDeltaToday) / Double(todayBytes) : 0
        let swapGB = Double(swapDeltaToday) / gbBytes
        let isSpike = gb >= 50 || (avg7.map { $0 > 0 && todayBytes > $0 * 3 } ?? false)

        // 免权限 swap 检测(替代无 root 下不可读的 kernel_task)
        if (swapShare > 0.3 && swapGB >= 10) || (gb >= 20 && swapGB >= 15 && swapDeltaToday >= topBytes) {
            return Finding(
                isAlert: true,
                text: "内存不够用了,系统今天往硬盘交换了 \(fmt(swapDeltaToday)),建议关掉几个占内存的大程序。"
            )
        }

        if let topName, topShare > 0.4, gb >= 20 {
            let lowerName = topName.lowercased()
            let lowerPath = (topPath ?? "").lowercased()
            if let hit = known.first(where: { $0.matches(lowerName, lowerPath) }) {
                return Finding(
                    isAlert: true,
                    text: "\(hit.label) 今天写了 \(fmt(topBytes)),占了大头。\(hit.advice)"
                )
            }
            if isSpike {
                return Finding(
                    isAlert: true,
                    text: "\(topName) 今天写了 \(fmt(topBytes)),占了大头。打开活动监视器→磁盘确认一下它在干什么。"
                )
            }
        }

        if isSpike {
            return Finding(
                isAlert: true,
                text: "今天写入明显高于平时,但没有单个进程占大头,可能是多个程序一起写的。"
            )
        }
        return nil
    }

    private static func hasToken(_ token: String, in text: String) -> Bool {
        let parts = text.split { !$0.isLetter && !$0.isNumber }
        return parts.contains { $0 == token }
    }

    private static func hasPathExecutable(_ name: String, in path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let last = (path as NSString).lastPathComponent
        return last == name || hasToken(name, in: last)
    }

    static func fmt(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / gbBytes
        if gb >= 1024 { return String(format: "%.2f TB", gb / 1024) }
        if gb >= 1 { return String(format: "%.1f GB", gb) }
        return String(format: "%.0f MB", Double(bytes) / 1_048_576)
    }
}
