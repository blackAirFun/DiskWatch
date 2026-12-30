import AppKit
import CNVMeSMART
import Foundation
import UserNotifications

struct DayRecord: Codable, Sendable {
    var written: UInt64 = 0
    var read: UInt64 = 0
    var swapWritten: UInt64 = 0
    var processWrites: [String: UInt64] = [:]
    var incomplete: Bool? = nil

    init(
        written: UInt64 = 0,
        read: UInt64 = 0,
        swapWritten: UInt64 = 0,
        processWrites: [String: UInt64] = [:],
        incomplete: Bool? = nil
    ) {
        self.written = written
        self.read = read
        self.swapWritten = swapWritten
        self.processWrites = processWrites
        self.incomplete = incomplete
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        written = try c.decodeIfPresent(UInt64.self, forKey: .written) ?? 0
        read = try c.decodeIfPresent(UInt64.self, forKey: .read) ?? 0
        swapWritten = try c.decodeIfPresent(UInt64.self, forKey: .swapWritten) ?? 0
        processWrites = try c.decodeIfPresent([String: UInt64].self, forKey: .processWrites) ?? [:]
        incomplete = try c.decodeIfPresent(Bool.self, forKey: .incomplete)
    }
}

/// 历史账本精简行（存入 history.jsonl，每行约 60–75 字节，不再保存 89 天进程明细）
struct HistoryEntry: Codable, Sendable, Equatable {
    var day: String
    var written: UInt64
    var read: UInt64
    var incomplete: Bool? = nil
}

enum CloseReason: String, Codable, Sendable {
    case running
    case rollover
    case powerOff
    case sleep
    case terminate
}

enum WebhookValidation: Equatable, Sendable {
    case empty
    case valid(URL)
    case insecureHTTP
    case invalid
}

private struct SavedBaseline: Codable, Sendable {
    var bootTimeSec: Int64
    var diskWritten: UInt64
    var diskRead: UInt64
    var smartWritten: UInt64?
    var savedAt: Date
}

private struct TodayEnvelope: Codable {
    var day: String
    var record: DayRecord
    var baseline: SavedBaseline?
    var closeReason: CloseReason?
    var closedCleanly: Bool? // 仅用于兼容旧格式迁移
}

private struct SampleDelta: Sendable {
    var day: String
    var diskWritten: UInt64
    var diskRead: UInt64
    var swapWritten: UInt64
    var processWrites: [String: UInt64]
    var processPaths: [String: String]
}

private struct SnapshotResult: Sendable {
    var delta: SampleDelta
    var diskSnapshot: DiskCounter.Reading?
    var smartWritten: UInt64?
    var smartPct: Int?
    var smartSpare: Int?
    var bootTimeSec: Int64
}

private final class SamplerWorker: @unchecked Sendable {
    private var lastDisk: DiskCounter.Reading?
    private var lastProcesses: [pid_t: ProcessSampler.Reading] = [:]
    private var lastPageouts: UInt64?
    private var lastSampleMachTime: UInt64 = 0

    func capture(day: String, includeSmart: Bool) -> SnapshotResult {
        let bootTimeSec = ProcessSampler.bootTimeSeconds()

        var diskWritten: UInt64 = 0
        var diskRead: UInt64 = 0
        let disk = DiskCounter.read()
        if let disk {
            if let last = lastDisk {
                diskWritten = Self.delta(disk.written, last.written)
                diskRead = Self.delta(disk.read, last.read)
            }
            lastDisk = disk
        }

        // 需要落盘/启动快照时,紧接着同步读取 SMART,确保与 DiskCounter 同一时刻
        var smartWritten: UInt64?
        var smartPct: Int?
        var smartSpare: Int?
        if includeSmart {
            var res = DW_NVMeSMARTResult()
            if dw_read_internal_nvme_smart(&res) == 1 && res.ok == 1 {
                smartWritten = res.data_units_written &* 512_000
                smartPct = Int(res.percentage_used)
                smartSpare = Int(res.available_spare)
            }
        }

        var swapDelta: UInt64 = 0
        let pageouts = ProcessSampler.readPageoutsBytes()
        if let lastP = lastPageouts {
            swapDelta = Self.delta(pageouts, lastP)
        }
        lastPageouts = pageouts

        let nowMach = ProcessSampler.currentMachTime()
        let processes = ProcessSampler.snapshot()
        var procWrites: [String: UInt64] = [:]
        var procPaths: [String: String] = [:]
        var maxWriteByApp: [String: UInt64] = [:]

        for (pid, now) in processes {
            var deltaBytes: UInt64 = 0
            if let before = lastProcesses[pid], before.startTime == now.startTime {
                if now.written > before.written {
                    deltaBytes = now.written - before.written
                }
            } else if lastSampleMachTime > 0 && now.startTime >= lastSampleMachTime {
                // 新启动的短命进程: 第一次看到且启动时间晚于上次采样,直接计入增量
                deltaBytes = now.written
            }

            if deltaBytes > 0 {
                procWrites[now.appName, default: 0] += deltaBytes
                if !now.path.isEmpty, deltaBytes >= (maxWriteByApp[now.appName] ?? 0) {
                    maxWriteByApp[now.appName] = deltaBytes
                    procPaths[now.appName] = now.path
                }
            } else if !now.path.isEmpty, procPaths[now.appName] == nil {
                procPaths[now.appName] = now.path
            }
        }

        lastProcesses = processes
        lastSampleMachTime = nowMach

        return SnapshotResult(
            delta: SampleDelta(
                day: day,
                diskWritten: diskWritten,
                diskRead: diskRead,
                swapWritten: swapDelta,
                processWrites: procWrites,
                processPaths: procPaths
            ),
            diskSnapshot: disk,
            smartWritten: smartWritten,
            smartPct: smartPct,
            smartSpare: smartSpare,
            bootTimeSec: bootTimeSec
        )
    }

