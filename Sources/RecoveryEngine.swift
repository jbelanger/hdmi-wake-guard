import Cocoa
import CoreGraphics
import Foundation
import IOKit.graphics

enum RecoveryOutcome {
    case recoveredStep1(details: String)
    case recoveredStep2(details: String)
    case failed(details: String)
    case skipped(details: String)
}

struct DisplayModeDescriptor: Equatable {
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshRate: Double
    let isUsableForDesktopGUI: Bool

    init(
        width: Int,
        height: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        refreshRate: Double,
        isUsableForDesktopGUI: Bool = true
    ) {
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
        self.isUsableForDesktopGUI = isUsableForDesktopGUI
    }

    init(cgMode: CGDisplayMode) {
        self.width = cgMode.width
        self.height = cgMode.height
        self.pixelWidth = cgMode.pixelWidth
        self.pixelHeight = cgMode.pixelHeight
        self.refreshRate = cgMode.refreshRate
        self.isUsableForDesktopGUI = cgMode.isUsableForDesktopGUI()
    }

    var isHiDPI: Bool {
        pixelWidth > width || pixelHeight > height
    }

    var pixelArea: Int {
        pixelWidth * pixelHeight
    }

    var formatted: String {
        let hz = refreshRate > 0 ? String(format: " %.1fHz", refreshRate) : ""
        if pixelWidth != width || pixelHeight != height {
            return "\(width)x\(height) (px \(pixelWidth)x\(pixelHeight))\(hz)"
        }
        return "\(width)x\(height)\(hz)"
    }
}

enum BounceStrategy: String, Equatable {
    case refreshRate = "refresh-rate"
    case resolution = "resolution"
}

struct ModeBounceChoice: Equatable {
    let index: Int
    let strategy: BounceStrategy
}

struct OnlineDisplayInfo: Equatable {
    let id: CGDirectDisplayID
    let name: String?
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let nativePixelWidth: Int?
    let nativePixelHeight: Int?
}

enum RecoveryEngine {
    /// Standard CEA-861 / VESA hardware timing dimensions (longEdge, shortEdge), ordered to prefer
    /// widely supported lower wire timings (1080p, 720p, then common VESA modes) over GPU-scaled
    /// virtual resolutions that may keep the same physical wire timing active.
    private static let standardHardwareTimings: [(Int, Int)] = [
        (1920, 1080),
        (1280, 720),
        (1680, 1050),
        (1600, 900),
        (1440, 900),
        (1280, 1024),
        (1280, 800),
        (1024, 768),
    ]

    /// Matches a macOS `NSScreen.localizedName` against an IOKit `DisplayHints.ProductName`,
    /// including duplicate-display suffixes like `"LG ULTRAGEAR (1)"`.
    static func displayNameMatches(screenName: String, productName: String) -> Bool {
        let s = screenName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let p = productName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty, !p.isEmpty else { return false }
        return s == p || s.hasPrefix(p + " (")
    }

    /// Selects which online external display IDs to target.
    /// - Empty `stormingPorts` (e.g., manual recovery or `--bounce`) targets all external displays.
    /// - Non-empty `stormingPorts` targets the union of displays matching any storming port
    ///   (by display name first, then native/current dimensions), falling back to all displays if unmatched.
    static func selectTargetDisplays(
        displays: [OnlineDisplayInfo],
        stormingPorts: [StormAnalysis]
    ) -> [CGDirectDisplayID] {
        guard !displays.isEmpty else { return [] }
        guard !stormingPorts.isEmpty else { return displays.map(\.id) }

        var matchedIDs: [CGDirectDisplayID] = []
        var seen = Set<CGDirectDisplayID>()

        func add(_ id: CGDirectDisplayID) {
            if seen.insert(id).inserted {
                matchedIDs.append(id)
            }
        }

        for port in stormingPorts {
            var portMatches: [CGDirectDisplayID] = []

            if let productName = port.productName, !productName.isEmpty {
                portMatches = displays
                    .filter { d in
                        guard let name = d.name else { return false }
                        return displayNameMatches(screenName: name, productName: productName)
                    }
                    .map(\.id)
            }

            if portMatches.isEmpty, let pw = port.maxWidth, let ph = port.maxHeight {
                portMatches = displays
                    .filter { d in
                        let nativeMatch = (d.nativePixelWidth == pw && d.nativePixelHeight == ph)
                            || (d.nativePixelWidth == ph && d.nativePixelHeight == pw)
                        let pixelMatch = (d.pixelWidth == pw && d.pixelHeight == ph)
                            || (d.pixelWidth == ph && d.pixelHeight == pw)
                        let logicalMatch = (d.width == pw && d.height == ph)
                            || (d.width == ph && d.height == pw)
                        return nativeMatch || pixelMatch || logicalMatch
                    }
                    .map(\.id)
            }

            for id in portMatches {
                add(id)
            }
        }

        return matchedIDs.isEmpty ? displays.map(\.id) : matchedIDs
    }

