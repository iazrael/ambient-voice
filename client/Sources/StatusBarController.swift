import AppKit
import UniformTypeIdentifiers

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let moduleManager: ModuleManager
    private let config = RuntimeConfig.shared

    private var isRecording = false
    private var remoteStatus: RemoteInbox.Status = .idle

    // 会议模式
    private var meetingSession: MeetingSession?
    private let transcriptPanel = TranscriptPanelController()
    private var summaryMenuItem: NSMenuItem?
    private var isMeetingActive: Bool { meetingSession?.isRunning ?? false }

    init(moduleManager: ModuleManager) {
        self.moduleManager = moduleManager
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        super.init()

        ModelServer.shared.onStatusChange = { [weak self] _ in
            self?.updateIcon()
            self?.setupMenu()
        }

        updateIcon()
        setupMenu()
    }

    /// 用户点开菜单时实时刷新权限状态（因为去系统设置授权后回来，希望看到 ✓）
    nonisolated func menuWillOpen(_ menu: NSMenu) {
        Task { @MainActor in self.setupMenu() }
    }

    func setRecording(_ recording: Bool) {
        isRecording = recording
        updateIcon()
    }

    func setRemoteStatus(_ status: RemoteInbox.Status) {
        remoteStatus = status
        setupMenu()
    }

    private func updateIcon() {
        guard let button = statusItem.button else { return }

        if isRecording {
            button.title = "WE●"
            button.contentTintColor = .systemRed
            return
        }

        button.contentTintColor = nil
        switch ModelServer.shared.status {
        case .connected:
            button.title = "WE"
        case .disconnected:
            button.title = "WE·"
        case .unknown:
            button.title = "WE?"
        }
    }

    private func setupMenu() {
        let menu = NSMenu()

        menu.addItem(NSMenuItem(title: "WE 语音输入", action: nil, keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())

        // 服务器状态
        let serverItem = NSMenuItem(title: serverMenuTitle, action: nil, keyEquivalent: "")
        menu.addItem(serverItem)

        let modelItem = NSMenuItem(title: modelMenuTitle, action: nil, keyEquivalent: "")
        menu.addItem(modelItem)

        let reconnectItem = NSMenuItem(
            title: "检查服务器连接",
            action: #selector(checkServer),
            keyEquivalent: ""
        )
        reconnectItem.target = self
        menu.addItem(reconnectItem)

        menu.addItem(NSMenuItem.separator())

        // 权限状态行：用户视角直接看 4 项 + 点击跳系统设置
        addPermissionRow(
            to: menu,
            label: "全局热键监听",
            granted: PermissionManager.isInputMonitoringGranted(),
            selector: #selector(openInputMonitoringSettings)
        )
        addPermissionRow(
            to: menu,
            label: "文字注入光标",
            granted: PermissionManager.isAccessibilityGranted(),
            selector: #selector(openAccessibilitySettings)
        )
        addPermissionRow(
            to: menu,
            label: "麦克风录音",
            granted: PermissionManager.isMicrophoneGranted(),
            selector: #selector(openMicrophoneSettings)
        )
        addPermissionRow(
            to: menu,
            label: "屏幕录制（会议系统音频）",
            granted: PermissionManager.isScreenCaptureGranted(),
            selector: #selector(openScreenRecordingSettings)
        )

        menu.addItem(NSMenuItem.separator())

        // 会议模式
        if isMeetingActive {
            let stopMeeting = NSMenuItem(
                title: "结束会议",
                action: #selector(toggleMeeting),
                keyEquivalent: "m"
            )
            stopMeeting.target = self
            menu.addItem(stopMeeting)
        } else {
            let startMeeting = NSMenuItem(
                title: "开始会议录音",
                action: #selector(toggleMeeting),
                keyEquivalent: "m"
            )
            startMeeting.target = self
            menu.addItem(startMeeting)
        }

        // 摘要：仅当有缓存的会议结果时可点
        let summaryItem = NSMenuItem(
            title: "生成最近一次会议的摘要",
            action: #selector(generateSummary),
            keyEquivalent: ""
        )
        summaryItem.target = self
        summaryItem.isEnabled = hasAvailableMeeting
        menu.addItem(summaryItem)
        self.summaryMenuItem = summaryItem

        // 远程语音
        if remoteStatus != .idle {
            menu.addItem(NSMenuItem.separator())
            let port = RuntimeConfig.shared.remoteConfig["port"] as? Int ?? 9800
            let remoteItem = NSMenuItem(title: "远程语音：\(remoteStatus.rawValue) (:\(port))", action: nil, keyEquivalent: "")
            menu.addItem(remoteItem)
        }

        menu.addItem(NSMenuItem.separator())

        // 配置与数据
        let hotkeyTitle: String = {
            let cfg = HotKeyConfig.load(from: RuntimeConfig.shared.hotKeyConfig)
            return "设置热键... (\(cfg.displayName))"
        }()
        let hotkeyItem = NSMenuItem(
            title: hotkeyTitle,
            action: #selector(openHotKeySettings),
            keyEquivalent: ""
        )
        hotkeyItem.target = self
        menu.addItem(hotkeyItem)

        let configItem = NSMenuItem(
            title: "编辑配置文件...",
            action: #selector(openConfig),
            keyEquivalent: ","
        )
        configItem.target = self
        menu.addItem(configItem)

        let dataItem = NSMenuItem(
            title: "打开数据目录...",
            action: #selector(openDataDir),
            keyEquivalent: ""
        )
        dataItem.target = self
        menu.addItem(dataItem)

        let logItem = NSMenuItem(
            title: "查看日志...",
            action: #selector(openLog),
            keyEquivalent: ""
        )
        logItem.target = self
        menu.addItem(logItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        menu.delegate = self
        statusItem.menu = menu
    }

    private var serverMenuTitle: String {
        let status = ModelServer.shared.status
        let endpoint = RuntimeConfig.shared.serverConfig["endpoint"] as? String ?? "未配置"
        switch status {
        case .connected:
            return "服务器：已连接 (\(endpoint))"
        case .disconnected:
            return "服务器：未连接 (\(endpoint))"
        case .unknown:
            return "服务器：检测中..."
        }
    }

    private var modelMenuTitle: String {
        let model = RuntimeConfig.shared.serverConfig["model"] as? String ?? "未配置"
        return "模型：\(model)"
    }


    @objc private func checkServer() {
        Task {
            await ModelServer.shared.checkHealth()
            setupMenu()
            updateIcon()
        }
    }

    @objc private func toggleMeeting() {
        if isMeetingActive {
            stopMeeting()
        } else {
            startMeeting()
        }
    }

    private func startMeeting() {
        let session = MeetingSession()
        self.meetingSession = session

        // 实时转写回调 → 更新面板
        var wordCount = 0
        session.onTranscriptUpdate = { [weak self] text, isFinal in
            guard let self else { return }
            if isFinal {
                wordCount += text.count
                let segment = MeetingSegment(
                    text: text,
                    rawText: text,
                    startTime: self.meetingSession?.duration ?? 0,
                    endTime: self.meetingSession?.duration ?? 0,
                    speakerId: nil,
                    l2Kind: .skipped,
                    isFinal: true
                )
                self.transcriptPanel.appendSegment(segment)
                self.transcriptPanel.updateStatus(
                    duration: self.meetingSession?.duration ?? 0,
                    wordCount: wordCount
                )
            }
        }

        session.onDurationUpdate = { [weak self] duration in
            guard let self else { return }
            self.transcriptPanel.updateStatus(
                duration: duration,
                wordCount: wordCount
            )
        }

        // 显示转录面板
        transcriptPanel.clear()
        transcriptPanel.setRecording(true)
        transcriptPanel.show()

        Task {
            do {
                try await session.start()
                Logger.log("StatusBar", "Meeting started")
                self.setupMenu()
                self.updateMeetingIcon()
            } catch {
                Logger.log("StatusBar", "Meeting start failed: \(error)")
                self.meetingSession = nil
                self.transcriptPanel.hide()
            }
        }
    }

    private func stopMeeting() {
        guard let session = meetingSession else { return }
        transcriptPanel.setRecording(false)

        Task {
            let result = await session.stop()
            self.meetingSession = nil

            // 更新面板显示最终结果（带说话人标签）
            if !result.segments.isEmpty {
                self.transcriptPanel.updateTranscript(segments: result.segments)
            }

            // 导出 Markdown
            if let url = MeetingExporter.exportMarkdown(
                segments: result.segments,
                duration: result.duration
            ) {
                Logger.log("StatusBar", "Meeting exported: \(url.lastPathComponent)")
            }

            // 仅当有 segment 时缓存（spec §6.1: 0 段会议不写 cache）
            if !result.segments.isEmpty {
                LastMeetingCache.shared.cache(result)
            }

            self.setupMenu()
            self.updateMeetingIcon()
            Logger.log("StatusBar", "Meeting stopped, \(result.segments.count) segments, \(String(format: "%.0f", result.duration))s")
        }
    }

    private func updateMeetingIcon() {
        guard let button = statusItem.button else { return }
        if isMeetingActive {
            button.title = "WE◉"
            button.contentTintColor = .systemOrange
        } else if !isRecording {
            updateIcon()
        }
    }

    @objc private func openHotKeySettings() {
        HotKeySettingsWindow.shared.show()
    }

    @objc private func openConfig() {
        let configURL = WEDataDir.configURL
        // 确保配置文件存在
        if !FileManager.default.fileExists(atPath: configURL.path) {
            _ = RuntimeConfig.shared  // 触发默认配置创建
        }
        NSWorkspace.shared.open(configURL)
    }

    @objc private func openDataDir() {
        NSWorkspace.shared.open(WEDataDir.url)
    }

    @objc private func openLog() {
        let logURL = WEDataDir.logURL
        if FileManager.default.fileExists(atPath: logURL.path) {
            NSWorkspace.shared.open(logURL)
        }
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

    // MARK: - 权限状态行

    /// 给菜单加一行权限状态。granted=true 时不可点击（信息行）；
    /// granted=false 时变红，点击跳系统设置对应页面。
    private func addPermissionRow(to menu: NSMenu, label: String, granted: Bool, selector: Selector) {
        let icon = granted ? "✓" : "⚠"
        let item = NSMenuItem(
            title: "\(icon) \(label)：\(granted ? "已授权" : "未授权 — 点击设置")",
            action: granted ? nil : selector,
            keyEquivalent: ""
        )
        if !granted {
            item.target = self
            // 红色高亮提示
            let attr = NSMutableAttributedString(string: item.title)
            attr.addAttribute(.foregroundColor, value: NSColor.systemRed, range: NSRange(location: 0, length: attr.length))
            item.attributedTitle = attr
        }
        menu.addItem(item)
    }

    @objc private func openInputMonitoringSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!
        NSWorkspace.shared.open(url)
    }

    @objc private func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    @objc private func openMicrophoneSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
        NSWorkspace.shared.open(url)
    }

    @objc private func openScreenRecordingSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        NSWorkspace.shared.open(url)
    }

    // MARK: - 会议摘要

    private var hasAvailableMeeting: Bool {
        LastMeetingCache.shared.lastResult != nil || MeetingExporter.findLatestMeetingFile() != nil
    }

    @objc private func generateSummary(_ sender: NSMenuItem) {
        let result: MeetingResult
        if let cacheResult = LastMeetingCache.shared.lastResult {
            result = cacheResult
        } else if let latestURL = MeetingExporter.findLatestMeetingFile(),
                  let importedResult = MeetingExporter.importMarkdown(from: latestURL) {
            result = importedResult
            LastMeetingCache.shared.cache(result)
        } else {
            return
        }

        let segmentsCount = result.segments.count
        let totalChars = result.segments.reduce(0) { $0 + $1.text.count }
        Logger.log("Summary", "Generate triggered, segments=\(segmentsCount), totalChars=\(totalChars)")
        Task { @MainActor in
            await runSummaryFlow(for: result)
        }
    }

    /// 摘要生成流程：菜单状态变化 → LLM 调用 → NSSavePanel → 恢复菜单
    private func runSummaryFlow(for result: MeetingResult) async {
        // 1) 进度态：原地修改菜单项
        summaryMenuItem?.title = "正在生成摘要..."
        summaryMenuItem?.isEnabled = false

        // 2) LLM 调用
        let summary = await SummaryClient.shared.summarize(segments: result.segments)

        // 3) 失败：恢复 + 弹错
        guard let summary, !summary.isEmpty else {
            restoreSummaryMenuItem()
            let alert = NSAlert()
            alert.messageText = "生成摘要失败"
            alert.informativeText = llmFailureHint()
            alert.alertStyle = .warning
            alert.runModal()
            return
        }

        // 4) NSSavePanel
        _ = await presentSavePanel(for: result, summary: summary)

        // 5) 无论保存 / 取消，恢复菜单
        restoreSummaryMenuItem()
    }

    private func presentSavePanel(for result: MeetingResult, summary: String) async -> Bool {
        let panel = NSSavePanel()
        panel.title = "保存会议摘要"
        panel.prompt = "保存"
        panel.nameFieldStringValue = MeetingSummaryWriter.defaultSummaryFileName(for: result.date)
        if let mdType = UTType(filenameExtension: "md") {
            panel.allowedContentTypes = [mdType]
        }
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false

        // 默认目录：上次保存目录 > Documents
        if let last = UserDefaults.standard.url(forKey: "WE.summary.lastSaveDir") {
            panel.directoryURL = last
        } else {
            panel.directoryURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        }

        guard panel.runModal() == .OK, let url = panel.url else {
            Logger.log("Summary", "Save panel cancelled")
            return false
        }

        // 构造 + 写盘
        let md = MeetingSummaryWriter.buildSummaryMarkdown(
            result: result,
            summary: summary,
            generatedAt: Date()
        )
        guard MeetingSummaryWriter.write(md, to: url) else {
            let alert = NSAlert()
            alert.messageText = "保存失败"
            alert.informativeText = "无法写入 \(url.path)。请检查目录权限或磁盘空间。"
            alert.alertStyle = .warning
            alert.runModal()
            return false
        }

        // 记录新目录 + 在 Finder 高亮
        UserDefaults.standard.set(panel.directoryURL, forKey: "WE.summary.lastSaveDir")
        NSWorkspace.shared.activateFileViewerSelecting([url])
        return true
    }

    private func restoreSummaryMenuItem() {
        summaryMenuItem?.title = "生成最近一次会议的摘要"
        summaryMenuItem?.isEnabled = hasAvailableMeeting
    }

    private func llmFailureHint() -> String {
        let cfg = RuntimeConfig.shared.summaryConfig
        let model = (cfg["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "<未配置>"
        let enabled = cfg["enabled"] as? Bool ?? false
        if !enabled {
            return "summary.enabled = false。请打开 ~/.we/config.json 将 summary.enabled 设为 true。"
        }
        return "无法调用模型 \(model)。请确认模型服务已启动,且已运行:ollama pull \(model)"
    }
}