    private static func delta(_ now: UInt64, _ before: UInt64) -> UInt64 {
        now >= before ? now - before : now
    }
}

/// 核心账本:每分钟在后台队列采样一次内核计数器与进程增量。
/// 账本拆分为 today.json(每 1 小时 / 增量 >=1 GB / 报警触发 / 休眠·关机·退出·跨天落盘)
/// 和 history.jsonl(仅存每日汇总,跨天按行追加,约 22 KB/年)。
/// 每次落盘均保存同一时刻的 bootTime + DiskCounter + NVMe SMART 快照,支持同日崩溃精确回填与断电 SMART 兜底。
@MainActor
final class Monitor: ObservableObject {
    @Published var todayWritten: UInt64 = 0
    @Published var todayRead: UInt64 = 0
    @Published var todayIncomplete: Bool = false
    @Published var lastHourWritten: UInt64 = 0
    @Published var ranking: [(name: String, bytes: UInt64)] = []
    @Published var diagnosis: Diagnosis.Finding?
    @Published var avg7Written: UInt64?
    @Published var last7Days: [(day: String, written: UInt64, incomplete: Bool)] = []
    @Published var lifetimeWritten: UInt64?      // SSD 一生总写入(NVMe SMART)
    @Published var percentageUsed: Int?          // SSD 寿命已用 %
    @Published var availableSpare: Int?          // SSD 备用块剩余 %
    @Published var dailyPushEnabled: Bool {
        didSet {
            UserDefaults.standard.set(dailyPushEnabled, forKey: Self.dailyPushKey)
            if dailyPushEnabled {
                ensureNotificationPermissionIfNeeded()
            }
        }
    }
    @Published var warnGBSetting: Double
    @Published var dangerGBSetting: Double
    @Published var hourlyBurstGBSetting: Double
    @Published var webhookURLSetting: String
    @Published var mutedApps: Set<String>

    var isAlert: Bool { diagnosis?.isAlert ?? false }

    private static let dailyPushKey = "dailyPush"
    private static let alertedLevelsKey = "alertedLevels"
    private static let lastReportDayKey = "lastReportDay"
    private static let lastHourlyAlertAtKey = "lastHourlyAlertAt"
    private static let warnGBKey = "warnGB"
    private static let dangerGBKey = "dangerGB"
    private static let hourlyBurstGBKey = "hourlyBurstGB"
    private static let webhookURLKey = "webhookURL"
    private static let mutedAppsKey = "mutedApps"

    private static let gbBytes: UInt64 = 1_073_741_824
    private static let tbBytes: UInt64 = 1_099_511_627_776
    private static let saveInterval: TimeInterval = 3600               // 1 小时攒批落盘
    private static let flushDeltaThreshold: UInt64 = 1_073_741_824     // 增量 >= 1 GB 提前落盘
    private static let smartAutoRefreshInterval: TimeInterval = 21600  // 6 小时自动刷新 SMART
    private static let historyKeepDays = 89
    private static let historyCompactThreshold = 120

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private var activeDay: String
    private var todayRecord: DayRecord = DayRecord()
    private var history: [String: HistoryEntry] = [:]
    private var lastWrittenHistory: [String: HistoryEntry] = [:]
    private var historyLineCount: Int = 0
    private var processPaths: [String: String] = [:]
    private var isTodayDirty = false
    private var unsavedWrittenBytes: UInt64 = 0
    private var lastTodaySaveAt: Date = Date()
    private var lastSmartRefreshAt: Date = .distantPast
    private var isReadingSmart = false
    private var hasRequestedNotificationAuth = false

    private var alertedLevels: Set<String> = []
    private var lastReportDay: String?
    private var lastHourlyAlertAt: Date?
    private var recentMinuteWrites: [(at: Date, bytes: UInt64)] = [] // 纯内存 1 小时滑动窗口,零额外落盘

    private let reportHour = 21

    private let sampleQueue = DispatchQueue(label: "com.diskwatch.sample", qos: .utility)
    private let worker = SamplerWorker()
    private var timer: DispatchSourceTimer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var appObserver: NSObjectProtocol?

    private var dataDir: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DiskWatch", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var todayURL: URL { dataDir.appendingPathComponent("today.json") }
    private var historyJSONLURL: URL { dataDir.appendingPathComponent("history.jsonl") }
    private var legacyHistoryJSONURL: URL { dataDir.appendingPathComponent("history.json") }
    private var legacyLedgerURL: URL { dataDir.appendingPathComponent("ledger.json") }