    /// Chooses the best temporary bounce mode for a display:
    /// 1. Refresh-rate bounce at identical logical + pixel resolution (zero window rearrangement),
    ///    preferring the lowest positive refresh rate to drop pixel clock below 340 MHz.
    /// 2. Resolution bounce fallback when no alternate refresh rate exists, preferring standard
    ///    non-HiDPI CEA/VESA lower hardware timings (e.g., 1920x1080 or 1280x720) to force a real
    ///    wire timing renegotiation.
    static func chooseBounceMode(
        original: DisplayModeDescriptor,
        candidates: [DisplayModeDescriptor]
    ) -> ModeBounceChoice? {
        func pickLowestRate(
            from list: [(offset: Int, element: DisplayModeDescriptor)]
        ) -> (offset: Int, element: DisplayModeDescriptor)? {
            let positive = list.filter { $0.element.refreshRate > 0 }
            if let best = positive.min(by: { $0.element.refreshRate < $1.element.refreshRate }) {
                return best
            }
            return list.first
        }

        // Tier 1: Same logical + pixel size, different refresh rate
        let sameSizeOtherHz = candidates.enumerated().filter { _, m in
            m.width == original.width
                && m.height == original.height
                && m.pixelWidth == original.pixelWidth
                && m.pixelHeight == original.pixelHeight
                && original.refreshRate > 0
                && m.refreshRate > 0
                && abs(m.refreshRate - original.refreshRate) > 1.0
        }
        if !sameSizeOtherHz.isEmpty {
            let usableHz = sameSizeOtherHz.filter { $0.element.isUsableForDesktopGUI }
            let pool = usableHz.isEmpty ? sameSizeOtherHz : usableHz
            if let chosen = pickLowestRate(from: pool) {
                return ModeBounceChoice(index: chosen.offset, strategy: .refreshRate)
            }
        }

        // Tier 2: Resolution fallback when no alternate refresh rate exists
        let origIsPortrait = original.height > original.width
        let usableDifferent = candidates.enumerated().filter { _, m in
            m.isUsableForDesktopGUI && (
                m.width != original.width
                    || m.height != original.height
                    || m.pixelWidth != original.pixelWidth
                    || m.pixelHeight != original.pixelHeight
            )
        }
        guard !usableDifferent.isEmpty else { return nil }

        // Tier 2a: Standard non-HiDPI hardware timings strictly smaller in pixel area
        for (longEdge, shortEdge) in standardHardwareTimings {
            let targetW = origIsPortrait ? shortEdge : longEdge
            let targetH = origIsPortrait ? longEdge : shortEdge
            let matches = usableDifferent.filter { _, m in
                !m.isHiDPI
                    && m.pixelWidth == targetW
                    && m.pixelHeight == targetH
                    && m.pixelArea < original.pixelArea
            }
            if let chosen = pickLowestRate(from: matches) {
                return ModeBounceChoice(index: chosen.offset, strategy: .resolution)
            }
        }

        // Tier 2b: Standard timings allowing HiDPI if no non-HiDPI standard mode exists
        for (longEdge, shortEdge) in standardHardwareTimings {
            let targetW = origIsPortrait ? shortEdge : longEdge
            let targetH = origIsPortrait ? longEdge : shortEdge
            let matches = usableDifferent.filter { _, m in
                m.width == targetW
                    && m.height == targetH
                    && m.pixelArea < original.pixelArea
            }
            if let chosen = pickLowestRate(from: matches) {
                return ModeBounceChoice(index: chosen.offset, strategy: .resolution)
            }
        }

        // Tier 2c: Nearest smaller usable non-HiDPI desktop resolution (>= 800x600)
        let smallerNonHiDPI = usableDifferent.filter { _, m in
            !m.isHiDPI
                && m.pixelArea < original.pixelArea
                && max(m.width, m.height) >= 800
                && min(m.width, m.height) >= 600
        }
        if !smallerNonHiDPI.isEmpty {
            let sameOrient = smallerNonHiDPI.filter { ($0.element.height > $0.element.width) == origIsPortrait }
            let pool = sameOrient.isEmpty ? smallerNonHiDPI : sameOrient
            if let maxArea = pool.map({ $0.element.pixelArea }).max() {
                let topArea = pool.filter { $0.element.pixelArea == maxArea }
                if let chosen = pickLowestRate(from: topArea) {
                    return ModeBounceChoice(index: chosen.offset, strategy: .resolution)
                }
            }
        }

        // Tier 2d: Any different usable resolution (preferring largest smaller, else smallest larger)
        let smallerAny = usableDifferent.filter { $0.element.pixelArea < original.pixelArea }
        if !smallerAny.isEmpty, let maxArea = smallerAny.map({ $0.element.pixelArea }).max() {
            let top = smallerAny.filter { $0.element.pixelArea == maxArea }
            if let chosen = pickLowestRate(from: top) {
                return ModeBounceChoice(index: chosen.offset, strategy: .resolution)
            }
        }
        if let minArea = usableDifferent.map({ $0.element.pixelArea }).min() {
            let bottom = usableDifferent.filter { $0.element.pixelArea == minArea }
            if let chosen = pickLowestRate(from: bottom) {
                return ModeBounceChoice(index: chosen.offset, strategy: .resolution)
            }
        }
        return nil
    }

