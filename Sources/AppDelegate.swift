import Cocoa
import Carbon
import Darwin
import Foundation
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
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
    private let autoRecoverPrefKey = "autoRecoverEnabled"
    private let logURL: URL
    private let workQueue = DispatchQueue(label: "com.hdmi-wake-guard.work", qos: .userInitiated)
    private let stateLock = NSLock()
    private let logLock = NSLock()
    private let logDateFormatter: ISO8601DateFormatter = {
        let df = ISO8601DateFormatter()
        df.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return df
    }()

    /// Ignore manual triggers for this long after an active recovery finishes (queued double presses).
    private let manualCooldownSeconds = 5.0

    private var autoRecoverEnabled = true
    private var soundOnRecovery = false
    private var isRecovering = false
    private var suppressWakeUntil: Date = .distantPast
    private var lastRecoveryFinished: Date = .distantPast
    private var lastManualTrigger: Date = .distantPast

    // Only touched on workQueue.
    private var pendingCheck1: DispatchWorkItem?
    private var pendingCheck2: DispatchWorkItem?
    private var pendingConfirm: DispatchWorkItem?

    override init() {
        let logsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        self.logURL = logsDir.appendingPathComponent("hdmi-wake-guard.log")
        self.soundOnRecovery = prefs.bool(forKey: soundPrefKey)
        self.autoRecoverEnabled = (prefs.object(forKey: autoRecoverPrefKey) as? Bool) ?? true
        super.init()
    }

    /// Thread-safe: called from the main thread and from workQueue.
    func log(_ message: String) {
        logLock.lock()
        defer { logLock.unlock() }

        let line = "[\(logDateFormatter.string(from: Date()))] \(message)\n"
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
        log("hdmi-wake-guard v\(appVersion) started (mode=\(isBundledApp ? "app" : "cli"), auto-recover=\(autoRecoverEnabled ? "ON" : "OFF"), sound=\(soundOnRecovery ? "ON" : "OFF"), hotkey=⌃⌥⌘R, external ports: \(desc.isEmpty ? "none" : desc))")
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
        let statusEntry = NSMenuItem(title: "Watching wakes • Auto-recover \(autoRecoverEnabled ? "ON" : "OFF")", action: nil, keyEquivalent: "")
        statusEntry.isEnabled = false
        menu.addItem(statusEntry)
        self.statusMenuItem = statusEntry

        let toggleItem = NSMenuItem(title: "Auto-Recover Stuck HDMI Wake", action: #selector(menuToggleAutoRecover), keyEquivalent: "")
        toggleItem.target = self
        toggleItem.state = autoRecoverEnabled ? .on : .off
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
        // Check and confirm work items are only created, run and cancelled on workQueue.
        workQueue.async { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let suppressed = self.isRecovering || Date() < self.suppressWakeUntil || !self.autoRecoverEnabled
            self.stateLock.unlock()
            if suppressed { return }

            self.cancelPendingChecks()

            let c1 = DispatchWorkItem { [weak self] in
                self?.checkForStorm(trigger: "\(source)+\(delay1)s")
            }
            let c2 = DispatchWorkItem { [weak self] in
                self?.checkForStorm(trigger: "\(source)+\(delay2)s")
            }
            self.pendingCheck1 = c1
            self.pendingCheck2 = c2

            self.workQueue.asyncAfter(deadline: .now() + delay1, execute: c1)
            self.workQueue.asyncAfter(deadline: .now() + delay2, execute: c2)
        }
    }

    /// workQueue only.
    private func cancelPendingChecks() {
        pendingCheck1?.cancel()
        pendingCheck1 = nil
        pendingCheck2?.cancel()
        pendingCheck2 = nil
        pendingConfirm?.cancel()
        pendingConfirm = nil
    }

    private func autoRecoveryBlocked() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return !autoRecoverEnabled || isRecovering || Date().timeIntervalSince(lastRecoveryFinished) < 90.0
    }

    /// Wake check (workQueue). A storm signature is only a candidate: it can be a single self-resolving
    /// retry or a one-off burst. Recovery starts only if the storm is still repeating a few seconds later.
    /// Ports whose display(s) run at or below 340 MHz are ignored before cancelling `pendingCheck2` so a
    /// noisy low-bandwidth monitor can't starve a late stuck wake on a second high-bandwidth monitor.
    private func checkForStorm(trigger: String) {
        if autoRecoveryBlocked() { return }
        guard pendingConfirm == nil else { return }

        let rawCandidates = StormDetector.scanAllPorts().filter { $0.storm }
        guard !rawCandidates.isEmpty else { return }

        let filtered = RecoveryEngine.filterAutoRecoveryCandidates(rawCandidates)
        if !filtered.skippedLowBandwidth.isEmpty {
            let names = filtered.skippedLowBandwidth.map(\.label).joined(separator: ", ")
            log("Ignoring storm signature [\(trigger)] on \(names): display at or below 340 MHz HDMI 2.0 scrambling threshold (use ⌃⌥⌘R to bounce manually)")
        }
        guard !filtered.eligible.isEmpty else { return }

        pendingCheck1?.cancel()
        pendingCheck2?.cancel()
        scheduleConfirmation(candidates: filtered.eligible, trigger: trigger, allowFollowUp: true)
    }

    private func scheduleConfirmation(candidates: [StormAnalysis], trigger: String, allowFollowUp: Bool) {
        let wait = StormDetector.repeatWindowSeconds
        log("Storm signature [\(trigger)] on \(describe(candidates)); checking that it repeats over the next \(wait)s")
        let confirm = DispatchWorkItem { [weak self] in
            self?.confirmAndRecover(candidates: candidates, trigger: trigger, allowFollowUp: allowFollowUp)
        }
        pendingConfirm = confirm
        workQueue.asyncAfter(deadline: .now() + wait, execute: confirm)
    }

    private func confirmAndRecover(candidates: [StormAnalysis], trigger: String, allowFollowUp: Bool) {
        pendingConfirm = nil
        if autoRecoveryBlocked() { return }

        let currentPorts = StormDetector.readExternalPorts()
        let confirmed = StormDetector.confirmStorms(candidates: candidates, in: currentPorts)
        if !confirmed.isEmpty {
            log("STORM DETECTED [\(trigger)] on \(describe(confirmed))")
            guard beginRecovery() else { return }
            let outcome = performRecovery(stormingPorts: confirmed, manual: false)
            if case .skipped = outcome {
                // Fall through to allowFollowUp in case another port started storming after check2 was cancelled.
            } else {
                return
            }
        } else {
            log("Storm signature on \(candidates.map(\.label).joined(separator: ", ")) did not repeat; no recovery needed")
        }

        // If another eligible port (not in `candidates`) started storming while we waited (e.g. a late pair at
        // +7–9s on a second monitor after cancelling check2), give it one confirmation pass so it isn't missed.
        if allowFollowUp && !autoRecoveryBlocked() {
            let checkedKeys = Set(candidates.map(\.portKey))
            let now = mach_absolute_time()
            let rawLate = currentPorts
                .filter { !checkedKeys.contains($0.portKey) }
                .map { StormDetector.analyze(port: $0, nowTicks: now) }
                .filter { $0.storm }
            let filteredLate = RecoveryEngine.filterAutoRecoveryCandidates(rawLate)
            if !filteredLate.skippedLowBandwidth.isEmpty {
                let names = filteredLate.skippedLowBandwidth.map(\.label).joined(separator: ", ")
                log("Ignoring storm signature [\(trigger)+followup] on \(names): display at or below 340 MHz HDMI 2.0 scrambling threshold (use ⌃⌥⌘R to bounce manually)")
            }
            if !filteredLate.eligible.isEmpty {
                scheduleConfirmation(candidates: filteredLate.eligible, trigger: "\(trigger)+followup", allowFollowUp: false)
            }
        }
    }

    private func describe(_ ports: [StormAnalysis]) -> String {
        ports
            .map { "\($0.label): \($0.reason) pairs=\($0.doublePairOffsetsSec)" }
            .joined(separator: "; ")
    }

    private func triggerManualRecovery(source: String) {
        let now = Date()
        var ignoreReason: String?
        stateLock.lock()
        // Key repeat or a double click within 2s is dropped silently.
        let debounced = now.timeIntervalSince(lastManualTrigger) < 2.0
        if !debounced {
            lastManualTrigger = now
        }
        if debounced {
            // nothing
        } else if isRecovering {
            ignoreReason = "a recovery is already running"
        } else if now.timeIntervalSince(lastRecoveryFinished) < manualCooldownSeconds {
            ignoreReason = "a recovery just finished"
        } else {
            // Reserve the recovery now, so a second trigger can't queue up behind this one.
            isRecovering = true
            suppressWakeUntil = now.addingTimeInterval(35.0)
        }
        stateLock.unlock()

        if debounced { return }
        if let reason = ignoreReason {
            log("Manual recovery (\(source)) ignored: \(reason)")
            return
        }
        log("Manual recovery triggered (\(source))")
        workQueue.async { [weak self] in
            guard let self = self else { return }
            self.cancelPendingChecks()
            self.performRecovery(stormingPorts: [], manual: true)
        }
    }

    /// Marks a recovery as running; false if one already is.
    private func beginRecovery() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if isRecovering { return false }
        isRecovering = true
        suppressWakeUntil = Date().addingTimeInterval(35.0)
        return true
    }

    /// Runs a recovery already reserved by `beginRecovery` or `triggerManualRecovery` (workQueue).
    @discardableResult
    private func performRecovery(stormingPorts: [StormAnalysis], manual: Bool) -> RecoveryOutcome {
        var didAct = false
        defer {
            stateLock.lock()
            isRecovering = false
            if didAct {
                lastRecoveryFinished = Date()
                suppressWakeUntil = Date().addingTimeInterval(15.0)
            } else {
                suppressWakeUntil = .distantPast
            }
            stateLock.unlock()
        }

        updateMenuStatus("Recovering external display...")
        let outcome = RecoveryEngine.runRecovery(
            stormingPorts: stormingPorts,
            manual: manual,
            shouldContinueToStep2: { [weak self] in
                guard let self = self else { return false }
                self.stateLock.lock()
                defer { self.stateLock.unlock() }
                guard self.autoRecoverEnabled else { return false }
                self.suppressWakeUntil = Date().addingTimeInterval(25.0)
                return true
            },
            log: { [weak self] msg in self?.log(msg) }
        )

        let tf = DateFormatter()
        tf.dateFormat = "HH:mm"
        let stamp = tf.string(from: Date())

        stateLock.lock()
        let playChime = soundOnRecovery
        let autoOn = autoRecoverEnabled
        stateLock.unlock()

        switch outcome {
        case .recoveredStep1:
            didAct = true
            updateMenuStatus("Recovered via mode bounce at \(stamp)")
            if playChime { playSystemSound("/System/Library/Sounds/Glass.aiff") }
        case .recoveredStep2:
            didAct = true
            updateMenuStatus("Recovered via DP cycle at \(stamp)")
            if playChime { playSystemSound("/System/Library/Sounds/Glass.aiff") }
        case .skipped(let details):
            log("Recovery skipped: \(details)")
            updateMenuStatus("Watching wakes • Auto-recover \(autoOn ? "ON" : "OFF")")
        case .failed(let details):
            didAct = true
            log("Recovery failed: \(details)")
            updateMenuStatus("Last recovery failed at \(stamp)")
            if playChime { playSystemSound("/System/Library/Sounds/Basso.aiff") }
        }
        return outcome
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
        let recovering = isRecovering
        stateLock.unlock()
        prefs.set(on, forKey: autoRecoverPrefKey)
        autoRecoverMenuItem?.state = on ? .on : .off
        if !recovering {
            updateMenuStatus("Watching wakes • Auto-recover \(on ? "ON" : "OFF")")
        }
        log("Auto-recover toggled -> \(on ? "ON" : "OFF")")
        if !on {
            workQueue.async { [weak self] in self?.cancelPendingChecks() }
        }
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

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(menuRecoverNow) {
            stateLock.lock()
            defer { stateLock.unlock() }
            return !isRecovering
        }
        return true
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
