import Cocoa
import Carbon
import Darwin
import Foundation
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var statusMenuItem: NSMenuItem?
    private var autoRecoverMenuItem: NSMenuItem?
    private var soundMenuItem: NSMenuItem?
    private var startAtLoginMenuItem: NSMenuItem?
    private var hotKeyRefRetry: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var lockFD: Int32 = -1

    private var isBundledApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "cli"
    }

    private static let showMenuNotification = Notification.Name("com.hdmi-wake-guard.showMenu")

    private let prefs = UserDefaults(suiteName: "com.hdmi-wake-guard.agent") ?? .standard
    private let soundPrefKey = "soundOnRecovery"
    private let logURL: URL
    private let workQueue = DispatchQueue(label: "com.hdmi-wake-guard.work", qos: .userInitiated)
    private let stateLock = NSLock()

    private var autoRecoverEnabled = true
    private var soundOnRecovery = false
    private var isRecovering = false
    private var suppressWakeUntil: Date = .distantPast
    private var lastRecoveryFinished: Date = .distantPast
    private var lastManualTrigger: Date = .distantPast

    private var pendingCheck1: DispatchWorkItem?
    private var pendingCheck2: DispatchWorkItem?

    override init() {
        let logsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        self.logURL = logsDir.appendingPathComponent("hdmi-wake-guard.log")
        self.soundOnRecovery = prefs.bool(forKey: soundPrefKey)
        super.init()
    }

    func log(_ message: String) {
        let df = ISO8601DateFormatter()
        df.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let line = "[\(df.string(from: Date()))] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        // Keep log bounded (~256 KB max)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
           let size = attrs[.size] as? UInt64,
           size > 262_144,
           let existing = try? String(contentsOf: logURL, encoding: .utf8) {
            let trimmed = existing.components(separatedBy: "\n").suffix(400).joined(separator: "\n")
            try? (trimmed + "\n").write(to: logURL, atomically: true, encoding: .utf8)
        }

        if FileManager.default.fileExists(atPath: logURL.path),
           let fh = try? FileHandle(forWritingTo: logURL) {
            fh.seekToEndOfFile()
            fh.write(data)
            try? fh.close()
        } else {
            try? data.write(to: logURL)
        }
    }

    private func updateMenuStatus(_ text: String) {
        DispatchQueue.main.async { [weak self] in
            self?.statusMenuItem?.title = text
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        var lockRetries = 1
        if isBundledApp {
            switch checkLegacyLaunchAgentIfNeeded() {
            case .proceed:
                break
            case .migrated:
                lockRetries = 15
            case .cancel:
                NSApp.terminate(nil)
                return
            }

            switch checkOtherRunningAppInstances() {
            case .proceed:
                break
            case .replaced:
                lockRetries = 15
            case .cancel:
                NSApp.terminate(nil)
                return
            }
        }
        if !acquireInstanceLock(retries: lockRetries) {
            log("Another hdmi-wake-guard instance holds lock; exiting")
            if isBundledApp {
                let alert = NSAlert()
                alert.messageText = "HDMI Wake Guard is already running"
                alert.informativeText = "Another copy of HDMI Wake Guard is already running in your menu bar. Quit it from the menu bar before launching a different copy."
                alert.alertStyle = .informational
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
            NSApp.terminate(nil)
            return
        }
        setupMenuBar()
        registerHotKey()
        registerWakeObservers()
        if isBundledApp {
            DistributedNotificationCenter.default().addObserver(
                self,
                selector: #selector(onShowMenuPing),
                name: Self.showMenuNotification,
                object: nil
            )
        }
        let ports = StormDetector.readExternalPorts()
        let desc = ports.map { "\($0.productName ?? $0.portName)" }.joined(separator: ", ")
        log("hdmi-wake-guard v\(appVersion) started (mode=\(isBundledApp ? "app" : "cli"), auto-recover=ON, sound=\(soundOnRecovery ? "ON" : "OFF"), hotkey=⌃⌥⌘R, external ports: \(desc.isEmpty ? "none" : desc))")
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        statusItem?.button?.performClick(nil)
        return false
    }

    @objc private func onShowMenuPing(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.statusItem?.button?.performClick(nil)
        }
    }

    private enum OtherAppCheckResult {
        case proceed
        case replaced
        case cancel
    }

    /// Detects other running bundled instances (including older versions like v1.1.0 that did not
    /// use the lockfile). Same path -> pop open the existing menu; different path -> offer to replace.
    private func checkOtherRunningAppInstances() -> OtherAppCheckResult {
        guard let bid = Bundle.main.bundleIdentifier else { return .proceed }
        let myPID = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
            .filter { $0.processIdentifier != myPID && !$0.isTerminated }
        guard !others.isEmpty else { return .proceed }

        let myURL = Bundle.main.bundleURL.standardizedFileURL
        let allSameLocation = others.allSatisfy { other in
            guard let url = other.bundleURL?.standardizedFileURL else { return false }
            return url == myURL
        }

        if allSameLocation {
            DistributedNotificationCenter.default().postNotificationName(
                Self.showMenuNotification,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            log("Already running at \(myURL.path); signaled existing instance and exiting")
            return .cancel
        }

        let alert = NSAlert()
        alert.messageText = "HDMI Wake Guard is already running"
        alert.informativeText = "Another copy of HDMI Wake Guard is currently running. Replace it with this copy (v\(appVersion)) so you don't end up with two menu-bar icons?"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Replace Running Copy")
        alert.addButton(withTitle: "Quit")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else {
            return .cancel
        }

        for app in others {
            app.terminate()
        }
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline && others.contains(where: { !$0.isTerminated }) {
            Thread.sleep(forTimeInterval: 0.1)
        }
        for app in others where !app.isTerminated {
            app.forceTerminate()
        }
        let forceDeadline = Date().addingTimeInterval(0.5)
        while Date() < forceDeadline && others.contains(where: { !$0.isTerminated }) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        log("Replaced \(others.count) other running app instance(s)")
        return .replaced
    }

    private func acquireInstanceLock(retries: Int) -> Bool {
        let cachesDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches", isDirectory: true)
        try? FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
        let lockPath = cachesDir.appendingPathComponent("com.hdmi-wake-guard.lock").path

        for attempt in 0..<max(1, retries) {
            let fd = open(lockPath, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
            if fd < 0 {
                // If caches dir is unavailable, fail open rather than blocking launch
                return true
            }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                lockFD = fd
                return true
            }
            close(fd)
            if attempt + 1 < retries {
                Thread.sleep(forTimeInterval: 0.15)
            }
        }
        return false
    }

    private enum LegacyAgentCheckResult {
        case proceed
        case migrated
        case cancel
    }

    /// If the user previously installed via `make install` (LaunchAgent) and now opens the `.app`,
    /// offer a one-click migration so they don't end up with two menu-bar icons.
    private func checkLegacyLaunchAgentIfNeeded() -> LegacyAgentCheckResult {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let plistURL = home.appendingPathComponent("Library/LaunchAgents/com.hdmi-wake-guard.agent.plist")
        guard FileManager.default.fileExists(atPath: plistURL.path) else {
            return .proceed
        }

        let alert = NSAlert()
        alert.messageText = "Replace older Terminal install?"
        alert.informativeText = "HDMI Wake Guard is already installed as a background LaunchAgent from Terminal. Unload and replace it with this app so you don't get two menu-bar icons?"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Replace & Continue")
        alert.addButton(withTitle: "Quit")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else {
            return .cancel
        }

        let uid = getuid()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["bootout", "gui/\(uid)/com.hdmi-wake-guard.agent"]
        try? p.run()
        p.waitUntilExit()

        try? FileManager.default.removeItem(at: plistURL)
        let legacyAppDir = home.appendingPathComponent("Library/Application Support/hdmi-wake-guard")
        try? FileManager.default.removeItem(at: legacyAppDir)
        log("Migrated from legacy LaunchAgent to bundled app")
        return .migrated
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = item.button {
            if let img = NSImage(systemSymbolName: "display", accessibilityDescription: "HDMI Wake Guard") {
                img.isTemplate = true
                btn.image = img
            } else {
                btn.title = "HWG"
            }
            btn.toolTip = "HDMI Wake Guard v\(appVersion) (Auto-recover stuck HDMI 2.0 wakes)"
        }

        let menu = NSMenu()
        menu.delegate = self
        let statusEntry = NSMenuItem(title: "Watching wakes • Auto-recover ON", action: nil, keyEquivalent: "")
        statusEntry.isEnabled = false
        menu.addItem(statusEntry)
        self.statusMenuItem = statusEntry

        let toggleItem = NSMenuItem(title: "Auto-Recover Stuck HDMI Wake", action: #selector(menuToggleAutoRecover), keyEquivalent: "")
        toggleItem.target = self
        toggleItem.state = .on
        menu.addItem(toggleItem)
        self.autoRecoverMenuItem = toggleItem

        let soundItem = NSMenuItem(title: "Sound on Recovery", action: #selector(menuToggleSound), keyEquivalent: "")
        soundItem.target = self
        soundItem.state = soundOnRecovery ? .on : .off
        menu.addItem(soundItem)
        self.soundMenuItem = soundItem

        if isBundledApp, #available(macOS 13.0, *) {
            let loginItem = NSMenuItem(title: "Start at Login", action: #selector(menuToggleStartAtLogin), keyEquivalent: "")
            loginItem.target = self
            loginItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
            menu.addItem(loginItem)
            self.startAtLoginMenuItem = loginItem
        }

        menu.addItem(.separator())

        let recoverNowItem = NSMenuItem(title: "Recover Display Now   ⌃⌥⌘R", action: #selector(menuRecoverNow), keyEquivalent: "")
        recoverNowItem.target = self
        menu.addItem(recoverNowItem)

        let viewLogItem = NSMenuItem(title: "View Log", action: #selector(menuViewLog), keyEquivalent: "")
        viewLogItem.target = self
        menu.addItem(viewLogItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit HDMI Wake Guard", action: #selector(menuQuit), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item
    }

    private func registerHotKey() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { (_, eventRef, userData) -> OSStatus in
                guard let userData = userData, let eventRef = eventRef else { return noErr }
                var hkID = EventHotKeyID()
                let err = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                if err == noErr && hkID.id == 1 {
                    let app = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
                    app.triggerManualRecovery(source: "hotkey")
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )
        guard installStatus == noErr else {
            log("WARNING: InstallEventHandler failed (\(installStatus))")
            return
        }

        let sig: OSType = 0x48574744 // 'HWGD'
        let mods: UInt32 = UInt32(cmdKey | optionKey | controlKey)
        let reg = RegisterEventHotKey(
            UInt32(kVK_ANSI_R),
            mods,
            EventHotKeyID(signature: sig, id: 1),
            GetApplicationEventTarget(),
            0,
            &hotKeyRefRetry
        )
        log("Hotkey ⌃⌥⌘R registration: \(reg == noErr ? "OK" : "ERR \(reg)")")
    }

    private func registerWakeObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(onScreensDidWake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        nc.addObserver(self, selector: #selector(onSystemDidWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    @objc private func onScreensDidWake(_ note: Notification) {
        scheduleChecks(source: "screensDidWake", delay1: 5.5, delay2: 9.5)
    }

    @objc private func onSystemDidWake(_ note: Notification) {
        scheduleChecks(source: "systemDidWake", delay1: 6.0, delay2: 10.0)
    }

    private func scheduleChecks(source: String, delay1: Double, delay2: Double) {
        stateLock.lock()
        let suppressed = isRecovering || Date() < suppressWakeUntil || !autoRecoverEnabled
        stateLock.unlock()
        if suppressed { return }

        pendingCheck1?.cancel()
        pendingCheck2?.cancel()

        let c1 = DispatchWorkItem { [weak self] in
            self?.checkAndRecoverIfStorming(trigger: "\(source)+\(delay1)s")
        }
        let c2 = DispatchWorkItem { [weak self] in
            self?.checkAndRecoverIfStorming(trigger: "\(source)+\(delay2)s")
        }
        pendingCheck1 = c1
        pendingCheck2 = c2

        workQueue.asyncAfter(deadline: .now() + delay1, execute: c1)
        workQueue.asyncAfter(deadline: .now() + delay2, execute: c2)
    }

    private func checkAndRecoverIfStorming(trigger: String) {
        stateLock.lock()
        let skip = !autoRecoverEnabled || isRecovering || Date().timeIntervalSince(lastRecoveryFinished) < 90.0
        stateLock.unlock()
        if skip { return }

        let analyses = StormDetector.scanAllPorts()
        let stormingPorts = analyses.filter { $0.storm }
        guard !stormingPorts.isEmpty else {
            return
        }

        pendingCheck1?.cancel()
        pendingCheck2?.cancel()
        let summary = stormingPorts
            .map { "\($0.productName ?? $0.portName): \($0.reason) pairs=\($0.doublePairOffsetsSec)" }
            .joined(separator: "; ")
        log("STORM DETECTED [\(trigger)] on \(summary)")
        executeRecovery(stormingPorts: stormingPorts, manual: false)
    }

    private func triggerManualRecovery(source: String) {
        let now = Date()
        stateLock.lock()
        let tooSoon = now.timeIntervalSince(lastManualTrigger) < 2.0
        if !tooSoon { lastManualTrigger = now }
        stateLock.unlock()
        if tooSoon { return }

        log("Manual recovery triggered (\(source))")
        workQueue.async { [weak self] in
            guard let self = self else { return }
            self.executeRecovery(stormingPorts: [], manual: true)
        }
    }

    private func executeRecovery(stormingPorts: [StormAnalysis], manual: Bool) {
        stateLock.lock()
        if isRecovering {
            stateLock.unlock()
            return
        }
        isRecovering = true
        suppressWakeUntil = Date().addingTimeInterval(35.0)
        stateLock.unlock()

        defer {
            stateLock.lock()
            isRecovering = false
            lastRecoveryFinished = Date()
            suppressWakeUntil = Date().addingTimeInterval(15.0)
            stateLock.unlock()
        }

        updateMenuStatus("Recovering external display...")
        let outcome = RecoveryEngine.runRecovery(
            stormingPorts: stormingPorts,
            manual: manual,
            onBeforeStep2: { [weak self] in
                self?.stateLock.lock()
                self?.suppressWakeUntil = Date().addingTimeInterval(25.0)
                self?.stateLock.unlock()
            },
            log: { [weak self] msg in self?.log(msg) }
        )

        let tf = DateFormatter()
        tf.dateFormat = "HH:mm"
        let stamp = tf.string(from: Date())

        stateLock.lock()
        let playChime = soundOnRecovery
        stateLock.unlock()

        switch outcome {
        case .recoveredStep1:
            updateMenuStatus("Recovered via mode bounce at \(stamp)")
            if playChime { playSystemSound("/System/Library/Sounds/Glass.aiff") }
        case .recoveredStep2:
            updateMenuStatus("Recovered via DP cycle at \(stamp)")
            if playChime { playSystemSound("/System/Library/Sounds/Glass.aiff") }
        case .skipped(let details):
            log("Recovery skipped: \(details)")
            updateMenuStatus("Watching wakes • Auto-recover \(autoRecoverEnabled ? "ON" : "OFF")")
        case .failed(let details):
            log("Recovery failed: \(details)")
            updateMenuStatus("Last recovery failed at \(stamp)")
            if playChime { playSystemSound("/System/Library/Sounds/Basso.aiff") }
        }
    }

    private func playSystemSound(_ path: String) {
        DispatchQueue.main.async {
            NSSound(contentsOfFile: path, byReference: true)?.play()
        }
    }

    @objc private func menuToggleAutoRecover() {
        stateLock.lock()
        autoRecoverEnabled.toggle()
        let on = autoRecoverEnabled
        stateLock.unlock()
        autoRecoverMenuItem?.state = on ? .on : .off
        updateMenuStatus("Watching wakes • Auto-recover \(on ? "ON" : "OFF")")
        log("Auto-recover toggled -> \(on ? "ON" : "OFF")")
    }

    @objc private func menuToggleSound() {
        stateLock.lock()
        soundOnRecovery.toggle()
        let on = soundOnRecovery
        stateLock.unlock()
        prefs.set(on, forKey: soundPrefKey)
        soundMenuItem?.state = on ? .on : .off
        log("Sound on recovery toggled -> \(on ? "ON" : "OFF")")
        if on {
            playSystemSound("/System/Library/Sounds/Glass.aiff")
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        if #available(macOS 13.0, *), let item = startAtLoginMenuItem {
            item.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        }
    }

    @available(macOS 13.0, *)
    @objc private func menuToggleStartAtLogin() {
        let service = SMAppService.mainApp
        let path = Bundle.main.bundlePath
        let downloadsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads").path + "/"
        if service.status != .enabled && (path.contains("/AppTranslocation/") || path.hasPrefix(downloadsDir)) {
            let alert = NSAlert()
            alert.messageText = "Move HDMI Wake Guard to Applications first"
            alert.informativeText = "Drag HDMI Wake Guard.app into your Applications folder, reopen it from there, and then enable Start at Login (so macOS doesn't block or break login startup from Downloads)."
            alert.alertStyle = .informational
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            return
        }
        do {
            if service.status == .enabled {
                try service.unregister()
                log("Start at Login disabled")
            } else {
                try service.register()
                log("Start at Login enabled (status=\(service.status.rawValue))")
                if service.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
        } catch {
            log("Start at Login toggle failed: \(error.localizedDescription)")
            let alert = NSAlert()
            alert.messageText = "Could not update Start at Login"
            alert.informativeText = "Make sure HDMI Wake Guard is in your Applications folder, then try again or enable it under System Settings → General → Login Items.\n\n(\(error.localizedDescription))"
            alert.alertStyle = .informational
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
        startAtLoginMenuItem?.state = (service.status == .enabled) ? .on : .off
    }

    @objc private func menuRecoverNow() { triggerManualRecovery(source: "menu") }
    @objc private func menuViewLog() { NSWorkspace.shared.open(logURL) }
    @objc private func menuQuit() { NSApp.terminate(nil) }
}