    private static func screenNamesByDisplayID() -> [CGDirectDisplayID: String] {
        let read: () -> [CGDirectDisplayID: String] = {
            var map: [CGDirectDisplayID: String] = [:]
            for screen in NSScreen.screens {
                if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    map[CGDirectDisplayID(num.uint32Value)] = screen.localizedName
                }
            }
            return map
        }
        if Thread.isMainThread {
            return read()
        }
        return DispatchQueue.main.sync(execute: read)
    }

    private static func nativePixelSize(from modes: [CGDisplayMode]) -> (Int, Int)? {
        let nativeBit = UInt32(kDisplayModeNativeFlag)
        if let native = modes.first(where: { ($0.ioFlags & nativeBit) != 0 }) {
            return (native.pixelWidth, native.pixelHeight)
        }
        let nonHiDPI = modes.filter { $0.isUsableForDesktopGUI() && $0.pixelWidth == $0.width && $0.pixelHeight == $0.height }
        if let largest = nonHiDPI.max(by: { ($0.pixelWidth * $0.pixelHeight) < ($1.pixelWidth * $1.pixelHeight) }) {
            return (largest.pixelWidth, largest.pixelHeight)
        }
        return nil
    }

    /// Bounces refresh rate (or resolution as fallback when no alternate refresh rate exists)
    /// on matching external display(s), forcing a clean SCDC/TMDS or DisplayPort timing reconfigure.
    static func bounceExternalDisplayModes(
        stormingPorts: [StormAnalysis] = [],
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

        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let namesByID = screenNamesByDisplayID()

        var modeCache: [CGDirectDisplayID: (original: CGDisplayMode, all: [CGDisplayMode])] = [:]
        var onlineInfos: [OnlineDisplayInfo] = []
        for extID in externalIDs {
            guard let original = CGDisplayCopyDisplayMode(extID),
                  let allModes = CGDisplayCopyAllDisplayModes(extID, opts) as? [CGDisplayMode] else {
                continue
            }
            modeCache[extID] = (original, allModes)
            let native = nativePixelSize(from: allModes)
            onlineInfos.append(OnlineDisplayInfo(
                id: extID,
                name: namesByID[extID],
                width: original.width,
                height: original.height,
                pixelWidth: original.pixelWidth,
                pixelHeight: original.pixelHeight,
                nativePixelWidth: native?.0,
                nativePixelHeight: native?.1
            ))
        }

        let targets = selectTargetDisplays(displays: onlineInfos, stormingPorts: stormingPorts)

        struct BouncePlan {
            let id: CGDirectDisplayID
            let label: String
            let original: CGDisplayMode
            let originalDesc: DisplayModeDescriptor
            let target: CGDisplayMode
            let targetDesc: DisplayModeDescriptor
            let strategy: BounceStrategy
        }

        var plans: [BouncePlan] = []
        for extID in targets {
            guard let cached = modeCache[extID] else { continue }
            let origDesc = DisplayModeDescriptor(cgMode: cached.original)
            let candidateDescs = cached.all.map { DisplayModeDescriptor(cgMode: $0) }
            let nameSuffix = namesByID[extID].map { " (\($0))" } ?? ""
            let label = "display \(extID)\(nameSuffix)"

            guard let choice = chooseBounceMode(original: origDesc, candidates: candidateDescs) else {
                log("ModeBounce: \(label) has no alternate refresh rate or resolution available from \(origDesc.formatted)")
                continue
            }
            let targetMode = cached.all[choice.index]
            let targetDesc = candidateDescs[choice.index]
            if choice.strategy == .resolution {
                log("ModeBounce: \(label) has no alternate refresh rate at \(origDesc.formatted); using resolution fallback")
            }
            plans.append(BouncePlan(
                id: extID,
                label: label,
                original: cached.original,
                originalDesc: origDesc,
                target: targetMode,
                targetDesc: targetDesc,
                strategy: choice.strategy
            ))
        }

        guard !plans.isEmpty else { return false }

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

        for p in plans {
            log("ModeBounce: \(p.label) \(p.originalDesc.formatted) -> \(p.targetDesc.formatted) [\(p.strategy.rawValue)] (hold \(holdSeconds)s)")
        }

        var appliedPlans: [BouncePlan] = []
        let switchedDown = applyBatch({ cfg in
            for p in plans {
                let err = CGConfigureDisplayWithDisplayMode(cfg, p.id, p.target, nil)
                if err == .success {
                    appliedPlans.append(p)
                } else {
                    log("ModeBounce: configure \(p.strategy.rawValue) mode on \(p.label) failed: \(err.rawValue)")
                }
            }
            return !appliedPlans.isEmpty
        }, label: "bounce")

        guard switchedDown else { return false }
        Thread.sleep(forTimeInterval: holdSeconds)

        for p in appliedPlans {
            log("ModeBounce: restoring \(p.label) -> \(p.originalDesc.formatted)")
        }

        let batchRestored = applyBatch({ cfg in
            var anyConfigured = false
            for p in appliedPlans {
                let err = CGConfigureDisplayWithDisplayMode(cfg, p.id, p.original, nil)
                if err == .success {
                    anyConfigured = true
                } else {
                    log("ModeBounce: restore mode on \(p.label) failed: \(err.rawValue)")
                }
            }
            return anyConfigured
        }, label: "restore")

        if batchRestored {
            return true
        }

        // Safety fallback: restore each display individually if the combined transaction failed
        var allIndividuallyRestored = true
        for p in appliedPlans {
            let ok = applyBatch({ cfg in
                let err = CGConfigureDisplayWithDisplayMode(cfg, p.id, p.original, nil)
                if err != .success {
                    log("ModeBounce: individual restore on \(p.label) failed: \(err.rawValue)")
                    return false
                }
                return true
            }, label: "restore-\(p.id)")
            if !ok { allIndividuallyRestored = false }
        }
        return allIndividuallyRestored
    }

    /// Runs the escalating 2-step recovery sequence (Step 1: refresh-rate or resolution mode bounce,
    /// Step 2 fallback: DisplayPort link sleep/wake via pmset + caffeinate).
    static func runRecovery(
        stormingPorts: [StormAnalysis],
        manual: Bool,
        onBeforeStep2: () -> Void,
        log: (String) -> Void
    ) -> RecoveryOutcome {
        // Step 1: Mode bounce (manual recovery always targets all external displays)
        let step1OK = bounceExternalDisplayModes(
            stormingPorts: manual ? [] : stormingPorts,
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
