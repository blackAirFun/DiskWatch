import ServiceManagement
import SwiftUI

/// 点击菜单栏图标弹出的卡片:今日总量 + 进程排行 + 极简设置区,清爽优先。
struct PopoverView: View {
    @ObservedObject var monitor: Monitor
    @State private var tab: Int
    @State private var showSettings: Bool
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    // 设置草稿状态
    @State private var warnText: String = ""
    @State private var dangerText: String = ""
    @State private var webhookDraft: String = ""
    @State private var settingsMessage: String?
    @State private var settingsIsError: Bool = false
    @State private var isTestingWebhook: Bool = false

    init(monitor: Monitor, initialTab: Int = 0, initialShowSettings: Bool = false) {
        self.monitor = monitor
        _tab = State(initialValue: initialTab)
        _showSettings = State(initialValue: initialShowSettings)
        _warnText = State(initialValue: Self.fmtThreshold(monitor.warnGBSetting))
        _dangerText = State(initialValue: Self.fmtThreshold(monitor.dangerGBSetting))
        _webhookDraft = State(initialValue: monitor.webhookURLSetting)
    }

    private static func fmtThreshold(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            if showSettings {
                settingsView
            } else {
                Picker("", selection: $tab) {
                    Text("今天").tag(0)
                    Text("7 天").tag(1)
                    Text("SSD 寿命").tag(2)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: tab) { newValue in
                    if newValue == 2 {
                        monitor.refreshSmartIfNeeded(minInterval: 300)
                    }
                }

                switch tab {
                case 1: weekView
                case 2: lifetimeView
                default: todayView
                }

                if let d = monitor.diagnosis {
                    Text(d.text)
                        .font(.callout)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }
            }

            Divider()
            footer
        }
        .padding(16)
        .frame(width: 340)
        .onAppear {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            syncDraftsFromMonitor()
            monitor.ensureNotificationPermissionIfNeeded()
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(showSettings ? "偏好设置" : "今日磁盘写入")
                    .font(.caption).foregroundStyle(.secondary)
                if showSettings {
                    Text("报警与推送")
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                } else {
                    HStack(alignment: .top, spacing: 4) {
                        Text(Diagnosis.fmt(monitor.todayWritten))
                            .font(.system(size: 32, weight: .bold, design: .rounded))
                        if monitor.todayIncomplete {
                            Image(systemName: "exclamationmark.circle")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.top, 5)
                                .help("当天统计未计全（曾有断电或异常中断）")
                        }
                    }
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        showSettings.toggle()
                        settingsMessage = nil
                        if showSettings {
                            syncDraftsFromMonitor()
                        }
                    }
                } label: {
                    if showSettings {
                        Text("完成").font(.callout.weight(.medium))
                    } else {
                        Image(systemName: "gearshape")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .help(showSettings ? "返回统计" : "设置")

                if !showSettings, let avg = monitor.avg7Written, avg > 0 {
                    Text("近7天日均 \(Diagnosis.fmt(avg))")
                        .font(.caption).foregroundStyle(.secondary)
                    let ratio = Double(monitor.todayWritten) / Double(avg)
                    Text("今天是日均 \(String(format: "%.1f", ratio)) 倍")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ratio > 2 ? .red : .secondary)
                }
            }
        }
    }

    private var todayView: some View {
        VStack(spacing: 10) {
            if monitor.ranking.isEmpty {
                Text("正在记账,过几分钟再来看排行。")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            let maxBytes = max(UInt64(1), monitor.ranking.first?.bytes ?? 1)
            ForEach(Array(monitor.ranking.prefix(6)), id: \.name) { row in
                VStack(spacing: 4) {
                    HStack {
                        Text(row.name).font(.callout.weight(.medium)).lineLimit(1)
                        Spacer()
                        Text(Diagnosis.fmt(row.bytes)).font(.callout.monospacedDigit())
                    }
                    GeometryReader { geo in
                        RoundedRectangle(cornerRadius: 3)
                            .fill(row.bytes == maxBytes && monitor.isAlert ? Color.red : Color.accentColor)
                            .frame(
                                width: max(2, geo.size.width * CGFloat(row.bytes) / CGFloat(maxBytes)),
                                height: 6
                            )
                    }
                    .frame(height: 6)
                }
            }
            let shown = monitor.ranking.prefix(6).reduce(UInt64(0)) { $0 + $1.bytes }
            if monitor.todayWritten > shown {
                HStack {
                    Text("其他(含系统进程)").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Text(Diagnosis.fmt(monitor.todayWritten - shown))
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var weekView: some View {
        VStack(spacing: 8) {
            let maxBytes = max(UInt64(1), monitor.last7Days.map(\.written).max() ?? 1)
            let hasIncomplete = monitor.last7Days.contains(where: \.incomplete)
            ForEach(monitor.last7Days, id: \.day) { day in
                HStack(spacing: 8) {
                    Text(String(day.day.suffix(5))).font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary).frame(width: 42, alignment: .leading)
                    GeometryReader { geo in
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.accentColor)
                            .frame(
                                width: max(2, geo.size.width * CGFloat(day.written) / CGFloat(maxBytes)),
                                height: 10
                            )
                    }
                    .frame(height: 10)
                    Text(Diagnosis.fmt(day.written)).font(.caption.monospacedDigit())
                        .frame(width: 64, alignment: .trailing)
                    if hasIncomplete {
                        if day.incomplete {
                            Image(systemName: "exclamationmark.circle")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .frame(width: 14, alignment: .center)
                                .help("当天统计未计全（曾有停机或异常中断）")
                        } else {
                            Color.clear.frame(width: 14, height: 1)
                        }
                    }
                }
            }
            if monitor.last7Days.count < 2 {
                Text("用满几天后,这里会长出趋势。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var lifetimeView: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let lifetime = monitor.lifetimeWritten {
                row("一生总写入", Diagnosis.fmt(lifetime))
                if let pct = monitor.percentageUsed {
                    row("寿命已用", "\(pct)%")
                }
                if let spare = monitor.availableSpare {
                    row("备用块剩余", "\(spare)%")
                }
                if let avg = monitor.avg7Written, avg > 0 {
                    let annualBytes = UInt64(min(Double(UInt64.max), Double(avg) * 365))
                    row("按当前速度,一年约写", Diagnosis.fmt(annualBytes))
                }
            } else {
                Text("当前硬盘未提供 NVMe SMART 数据。")
                    .font(.callout).foregroundStyle(.secondary)
                Text("内置 Apple Silicon / NVMe SSD 通常免依赖直接可读;老款 SATA 或外置系统盘可能无法获取。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var settingsView: some View {
        let validation = Monitor.validateWebhookURL(webhookDraft)
        let canTest: Bool = {
            if case .valid = validation { return !isTestingWebhook }
            return false
        }()

        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("报警警戒线（GB）").font(.callout.weight(.medium))
                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        Text("警告").font(.caption).foregroundStyle(.secondary)
                        TextField("50", text: $warnText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 72)
                    }
                    HStack(spacing: 6) {
                        Text("危险").font(.caption).foregroundStyle(.secondary)
                        TextField("200", text: $dangerText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 72)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("手机推送 Webhook").font(.callout.weight(.medium))
                TextField("https://...", text: $webhookDraft)
                    .textFieldStyle(.roundedBorder)
                Text("可选，留空则默认零联网。自动识别 Bark / 企业微信 / 钉钉 / Server酱 / Telegram。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                if validation == .insecureHTTP {
                    Label("仅支持 https:// 开头的安全地址，已拦截明文 http://。", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.red)
                } else if validation == .invalid {
                    Text("请输入完整的 https:// 地址。")
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }

            HStack(spacing: 8) {
                Button(isTestingWebhook ? "发送中..." : "发送测试消息") {
                    triggerWebhookTest()
                }
                .disabled(!canTest)

                Spacer()

                Button("保存设置") {
                    saveCurrentSettings()
                }
                .buttonStyle(.borderedProminent)
                .disabled(validation == .insecureHTTP || validation == .invalid)
            }

            Text("提示：点击「发送测试消息」会主动向该地址发送一条测试通知。")
                .font(.caption2)
                .foregroundStyle(.secondary)

            if let msg = settingsMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(settingsIsError ? .red : .secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func syncDraftsFromMonitor() {
        warnText = Self.fmtThreshold(monitor.warnGBSetting)
        dangerText = Self.fmtThreshold(monitor.dangerGBSetting)
        webhookDraft = monitor.webhookURLSetting
    }

    private func saveCurrentSettings() {
        guard let warn = Double(warnText.trimmingCharacters(in: .whitespaces)),
              let danger = Double(dangerText.trimmingCharacters(in: .whitespaces)) else {
            settingsIsError = true
            settingsMessage = "警戒线请输入有效数字。"
            return
        }
        if let err = monitor.saveSettings(warnGB: warn, dangerGB: danger, webhookURL: webhookDraft) {
            settingsIsError = true
            settingsMessage = err
        } else {
            settingsIsError = false
            settingsMessage = "设置已保存。"
        }
    }

    private func triggerWebhookTest() {
        isTestingWebhook = true
        settingsIsError = false
        settingsMessage = nil
        let target = webhookDraft
        Task {
            let result = await monitor.sendTestWebhook(urlString: target)
            isTestingWebhook = false
            switch result {
            case .success(let info):
                settingsIsError = false
                settingsMessage = info
            case .failure(let error):
                settingsIsError = true
                settingsMessage = error.localizedDescription
            }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.callout).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.callout.weight(.semibold).monospacedDigit())
        }
    }

    private var footer: some View {
        VStack(spacing: 8) {
            HStack {
                Text("日报推送(21:00)").font(.callout)
                Spacer()
                Toggle("", isOn: $monitor.dailyPushEnabled).labelsHidden().toggleStyle(.switch)
            }
            HStack {
                Text("开机自启").font(.callout)
                Spacer()
                Toggle("", isOn: $launchAtLogin).labelsHidden().toggleStyle(.switch)
                    .onChange(of: launchAtLogin) { on in
                        do {
                            if on { try SMAppService.mainApp.register() }
                            else { try SMAppService.mainApp.unregister() }
                        } catch { launchAtLogin = !on }
                    }
            }
            HStack {
                if let pct = monitor.percentageUsed {
                    Text("SSD 寿命已用 \(pct)%").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("退出") { NSApp.terminate(nil) }
                    .buttonStyle(.plain).font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}
