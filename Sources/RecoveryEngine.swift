import CoreGraphics
import Foundation

enum RecoveryOutcome {
    case recoveredStep1(details: String)
    case recoveredStep2(details: String)
    case failed(details: String)
    case skipped(details: String)
}

enum RecoveryEngine {
    /// Bounces refresh rate on matching external display(s) to the lowest available rate
    /// at identical logical + pixel resolution (e.g., 85Hz -> 30Hz -> 85Hz), crossing below
    /// HDMI 2.0's 340 MHz TMDS scrambling threshold to force a clean SCDC/TMDS reconfigure
    /// without moving or resizing any windows.
    static func bounceExternalDisplayModes(
        preferredWidth: Int? = nil,
        preferredHeight: Int? = nil,
        holdSeconds: Double = 2.5,
        log: (String) -> Void
    ) -> Bool {
        var displayCount: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &displayCount)
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        if displayCount > 0 {
            CGGetOnlineDisplayList(displayCount, &displays, &displayCount)
        }

        let externalIDs = displays.filter { CGDisplayIsBuiltin($0) == 0 }
        guard !externalIDs.isEmpty else {
            log("ModeBounce: no online external displays found")
            return false
        }

        // If we know the storming port's native dimensions, target matching display(s) first.
        var targets = externalIDs
        if let pw = preferredWidth, let ph = preferredHeight {
            let matched = externalIDs.filter { id in
                guard let m = CGDisplayCopyDisplayMode(id) else { return false }
                return m.pixelWidth == pw && m.pixelHeight == ph
            }
            if !matched.isEmpty {
                targets = matched
            }
        }

        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        var pairs: [(id: CGDirectDisplayID, original: CGDisplayMode, low: CGDisplayMode)] = []

        for extID in targets {
            guard let original = CGDisplayCopyDisplayMode(extID),
                  let allModes = CGDisplayCopyAllDisplayModes(extID, opts) as? [CGDisplayMode] else {
                continue
            }
            let sameSizeOtherHz = allModes.filter { m in
                m.width == original.width
                    && m.height == original.height
                    && m.pixelWidth == original.pixelWidth
                    && m.pixelHeight == original.pixelHeight
                    && abs(m.refreshRate - original.refreshRate) > 1.0
            }
            if let lowest = sameSizeOtherHz.min(by: { $0.refreshRate < $1.refreshRate }) {
                pairs.append((extID, original, lowest))
            } else {
                log("ModeBounce: display \(extID) has no alternate refresh rate at \(original.width)x\(original.height)")
            }
        }

        guard !pairs.isEmpty else { return false }

        func applyBatch(_ apply: (CGDisplayConfigRef) -> Bool, label: String) -> Bool {
            var config: CGDisplayConfigRef?
            let beginErr = CGBeginDisplayConfiguration(&config)
            guard beginErr == .success, let cfg = config else {
                log("ModeBounce: CGBeginDisplayConfiguration(\(label)) failed: \(beginErr.rawValue)")
                return false
            }
            guard apply(cfg) else {
                CGCancelDisplayConfiguration(cfg)
                return false
            }
            // .forSession ensures permanent user display prefs are never overwritten
            let doneErr = CGCompleteDisplayConfiguration(cfg, .forSession)
            if doneErr != .success {
                log("ModeBounce: CGCompleteDisplayConfiguration(\(label)) failed: \(doneErr.rawValue)")
                return false
            }
            return true
        }

        for p in pairs {
            log("ModeBounce: display \(p.id) \(p.original.width)x\(p.original.height) \(p.original.refreshRate)Hz -> \(p.low.refreshRate)Hz (hold \(holdSeconds)s)")
        }

        let switchedDown = applyBatch({ cfg in
            for p in pairs {
                let err = CGConfigureDisplayWithDisplayMode(cfg, p.id, p.low, nil)
                if err != .success {
                    log("ModeBounce: configure low mode on display \(p.id) failed: \(err.rawValue)")
                    return false
                }
            }
            return true
        }, label: "low")

        guard switchedDown else { return false }
        Thread.sleep(forTimeInterval: holdSeconds)

        for p in pairs {
            log("ModeBounce: restoring display \(p.id) -> \(p.original.refreshRate)Hz")
        }

        return applyBatch({ cfg in
            for p in pairs {
                let err = CGConfigureDisplayWithDisplayMode(cfg, p.id, p.original, nil)
                if err != .success {
                    log("ModeBounce: restore mode on display \(p.id) failed: \(err.rawValue)")
                    return false
                }
            }
            return true
        }, label: "restore")
    }

    /// Runs the escalating 2-step recovery sequence (Step 1: cross-340MHz mode bounce,
    /// Step 2 fallback: DisplayPort link sleep/wake via pmset + caffeinate).
    static func runRecovery(
        stormingPort: StormAnalysis?,
        manual: Bool,
        onBeforeStep2: () -> Void,
        log: (String) -> Void
    ) -> RecoveryOutcome {
        // Step 1: Refresh-rate bounce
        let step1OK = bounceExternalDisplayModes(
            preferredWidth: stormingPort?.maxWidth,
            preferredHeight: stormingPort?.maxHeight,
            holdSeconds: 2.5,
            log: log
        )

        if step1OK {
            // Allow restored mode to settle, snapshot EventTime baseline, then observe >5.01s
            Thread.sleep(forTimeInterval: 1.2)
            let baselines = Dictionary(
                uniqueKeysWithValues: StormDetector.scanAllPorts().map { ($0.portName, $0.lastEventTime) }
            )
            log("Step 1 settled; observing 6.0s for new double-IRQ pairs...")
            Thread.sleep(forTimeInterval: 6.0)

            let postStep1 = StormDetector.scanAllPorts(sinceEventTimeByPort: baselines)
            if let stillStorming = postStep1.first(where: { $0.storm }) {
                log("Step 1 did NOT clear storm on \(stillStorming.portName) (\(stillStorming.reason)) -> escalating to Step 2")
            } else {
                log("Step 1 cleared storm (post-action quiet)")
                return .recoveredStep1(details: "mode bounce cleared IRQ storm")
            }
        } else {
            log("Step 1 could not apply mode bounce")
            if manual {
                let liveStorm = StormDetector.scanAllPorts().first(where: { $0.storm })
                if liveStorm == nil {
                    return .skipped(details: "mode bounce unavailable and no active storm detected")
                }
            }
        }

        // Step 2 fallback: Full DisplayPort link teardown & re-train (works even if CG mode change is blocked)
        onBeforeStep2()
        log("Step 2: pmset displaysleepnow -> 4.5s -> caffeinate -u -t 5")
        runShell("/usr/bin/pmset", ["displaysleepnow"], log: log)
        Thread.sleep(forTimeInterval: 4.5)
        runShell("/usr/bin/caffeinate", ["-u", "-t", "5"], log: log)

        Thread.sleep(forTimeInterval: 6.2)
        let postStep2 = StormDetector.scanAllPorts()
        if let stillStorming = postStep2.first(where: { $0.storm }) {
            log("Step 2 did NOT clear storm on \(stillStorming.portName) (\(stillStorming.reason))")
            return .failed(details: stillStorming.reason)
        }
        log("Step 2 cleared storm")
        return .recoveredStep2(details: "DP sleep/wake cycle cleared IRQ storm")
    }

    @discardableResult
    private static func runShell(_ path: String, _ args: [String], log: (String) -> Void) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        } catch {
            log("Shell command failed (\(path)): \(error)")
            return -1
        }
    }
}