    init() {
        let initialDay = Self.dayKey(Date())
        activeDay = initialDay
        dailyPushEnabled = UserDefaults.standard.object(forKey: Self.dailyPushKey) as? Bool ?? true
        alertedLevels = Set(UserDefaults.standard.stringArray(forKey: Self.alertedLevelsKey) ?? [])
        lastReportDay = UserDefaults.standard.string(forKey: Self.lastReportDayKey)

        let storedWarn = UserDefaults.standard.object(forKey: Self.warnGBKey) as? Double
        warnGBSetting = (storedWarn.flatMap { $0 > 0 ? $0 : nil }) ?? 50
        let storedDanger = UserDefaults.standard.object(forKey: Self.dangerGBKey) as? Double
        dangerGBSetting = (storedDanger.flatMap { $0 > 0 ? $0 : nil }) ?? 200
        let storedBurst = UserDefaults.standard.object(forKey: Self.hourlyBurstGBKey) as? Double
        hourlyBurstGBSetting = (storedBurst.flatMap { $0 >= 0 ? $0 : nil }) ?? 20
        webhookURLSetting = UserDefaults.standard.string(forKey: Self.webhookURLKey) ?? ""
        mutedApps = Set(UserDefaults.standard.stringArray(forKey: Self.mutedAppsKey) ?? [])
        if let ts = UserDefaults.standard.object(forKey: Self.lastHourlyAlertAtKey) as? Double {
            lastHourlyAlertAt = Date(timeIntervalSince1970: ts)
        }

        // 先同步采集当前时刻完整基线(含 DiskCounter + NVMe SMART + bootTime)
        let initialSnap = sampleQueue.sync {
            worker.capture(day: initialDay, includeSmart: true)
        }
        applySmartIfPresent(initialSnap)

        let needsImmediateSave = loadLedgersAndBackfill(currentDay: initialDay, snapshot: initialSnap)
        pruneAlertedLevels(keepingDay: initialDay)

        if needsImmediateSave {
            // 回填或首次安装标记 incomplete 后,立刻写入最新基线确保幂等
            isTodayDirty = true
            writeTodaySnapshot(snapshot: initialSnap, closeReason: .running)
        }

        publish(today: activeDay, record: todayRecord)

        // P2: 首次启动不主动弹通知权限框,等用户首次打开卡片/切换日报开关/真正发送通知时再申请
        registerLifecycleObservers()
        if lifetimeWritten == nil {
            refreshSmartIfNeeded(force: true)
        }
        startTimer()
    }

    deinit {
        timer?.cancel()
        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        if let appObserver {
            NotificationCenter.default.removeObserver(appObserver)
        }
    }

    // MARK: - 设置读写与校验

    static func validateWebhookURL(_ raw: String) -> WebhookValidation {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host,
              !host.isEmpty else {
            return .invalid
        }
        if scheme == "http" { return .insecureHTTP }
        if scheme == "https" { return .valid(url) }
        return .invalid
    }

    func toggleMute(appName: String) {
        if mutedApps.contains(appName) {
            mutedApps.remove(appName)
        } else {
            mutedApps.insert(appName)
        }
        UserDefaults.standard.set(Array(mutedApps).sorted(), forKey: Self.mutedAppsKey)
        publish(today: activeDay, record: todayRecord)
    }

    func unmute(appName: String) {
        guard mutedApps.remove(appName) != nil else { return }
        UserDefaults.standard.set(Array(mutedApps).sorted(), forKey: Self.mutedAppsKey)
        publish(today: activeDay, record: todayRecord)
    }

    @discardableResult
    func saveSettings(warnGB: Double, dangerGB: Double, hourlyBurstGB: Double, webhookURL: String) -> String? {
        guard warnGB > 0, dangerGB > warnGB else {
            return "警告线需大于 0，且危险线需大于警告线。"
        }
        guard hourlyBurstGB >= 0 else {
            return "1 小时突发阈值不能为负数（填 0 表示关闭）。"
        }
        let trimmedWebhook = webhookURL.trimmingCharacters(in: .whitespacesAndNewlines)
        switch Self.validateWebhookURL(trimmedWebhook) {
        case .empty, .valid:
            break
        case .insecureHTTP:
            return "仅支持 https:// 开头的安全地址，已拦截明文 http://。"
        case .invalid:
            return "Webhook 地址格式不正确，请填写完整的 https:// 地址。"
        }

        warnGBSetting = warnGB
        dangerGBSetting = dangerGB
        hourlyBurstGBSetting = hourlyBurstGB
        webhookURLSetting = trimmedWebhook

        UserDefaults.standard.set(warnGB, forKey: Self.warnGBKey)
        UserDefaults.standard.set(dangerGB, forKey: Self.dangerGBKey)
        UserDefaults.standard.set(hourlyBurstGB, forKey: Self.hourlyBurstGBKey)
        if trimmedWebhook.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.webhookURLKey)
        } else {
            UserDefaults.standard.set(trimmedWebhook, forKey: Self.webhookURLKey)
        }
        publish(today: activeDay, record: todayRecord)
        return nil
    }

    /// 仅由用户在设置区主动点击「发送测试消息」时触发。
    func sendTestWebhook(urlString: String) async -> Result<String, Error> {
        let validation = Self.validateWebhookURL(urlString)
        guard case .valid(let url) = validation else {
            let msg: String
            switch validation {
            case .insecureHTTP: msg = "仅支持 https:// 开头的安全地址，已拦截明文 http://。"
            case .empty: msg = "请先填写 Webhook 地址。"
            default: msg = "Webhook 地址格式不正确。"
            }
            return .failure(NSError(domain: "DiskWatch", code: -1, userInfo: [NSLocalizedDescriptionKey: msg]))
        }

        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload = Self.webhookPayload(
            url: url,
            title: "DiskWatch 测试通知",
            body: "这是一条由你手动点击触发的测试消息，Webhook 推送配置正常。"
        )
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse {
                if (200...299).contains(http.statusCode) {
                    return .success("发送成功（HTTP \(http.statusCode)）")
                }
                return .failure(NSError(
                    domain: "DiskWatch",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "服务器返回 HTTP \(http.statusCode)"]
                ))
            }
            return .success("发送完成")
        } catch {
            return .failure(error)
        }
    }

    func ensureNotificationPermissionIfNeeded() {
        guard dailyPushEnabled else { return }
        requestNotificationPermissionIfNeeded()
    }

    // MARK: - 定时与生命周期

    private func startTimer() {
        let source = DispatchSource.makeTimerSource(queue: sampleQueue)
        source.schedule(deadline: .now() + 60, repeating: 60, leeway: .seconds(5))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let day = Self.dayKey(Date())
            let snap = self.worker.capture(day: day, includeSmart: false)
            Task { @MainActor in
                self.handleSample(snap, forceSave: false, closeReason: .running)
            }
        }
        source.resume()
        timer = source
    }

    private func triggerSampleAsync(forceSave: Bool = false) {
        let day = Self.dayKey(Date())
        sampleQueue.async { [weak self] in
            guard let self else { return }
            let snap = self.worker.capture(day: day, includeSmart: forceSave)
            Task { @MainActor in
                self.handleSample(snap, forceSave: forceSave, closeReason: .running)
            }
        }
    }

    private func sampleAndFlushSync(reason: CloseReason) {
        let start = CFAbsoluteTimeGetCurrent()
        let day = Self.dayKey(Date())
        let snap = sampleQueue.sync {
            worker.capture(day: day, includeSmart: true)
        }
        handleSample(snap, forceSave: true, closeReason: reason)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        NSLog("[DiskWatch] Sync flush (%@) completed in %.1f ms", reason.rawValue, elapsedMs)
    }

    private func registerLifecycleObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.sampleAndFlushSync(reason: .sleep)
                }
            }
        )
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.sampleAndFlushSync(reason: .powerOff)
                }
            }
        )
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.triggerSampleAsync()
                    self?.refreshSmartIfNeeded()
                }
            }
        )
        appObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sampleAndFlushSync(reason: .terminate)
            }
        }
    }

    // MARK: - 记账与发布

    private func handleSample(_ snap: SnapshotResult, forceSave: Bool, closeReason: CloseReason) {
        applyDelta(snap.delta)
        applySmartIfPresent(snap)

        publish(today: activeDay, record: todayRecord)
        let didTriggerAlert = checkAlerts(today: activeDay, written: todayRecord.written)
        checkDailyReport(today: activeDay, record: todayRecord)

        let shouldSave = forceSave
            || didTriggerAlert
            || (isTodayDirty && unsavedWrittenBytes >= Self.flushDeltaThreshold)
            || (isTodayDirty && Date().timeIntervalSince(lastTodaySaveAt) >= Self.saveInterval)

        if shouldSave {
            let snapshotForDisk: SnapshotResult
            if snap.smartWritten != nil {
                snapshotForDisk = snap
            } else {
                // 落盘前立刻重采一次同一时刻的 DiskCounter + SMART 快照,绝不使用 6 小时缓存
                let fresh = sampleQueue.sync {
                    worker.capture(day: activeDay, includeSmart: true)
                }
                applyDelta(fresh.delta)
                applySmartIfPresent(fresh)
                publish(today: activeDay, record: todayRecord)
                snapshotForDisk = fresh
            }
            writeTodaySnapshot(snapshot: snapshotForDisk, closeReason: closeReason)
        } else {
            refreshSmartIfNeeded()
        }
    }

    private func applyDelta(_ delta: SampleDelta) {
        if delta.day != activeDay {
            rollover(to: delta.day)
        }

        var changed = false
        let now = Date()
        if delta.diskWritten > 0 {
            todayRecord.written += delta.diskWritten
            unsavedWrittenBytes += delta.diskWritten
            recentMinuteWrites.append((at: now, bytes: delta.diskWritten))
            changed = true
        }
        let hourCutoff = now.addingTimeInterval(-3600)
        recentMinuteWrites.removeAll { $0.at < hourCutoff }
        lastHourWritten = recentMinuteWrites.reduce(UInt64(0)) { $0 + $1.bytes }
        if delta.diskRead > 0 {
            todayRecord.read += delta.diskRead
            changed = true
        }
        if delta.swapWritten > 0 {
            todayRecord.swapWritten += delta.swapWritten
            changed = true
        }
        for (name, bytes) in delta.processWrites where bytes > 0 {
            todayRecord.processWrites[name, default: 0] += bytes
            changed = true
        }
        for (name, path) in delta.processPaths where !path.isEmpty {
            processPaths[name] = path
        }

        if changed {
            isTodayDirty = true
        }
    }

    private func applySmartIfPresent(_ snap: SnapshotResult) {
        guard let written = snap.smartWritten else { return }
        lifetimeWritten = written
        percentageUsed = snap.smartPct
        availableSpare = snap.smartSpare
        lastSmartRefreshAt = Date()
    }

    private func rollover(to newDay: String) {
        if todayRecord.written > 0 || todayRecord.read > 0 || !todayRecord.processWrites.isEmpty {
            let entry = HistoryEntry(
                day: activeDay,
                written: todayRecord.written,
                read: todayRecord.read,
                incomplete: todayRecord.incomplete
            )
            archiveHistoryEntry(entry, relativeTo: newDay)
        }

        activeDay = newDay
        todayRecord = DayRecord()
        processPaths.removeAll()
        unsavedWrittenBytes = 0
        isTodayDirty = true
        pruneAlertedLevels(keepingDay: newDay)
    }

    private func publish(today: String, record: DayRecord) {
        todayWritten = record.written
        todayRead = record.read
        todayIncomplete = record.incomplete == true
        ranking = record.processWrites
            .map { (name: $0.key, bytes: $0.value) }
            .sorted { $0.bytes > $1.bytes }

        // 残缺天不参与近 7 天日均计算,避免拉偏报警基准
        let past = history
            .filter { $0.key < today && $0.value.incomplete != true }
            .sorted { $0.key < $1.key }
            .suffix(7)
        avg7Written = past.isEmpty
            ? nil
            : past.reduce(UInt64(0)) { $0 + $1.value.written } / UInt64(past.count)

        var combined: [String: (written: UInt64, incomplete: Bool)] = [:]
        for (day, entry) in history where day < today {
            combined[day] = (written: entry.written, incomplete: entry.incomplete == true)
        }
        combined[today] = (written: record.written, incomplete: record.incomplete == true)
        last7Days = combined
            .sorted { $0.key < $1.key }
            .suffix(7)
            .map { (day: $0.key, written: $0.value.written, incomplete: $0.value.incomplete) }

        let topName = ranking.first?.name
        let topPath = topName.flatMap { processPaths[$0] }
        diagnosis = Diagnosis.evaluate(
            topName: topName,
            topPath: topPath,
            topBytes: ranking.first?.bytes ?? 0,
            todayBytes: record.written,
            avg7: avg7Written,
            swapDeltaToday: record.swapWritten,
            lastHourBytes: lastHourWritten,
            hourlyBurstGB: hourlyBurstGBSetting,
            warnGB: warnGBSetting,
            dangerGB: dangerGBSetting,
            mutedApps: mutedApps
        )
    }

    // MARK: - 报警与日报

    @discardableResult
    private func checkAlerts(today: String, written: UInt64) -> Bool {
        let gb = Double(written) / Double(Self.gbBytes)
        let hourGB = Double(lastHourWritten) / Double(Self.gbBytes)
        let topName = ranking.first?.name
        let topBytes = ranking.first?.bytes ?? 0
        let topShare = written > 0 ? Double(topBytes) / Double(written) : 0
        let isTopMuted = topName.map { mutedApps.contains($0) } ?? false

        // 1) 每日危险线(安全底线,无视静音)
        if dangerGBSetting > 0 && gb >= dangerGBSetting {
            let key = "\(today)-danger"
            if !alertedLevels.contains(key) {
                alertedLevels.insert(key)
                UserDefaults.standard.set(Array(alertedLevels), forKey: Self.alertedLevelsKey)
                let lineLabel = Self.fmtLine(dangerGBSetting)
                let body = "今天已写入 \(Diagnosis.fmt(written)),超过 \(lineLabel) 危险线。"
                    + (diagnosis.map { " \($0.text)" } ?? "点开图标看看谁在写。")
                notify(title: "磁盘写入报警", body: body)
                pushWebhook(title: "磁盘写入报警", body: body)
                return true
            }
            return false
        }

        // 若排行第一且占 >40% 的应用已被静音,跳过警告线与突发报警推送
        if isTopMuted && topShare > 0.4 {
            return false
        }

        // 2) 每日警告线
        if warnGBSetting > 0 && gb >= warnGBSetting {
            let key = "\(today)-warn"
            if !alertedLevels.contains(key) {
                alertedLevels.insert(key)
                UserDefaults.standard.set(Array(alertedLevels), forKey: Self.alertedLevelsKey)
                let lineLabel = Self.fmtLine(warnGBSetting)
                let body = "今天已写入 \(Diagnosis.fmt(written)),超过 \(lineLabel) 警戒线。"
                    + (diagnosis.map { " \($0.text)" } ?? "点开图标看看谁在写。")
                notify(title: "磁盘写入报警", body: body)
                pushWebhook(title: "磁盘写入报警", body: body)
                return true
            }
        }

        // 3) 最近 1 小时突发写入报警(60 分钟冷却防刷屏)
        if hourlyBurstGBSetting > 0 && hourGB >= hourlyBurstGBSetting {
            let now = Date()
            let cooledDown = lastHourlyAlertAt.map { now.timeIntervalSince($0) >= 3600 } ?? true
            if cooledDown {
                lastHourlyAlertAt = now
                UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.lastHourlyAlertAtKey)
                let lineLabel = Self.fmtLine(hourlyBurstGBSetting)
                let body = "最近 1 小时已写入 \(Diagnosis.fmt(lastHourWritten)),超过 \(lineLabel) 突发线。"
                    + (diagnosis.map { " \($0.text)" } ?? "点开图标看看谁在写。")
                notify(title: "磁盘突发写入报警", body: body)
                pushWebhook(title: "磁盘突发写入报警", body: body)
                return true
            }
        }

        return false
    }

    private static func fmtLine(_ line: Double) -> String {
        line >= 1 ? "\(Int(line)) GB" : String(format: "%.0f MB", line * 1024)
    }

    private func checkDailyReport(today: String, record: DayRecord) {
        guard dailyPushEnabled,
              Calendar.current.component(.hour, from: Date()) >= reportHour,
              lastReportDay != today else { return }
        lastReportDay = today
        UserDefaults.standard.set(today, forKey: Self.lastReportDayKey)

        var body = "今天写入 \(Diagnosis.fmt(record.written))"
        if let avg = avg7Written { body += ",近7天日均 \(Diagnosis.fmt(avg))" }
        if let top = ranking.first { body += "。写得最多的是 \(top.name) \(Diagnosis.fmt(top.bytes))" }
        body += diagnosis?.isAlert == true ? "。\(diagnosis!.text)" : "。写入量正常。"
        notify(title: "磁盘日报", body: body)
        pushWebhook(title: "磁盘日报", body: body)
    }

    private func pruneAlertedLevels(keepingDay day: String) {
        let prefix = "\(day)-"
        let filtered = alertedLevels.filter { $0.hasPrefix(prefix) }
        if filtered != alertedLevels {
            alertedLevels = filtered
            UserDefaults.standard.set(Array(alertedLevels), forKey: Self.alertedLevelsKey)
        }
    }

    private func notify(title: String, body: String) {
        requestNotificationPermissionIfNeeded()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        )
    }

    private func requestNotificationPermissionIfNeeded() {
        guard !hasRequestedNotificationAuth else { return }
        hasRequestedNotificationAuth = true
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// 推到手机: 仅允许用户自填的 https:// webhook(默认不填 = 零联网)。
    private func pushWebhook(title: String, body: String) {
        let raw = UserDefaults.standard.string(forKey: Self.webhookURLKey) ?? ""
        guard case .valid(let url) = Self.validateWebhookURL(raw) else { return }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload = Self.webhookPayload(url: url, title: title, body: body)
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        URLSession.shared.dataTask(with: request).resume()
    }

    static func webhookPayload(url: URL, title: String, body: String) -> [String: Any] {
        let host = url.host?.lowercased() ?? ""
        if host.contains("qyapi.weixin.qq.com") || host.contains("oapi.dingtalk.com") {
            return ["msgtype": "text", "text": ["content": "\(title)\n\(body)"]]
        }
        if host.contains("ftqq.com") {
            return ["title": title, "desp": body]
        }
        if host.contains("api.telegram.org") {
            return ["text": "\(title)\n\(body)"]
        }
        return ["title": title, "body": body]
    }

    // MARK: - 原生 SSD 寿命读取(免 root、零外部依赖)

    func refreshSmartIfNeeded(force: Bool = false, minInterval: TimeInterval? = nil) {
        let threshold = minInterval ?? Self.smartAutoRefreshInterval
        guard !isReadingSmart else { return }
        if !force && Date().timeIntervalSince(lastSmartRefreshAt) < threshold {
            return
        }
        isReadingSmart = true
        lastSmartRefreshAt = Date()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            var result = DW_NVMeSMARTResult()
            if dw_read_internal_nvme_smart(&result) == 1 && result.ok == 1 {
                let written = result.data_units_written &* 512_000
                let pct = Int(result.percentage_used)
                let spare = Int(result.available_spare)
                Task { @MainActor in
                    guard let self else { return }
                    self.lifetimeWritten = written
                    self.percentageUsed = pct
                    self.availableSpare = spare
                    self.isReadingSmart = false
                }
                return
            }

            // 兜底: 仅在原生 NVMe 读取不可用时(如老旧 SATA Mac),静默尝试已有 smartctl
            let fallback = Self.readSmartctlFallback()
            Task { @MainActor in
                guard let self else { return }
                if let fallback {
                    self.lifetimeWritten = fallback.written
                    self.percentageUsed = fallback.pct
                }
                self.isReadingSmart = false
            }
        }
    }

    nonisolated private static func readSmartctlFallback() -> (written: UInt64, pct: Int?)? {
        let candidates = ["/opt/homebrew/bin/smartctl", "/usr/local/bin/smartctl"]
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return nil
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["-j", "-A", "disk0"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let log = json["nvme_smart_health_information_log"] as? [String: Any],
              let units = (log["data_units_written"] as? NSNumber)?.uint64Value else {
            return nil
        }
        let pct = (log["percentage_used"] as? NSNumber)?.intValue
        return (written: units &* 512_000, pct: pct)
    }

    // MARK: - 账本拆分存取(today.json + history.jsonl)

    /// 场景 A 启发式判断: 今天首次创建账本时(非 00:00 正常切天),
    /// 若已过 00:30 且系统开机已超过 30 分钟,说明漏记了前半天。
    /// 已知盲区: 若下午重启电脑后 30 分钟内首次安装本 App,uptime < 30 分钟会漏标,属可接受误差。
    private static func isPartialFirstDay(bootTimeSec: Int64, now: Date = Date()) -> Bool {
        let startOfDay = Calendar.current.startOfDay(for: now)
        let secondsSinceMidnight = now.timeIntervalSince(startOfDay)
        guard secondsSinceMidnight > 1800 else { return false }
        guard bootTimeSec > 0 else { return false }
        let uptime = now.timeIntervalSince1970 - TimeInterval(bootTimeSec)
        return uptime > 1800
    }

    /// 场景 B 判断: 跨午夜归档昨日时,决定昨日是否完整。
    private static func isArchivedDayIncomplete(
        env: TodayEnvelope,
        currentBootTimeSec: Int64
    ) -> Bool {
        let effectiveReason = env.closeReason ?? (env.closedCleanly == true ? .terminate : .running)
        switch effectiveReason {
        case .rollover, .powerOff:
            return false
        case .sleep:
            // 合盖睡眠过夜: 若系统未断电重启(bootTime 未变),次日唤醒切天不会漏记
            if currentBootTimeSec > 0, let savedBoot = env.baseline?.bootTimeSec, currentBootTimeSec == savedBoot {
                return false
            }
            return true
        case .terminate:
            // 手动退出: 仅当最后落盘时间 >= 当天 23:50 视为完整日
            guard let savedAt = env.baseline?.savedAt,
                  let dayStart = Self.dayFormatter.date(from: env.day) else {
                return true
            }
            let cutoff2350 = dayStart.addingTimeInterval(23 * 3600 + 50 * 60)
            return savedAt < cutoff2350
        case .running:
            return true
        }
    }

    /// 返回 true 表示需要立刻写入 today.json 新基线(回填产生了增量或首次建账标了 incomplete)。
    private func loadLedgersAndBackfill(currentDay: String, snapshot: SnapshotResult) -> Bool {
        let fm = FileManager.default
        loadHistory(currentDay: currentDay)

        if let data = try? Data(contentsOf: todayURL),
           let env = try? JSONDecoder().decode(TodayEnvelope.self, from: data) {
            // 跨午夜绝不向今天回填,统一归档昨日并从今天新基线重新开始
            if env.day != currentDay {
                let incompleteYesterday = env.record.incomplete == true
                    || Self.isArchivedDayIncomplete(env: env, currentBootTimeSec: snapshot.bootTimeSec)
                let archived = HistoryEntry(
                    day: env.day,
                    written: env.record.written,
                    read: env.record.read,
                    incomplete: incompleteYesterday ? true : nil
                )
                archiveHistoryEntry(archived, relativeTo: currentDay)

                todayRecord = DayRecord()
                if Self.isPartialFirstDay(bootTimeSec: snapshot.bootTimeSec) {
                    todayRecord.incomplete = true
                }
                isTodayDirty = true
                return true
            }

            todayRecord = env.record
            guard let baseline = env.baseline else {
                return false
            }

            // 情况 A: 同日 App 崩溃/手动退出(系统未重启),用 DiskCounter 精确回填
            if snapshot.bootTimeSec > 0 && snapshot.bootTimeSec == baseline.bootTimeSec {
                guard let currentDisk = snapshot.diskSnapshot else { return false }
                if currentDisk.written < baseline.diskWritten {
                    NSLog("[DiskWatch] Skip crash backfill: disk counter decreased (%llu < %llu)",
                          currentDisk.written, baseline.diskWritten)
                    return false
                }
                let gapWrite = currentDisk.written - baseline.diskWritten
                let gapRead = currentDisk.read >= baseline.diskRead ? currentDisk.read - baseline.diskRead : 0
                guard gapWrite <= 10 * Self.tbBytes else {
                    NSLog("[DiskWatch] Skip crash backfill: unreasonable gapWrite=%llu", gapWrite)
                    return false
                }
                if gapWrite > 0 || gapRead > 0 {
                    todayRecord.written += gapWrite
                    todayRecord.read += gapRead
                    NSLog("[DiskWatch] Backfilled crash gap: write=%llu read=%llu", gapWrite, gapRead)
                    return true
                }
                return false
            }

            // 情况 B: 同日断电/内核 panic 重启(bootTime 变化),用同一时刻的 NVMe SMART 兜底
            if let curSmart = snapshot.smartWritten, let savedSmart = baseline.smartWritten {
                if curSmart < savedSmart {
                    NSLog("[DiskWatch] Skip reboot backfill: SMART counter decreased (%llu < %llu)",
                          curSmart, savedSmart)
                    return false
                }
                let gapWrite = curSmart - savedSmart
                let elapsed = max(0, Date().timeIntervalSince(baseline.savedAt))
                let maxPlausible = max(50 * Self.gbBytes, UInt64(elapsed) * 10 * Self.gbBytes)
                guard gapWrite <= 5 * Self.tbBytes && gapWrite <= maxPlausible else {
                    NSLog("[DiskWatch] Skip reboot backfill: unreasonable gapWrite=%llu (elapsed=%.1fs)",
                          gapWrite, elapsed)
                    return false
                }
                if gapWrite > 0 {
                    todayRecord.written += gapWrite
                    todayRecord.incomplete = true
                    NSLog("[DiskWatch] Backfilled reboot SMART gap: write=%llu", gapWrite)
                    return true
                }
            }
            return false
        }

        // 兼容迁移旧版单文件 ledger.json
        if fm.fileExists(atPath: legacyLedgerURL.path),
           let data = try? Data(contentsOf: legacyLedgerURL),
           let legacy = try? JSONDecoder().decode([String: DayRecord].self, from: data) {
            for (day, rec) in legacy {
                if day == currentDay {
                    todayRecord = rec
                } else {
                    history[day] = HistoryEntry(
                        day: day,
                        written: rec.written,
                        read: rec.read,
                        incomplete: rec.incomplete
                    )
                }
            }
            pruneHistory(relativeTo: currentDay)
            rewriteHistoryJSONL()
            isTodayDirty = true
            return true
        }

        // 场景 A: 首次安装(无任何今日账本)
        if Self.isPartialFirstDay(bootTimeSec: snapshot.bootTimeSec) {
            todayRecord.incomplete = true
            isTodayDirty = true
            return true
        }
        return false
    }

    private func loadHistory(currentDay: String) {
        let fm = FileManager.default
        if fm.fileExists(atPath: historyJSONLURL.path),
           let content = try? String(contentsOf: historyJSONLURL, encoding: .utf8) {
            let lines = content.split(separator: "\n", omittingEmptySubsequences: true)
            historyLineCount = lines.count
            let decoder = JSONDecoder()
            var loaded: [String: HistoryEntry] = [:]
            for line in lines {
                guard let lineData = line.data(using: .utf8),
                      let entry = try? decoder.decode(HistoryEntry.self, from: lineData),
                      !entry.day.isEmpty else {
                    // 跳过崩溃时留下的损坏半行,绝不整表丢弃
                    NSLog("[DiskWatch] Skipped malformed line in history.jsonl")
                    continue
                }
                loaded[entry.day] = entry // 同日多行取最后一行
            }
            history = loaded
            lastWrittenHistory = loaded
            pruneHistory(relativeTo: currentDay)
            return
        }

        // 迁移旧版 history.json -> history.jsonl,并保留 .bak 备份
        if fm.fileExists(atPath: legacyHistoryJSONURL.path),
           let data = try? Data(contentsOf: legacyHistoryJSONURL),
           let decoded = try? JSONDecoder().decode([String: DayRecord].self, from: data) {
            var migrated: [String: HistoryEntry] = [:]
            for (day, rec) in decoded {
                migrated[day] = HistoryEntry(
                    day: day,
                    written: rec.written,
                    read: rec.read,
                    incomplete: rec.incomplete
                )
            }
            history = migrated
            pruneHistory(relativeTo: currentDay)
            rewriteHistoryJSONL()

            let bakURL = dataDir.appendingPathComponent("history.json.bak")
            try? fm.removeItem(at: bakURL)
            try? fm.moveItem(at: legacyHistoryJSONURL, to: bakURL)
            NSLog("[DiskWatch] Migrated legacy history.json to history.jsonl (backup at history.json.bak)")
        }
    }

    private func archiveHistoryEntry(_ entry: HistoryEntry, relativeTo currentDay: String) {
        history[entry.day] = entry
        pruneHistory(relativeTo: currentDay)

        // 幂等: 若同日已写入完全相同的条目,不再重复追加
        if lastWrittenHistory[entry.day] == entry {
            return
        }

        if historyLineCount >= Self.historyCompactThreshold {
            rewriteHistoryJSONL()
        } else {
            appendHistoryJSONL(entry)
        }
        lastWrittenHistory[entry.day] = entry
    }

    private func appendHistoryJSONL(_ entry: HistoryEntry) {
        guard var data = try? JSONEncoder().encode(entry) else { return }
        data.append(0x0A) // '\n'
        let fm = FileManager.default
        if !fm.fileExists(atPath: historyJSONLURL.path) {
            fm.createFile(atPath: historyJSONLURL.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: historyJSONLURL) else { return }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            try handle.synchronize()
            historyLineCount += 1
        } catch {
            NSLog("[DiskWatch] Failed to append history.jsonl: %@", error.localizedDescription)
        }
    }

    private func rewriteHistoryJSONL() {
        let encoder = JSONEncoder()
        let sorted = history.values.sorted { $0.day < $1.day }
        var output = Data()
        for entry in sorted {
            guard let line = try? encoder.encode(entry) else { continue }
            output.append(line)
            output.append(0x0A)
        }
        if (try? output.write(to: historyJSONLURL, options: .atomic)) != nil {
            historyLineCount = sorted.count
            lastWrittenHistory = history
        }
    }

    private func writeTodaySnapshot(snapshot: SnapshotResult, closeReason: CloseReason) {
        let baseline: SavedBaseline? = snapshot.diskSnapshot.map { disk in
            SavedBaseline(
                bootTimeSec: snapshot.bootTimeSec,
                diskWritten: disk.written,
                diskRead: disk.read,
                smartWritten: snapshot.smartWritten,
                savedAt: Date()
            )
        }
        let env = TodayEnvelope(
            day: activeDay,
            record: todayRecord,
            baseline: baseline,
            closeReason: closeReason,
            closedCleanly: nil
        )
        guard let data = try? JSONEncoder().encode(env) else { return }
        if (try? data.write(to: todayURL, options: .atomic)) != nil {
            isTodayDirty = false
            unsavedWrittenBytes = 0
            lastTodaySaveAt = Date()
        }
    }

    private func pruneHistory(relativeTo currentDay: String) {
        guard let refDate = Self.dayFormatter.date(from: currentDay),
              let cutoffDate = Calendar(identifier: .gregorian).date(byAdding: .day, value: -Self.historyKeepDays, to: refDate)
        else { return }
        let cutoff = Self.dayKey(cutoffDate)
        history = history.filter { $0.key >= cutoff && $0.key < currentDay }
    }

    static func dayKey(_ date: Date) -> String {
        dayFormatter.string(from: date)
    }
}
