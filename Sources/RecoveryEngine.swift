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
    let ioFlags: UInt32
    let ioDisplayModeID: Int32

    init(
        width: Int,
        height: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        refreshRate: Double,
        isUsableForDesktopGUI: Bool = true,
        ioFlags: UInt32 = 0,
        ioDisplayModeID: Int32 = 0
    ) {
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
        self.isUsableForDesktopGUI = isUsableForDesktopGUI
        self.ioFlags = ioFlags
        self.ioDisplayModeID = ioDisplayModeID
    }

    init(cgMode: CGDisplayMode) {
        self.width = cgMode.width
        self.height = cgMode.height
        self.pixelWidth = cgMode.pixelWidth
        self.pixelHeight = cgMode.pixelHeight
        self.refreshRate = cgMode.refreshRate
        self.isUsableForDesktopGUI = cgMode.isUsableForDesktopGUI()
        self.ioFlags = cgMode.ioFlags
        self.ioDisplayModeID = cgMode.ioDisplayModeID
    }

    var isHiDPI: Bool {
        pixelWidth > width || pixelHeight > height
    }

    var pixelArea: Int {
        pixelWidth * pixelHeight
    }

    var isInterlaced: Bool {
        (ioFlags & UInt32(kDisplayModeInterlacedFlag)) != 0
    }

    var isTelevision: Bool {
        (ioFlags & UInt32(kDisplayModeTelevisionFlag)) != 0
    }

    var isStretched: Bool {
        (ioFlags & UInt32(kDisplayModeStretchedFlag)) != 0
    }

    var isValid: Bool {
        ioFlags == 0 || (ioFlags & UInt32(kDisplayModeValidFlag)) != 0
    }

    var isSafe: Bool {
        ioFlags == 0 || (ioFlags & UInt32(kDisplayModeSafeFlag)) != 0
    }

    var isCleanPCTiming: Bool {
        isValid && isSafe && !isInterlaced && !isTelevision && !isStretched
    }

    func matches(_ other: DisplayModeDescriptor) -> Bool {
        guard width == other.width,
              height == other.height,
              pixelWidth == other.pixelWidth,
              pixelHeight == other.pixelHeight else {
            return false
        }
        if refreshRate <= 0 && other.refreshRate <= 0 {
            return true
        }
        return abs(refreshRate - other.refreshRate) < 0.5
    }

    var formatted: String {
        let hz = refreshRate > 0 ? String(format: " %.1fHz", refreshRate) : ""
        if pixelWidth != width || pixelHeight != height {
            return "\(width)x\(height) (px \(pixelWidth)x\(pixelHeight))\(hz)"
        }
        return "\(width)x\(height)\(hz)"
    }

    var debugSummary: String {
        let flagsHex = String(format: "0x%x", ioFlags)
        return "\(formatted) id=\(ioDisplayModeID) flags=\(flagsHex) usable=\(isUsableForDesktopGUI)"
    }
}

struct ModeBounceResult: Equatable {
    let bounced: Bool
    let usedResolutionFallback: Bool
    let allRestored: Bool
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

    /// Ranks all matching mode indices in a freshly queried mode list for restoring `target`.
    /// Prefers exact `ioDisplayModeID`, then exact `ioFlags`, matching `isUsableForDesktopGUI`,
    /// clean PC timing flags, and closest refresh rate.
    static func findMatchingModeIndices(
        target: DisplayModeDescriptor,
        in candidates: [DisplayModeDescriptor]
    ) -> [Int] {
        let matches = candidates.enumerated().filter { $0.element.matches(target) }
        return matches.sorted { a, b in
            let aID = (target.ioDisplayModeID != 0 && a.element.ioDisplayModeID == target.ioDisplayModeID) ? 0 : 1
            let bID = (target.ioDisplayModeID != 0 && b.element.ioDisplayModeID == target.ioDisplayModeID) ? 0 : 1
            if aID != bID { return aID < bID }

            let aFlags = (target.ioFlags != 0 && a.element.ioFlags == target.ioFlags) ? 0 : 1
            let bFlags = (target.ioFlags != 0 && b.element.ioFlags == target.ioFlags) ? 0 : 1
            if aFlags != bFlags { return aFlags < bFlags }

            let aUsable = (a.element.isUsableForDesktopGUI == target.isUsableForDesktopGUI) ? 0 : 1
            let bUsable = (b.element.isUsableForDesktopGUI == target.isUsableForDesktopGUI) ? 0 : 1
            if aUsable != bUsable { return aUsable < bUsable }

            let aClean = a.element.isCleanPCTiming ? 0 : 1
            let bClean = b.element.isCleanPCTiming ? 0 : 1
            if aClean != bClean { return aClean < bClean }

            let aDelta = abs(a.element.refreshRate - target.refreshRate)
            let bDelta = abs(b.element.refreshRate - target.refreshRate)
            if abs(aDelta - bDelta) > 0.001 { return aDelta < bDelta }

            return a.offset < b.offset
        }.map(\.offset)
    }

    /// Finds the single best matching mode index in a freshly queried mode list for restoring `target`.
    static func findMatchingModeIndex(
        target: DisplayModeDescriptor,
        in candidates: [DisplayModeDescriptor]
    ) -> Int? {
        findMatchingModeIndices(target: target, in: candidates).first
    }

    /// Fallback matching by logical width/height if exact pixel/refresh match isn't present after a bounce.
    static func findRelaxedMatchingModeIndices(
        target: DisplayModeDescriptor,
        in candidates: [DisplayModeDescriptor]
    ) -> [Int] {
        let matches = candidates.enumerated().filter { _, m in
            m.width == target.width && m.height == target.height && m.isUsableForDesktopGUI
        }
        return matches.sorted { a, b in
            let aHiDPI = (a.element.isHiDPI == target.isHiDPI) ? 0 : 1
            let bHiDPI = (b.element.isHiDPI == target.isHiDPI) ? 0 : 1
            if aHiDPI != bHiDPI { return aHiDPI < bHiDPI }

            let aClean = a.element.isCleanPCTiming ? 0 : 1
            let bClean = b.element.isCleanPCTiming ? 0 : 1
            if aClean != bClean { return aClean < bClean }

            let aDelta = abs(a.element.refreshRate - target.refreshRate)
            let bDelta = abs(b.element.refreshRate - target.refreshRate)
            if abs(aDelta - bDelta) > 0.001 { return aDelta < bDelta }

            return a.offset < b.offset
        }.map(\.offset)
    }

    /// Chooses the best temporary bounce mode for a display:
    /// 1. Refresh-rate bounce at identical logical + pixel resolution (zero window rearrangement),
    ///    preferring standard ~60Hz when dropping from high refresh (>61Hz) or a lower PC rate
    ///    (>=29Hz, e.g. 30Hz on 4K60) to drop pixel clock below 340 MHz without grabbing 24Hz/50Hz TV modes.
    /// 2. Resolution bounce fallback when no alternate refresh rate exists, preferring standard
    ///    non-HiDPI CEA/VESA lower hardware timings (e.g., 1920x1080 or 1280x720) at standard ~60Hz
    ///    (avoiding interlaced/TV/stretched/unsafe modes and PAL 50Hz / cinema 24Hz timings).
    static func chooseBounceMode(
        original: DisplayModeDescriptor,
        candidates: [DisplayModeDescriptor]
    ) -> ModeBounceChoice? {
        func preferCleanModes(
            _ list: [(offset: Int, element: DisplayModeDescriptor)]
        ) -> [(offset: Int, element: DisplayModeDescriptor)] {
            let cleanPC = list.filter { $0.element.isCleanPCTiming }
            if !cleanPC.isEmpty { return cleanPC }
            let safeProg = list.filter { $0.element.isValid && $0.element.isSafe && !$0.element.isInterlaced }
            if !safeProg.isEmpty { return safeProg }
            let prog = list.filter { !$0.element.isInterlaced }
            if !prog.isEmpty { return prog }
            return list
        }

        func pickTier1Rate(
            from rawList: [(offset: Int, element: DisplayModeDescriptor)]
        ) -> (offset: Int, element: DisplayModeDescriptor)? {
            let list = preferCleanModes(rawList)
            let positive = list.filter { $0.element.refreshRate > 0 }
            guard !positive.isEmpty else { return list.first }

            if original.refreshRate > 61.0 {
                let near60 = positive.filter { $0.element.refreshRate >= 58.5 && $0.element.refreshRate <= 61.5 }
                if let best = near60.min(by: { abs($0.element.refreshRate - 60.0) < abs($1.element.refreshRate - 60.0) }) {
                    return best
                }
                let atLeast48 = positive.filter { $0.element.refreshRate >= 48.0 }
                if let best = atLeast48.min(by: { $0.element.refreshRate < $1.element.refreshRate }) {
                    return best
                }
                return positive.min(by: { $0.element.refreshRate < $1.element.refreshRate })
            }

            let lower = positive.filter { $0.element.refreshRate < original.refreshRate }
            if !lower.isEmpty {
                let pcLower = lower.filter { $0.element.refreshRate >= 29.0 }
                let pool = pcLower.isEmpty ? lower : pcLower
                if let best = pool.min(by: { $0.element.refreshRate < $1.element.refreshRate }) {
                    return best
                }
            }
            let near60 = positive.filter { $0.element.refreshRate >= 58.5 && $0.element.refreshRate <= 61.5 }
            if let best = near60.min(by: { abs($0.element.refreshRate - 60.0) < abs($1.element.refreshRate - 60.0) }) {
                return best
            }
            return positive.min(by: { $0.element.refreshRate < $1.element.refreshRate })
        }

        func pickTier2Rate(
            from rawList: [(offset: Int, element: DisplayModeDescriptor)]
        ) -> (offset: Int, element: DisplayModeDescriptor)? {
            let list = preferCleanModes(rawList)
            let positive = list.filter { $0.element.refreshRate > 0 }
            guard !positive.isEmpty else { return list.first }

            let near60 = positive.filter { $0.element.refreshRate >= 58.5 && $0.element.refreshRate <= 61.5 }
            if !near60.isEmpty {
                let targetHz = (original.refreshRate >= 58.5 && original.refreshRate <= 61.5) ? original.refreshRate : 60.0
                if let best = near60.min(by: { abs($0.element.refreshRate - targetHz) < abs($1.element.refreshRate - targetHz) }) {
                    return best
                }
            }
            if original.refreshRate > 0 {
                let atOrBelowOrig = positive.filter { $0.element.refreshRate <= original.refreshRate + 1.0 }
                if let best = atOrBelowOrig.max(by: { $0.element.refreshRate < $1.element.refreshRate }) {
                    return best
                }
                if let best = positive.min(by: { abs($0.element.refreshRate - original.refreshRate) < abs($1.element.refreshRate - original.refreshRate) }) {
                    return best
                }
            }
            return positive.min(by: { $0.element.refreshRate < $1.element.refreshRate })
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
            if let chosen = pickTier1Rate(from: pool) {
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

        // Tier 2a: Standard non-HiDPI progressive hardware timings strictly smaller in pixel area
        for (longEdge, shortEdge) in standardHardwareTimings {
            let targetW = origIsPortrait ? shortEdge : longEdge
            let targetH = origIsPortrait ? longEdge : shortEdge
            let matches = usableDifferent.filter { _, m in
                !m.isHiDPI
                    && !m.isInterlaced
                    && m.isValid
                    && m.pixelWidth == targetW
                    && m.pixelHeight == targetH
                    && m.pixelArea < original.pixelArea
            }
            if let chosen = pickTier2Rate(from: matches) {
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
            if let chosen = pickTier2Rate(from: matches) {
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
                if let chosen = pickTier2Rate(from: topArea) {
                    return ModeBounceChoice(index: chosen.offset, strategy: .resolution)
                }
            }
        }

        // Tier 2d: Any different usable resolution (preferring largest smaller, else smallest larger)
        let smallerAny = usableDifferent.filter { $0.element.pixelArea < original.pixelArea }
        if !smallerAny.isEmpty, let maxArea = smallerAny.map({ $0.element.pixelArea }).max() {
            let top = smallerAny.filter { $0.element.pixelArea == maxArea }
            if let chosen = pickTier2Rate(from: top) {
                return ModeBounceChoice(index: chosen.offset, strategy: .resolution)
            }
        }
        if let minArea = usableDifferent.map({ $0.element.pixelArea }).min() {
            let bottom = usableDifferent.filter { $0.element.pixelArea == minArea }
            if let chosen = pickTier2Rate(from: bottom) {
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
    ) -> ModeBounceResult {
        var displayCount: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &displayCount)
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        if displayCount > 0 {
            CGGetOnlineDisplayList(displayCount, &displays, &displayCount)
        }

        let externalIDs = displays.filter { CGDisplayIsBuiltin($0) == 0 }
        guard !externalIDs.isEmpty else {
            log("ModeBounce: no online external displays found")
            return ModeBounceResult(bounced: false, usedResolutionFallback: false, allRestored: true)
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

        guard !plans.isEmpty else {
            return ModeBounceResult(bounced: false, usedResolutionFallback: false, allRestored: true)
        }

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

        struct RestoreCandidate {
            let mode: CGDisplayMode
            let desc: DisplayModeDescriptor
            let source: String
        }

        func lookupRestoreCandidates(for plan: BouncePlan) -> [RestoreCandidate] {
            var result: [RestoreCandidate] = []
            var seenKeys = Set<String>()

            func appendMode(_ mode: CGDisplayMode, source: String) {
                let desc = DisplayModeDescriptor(cgMode: mode)
                let key = "\(desc.ioDisplayModeID)|\(desc.ioFlags)|\(desc.width)x\(desc.height)|\(desc.pixelWidth)x\(desc.pixelHeight)|\(Int((desc.refreshRate * 10).rounded()))"
                if seenKeys.insert(key).inserted {
                    result.append(RestoreCandidate(mode: mode, desc: desc, source: source))
                }
            }

            let plainModes = (CGDisplayCopyAllDisplayModes(plan.id, nil) as? [CGDisplayMode]) ?? []
            let plainDescs = plainModes.map { DisplayModeDescriptor(cgMode: $0) }
            for idx in findMatchingModeIndices(target: plan.originalDesc, in: plainDescs) {
                appendMode(plainModes[idx], source: "plain")
            }

            let dupModes = (CGDisplayCopyAllDisplayModes(plan.id, opts) as? [CGDisplayMode]) ?? []
            let dupDescs = dupModes.map { DisplayModeDescriptor(cgMode: $0) }
            for idx in findMatchingModeIndices(target: plan.originalDesc, in: dupDescs) {
                appendMode(dupModes[idx], source: "dup")
            }

            appendMode(plan.original, source: "cached-orig")

            if result.count <= 1 {
                for idx in findRelaxedMatchingModeIndices(target: plan.originalDesc, in: plainDescs) {
                    appendMode(plainModes[idx], source: "relaxed-plain")
                }
                for idx in findRelaxedMatchingModeIndices(target: plan.originalDesc, in: dupDescs) {
                    appendMode(dupModes[idx], source: "relaxed-dup")
                }
            }
            return result
        }

        func logRestoreDiagnostics(for plan: BouncePlan) {
            let curStr = CGDisplayCopyDisplayMode(plan.id).map { DisplayModeDescriptor(cgMode: $0).debugSummary } ?? "nil"
            let isOnline = CGDisplayIsOnline(plan.id) != 0
            let isActive = CGDisplayIsActive(plan.id) != 0
            let isAsleep = CGDisplayIsAsleep(plan.id) != 0
            let mirror = CGDisplayMirrorsDisplay(plan.id)
            var curCount: UInt32 = 0
            CGGetOnlineDisplayList(0, nil, &curCount)
            var curIDs = [CGDirectDisplayID](repeating: 0, count: Int(curCount))
            if curCount > 0 {
                CGGetOnlineDisplayList(curCount, &curIDs, &curCount)
            }
            let extNow = curIDs.filter { CGDisplayIsBuiltin($0) == 0 }
            log("ModeBounce: diag \(plan.label): orig=[\(plan.originalDesc.debugSummary)] cur=[\(curStr)] online=\(isOnline) active=\(isActive) asleep=\(isAsleep) mirror=\(mirror) extIDs=\(extNow)")

            let plainModes = (CGDisplayCopyAllDisplayModes(plan.id, nil) as? [CGDisplayMode]) ?? []
            let dupModes = (CGDisplayCopyAllDisplayModes(plan.id, opts) as? [CGDisplayMode]) ?? []
            let matchingSize = dupModes
                .map { DisplayModeDescriptor(cgMode: $0) }
                .filter { $0.width == plan.originalDesc.width && $0.height == plan.originalDesc.height }
            if !matchingSize.isEmpty {
                let summary = matchingSize.prefix(8).map { $0.debugSummary }.joined(separator: "; ")
                log("ModeBounce: diag \(plan.label): plain=\(plainModes.count) dup=\(dupModes.count) matching(\(plan.originalDesc.width)x\(plan.originalDesc.height))=[\(summary)]")
            } else {
                let largest = dupModes
                    .map { DisplayModeDescriptor(cgMode: $0) }
                    .filter { $0.isUsableForDesktopGUI }
                    .sorted { $0.pixelArea > $1.pixelArea }
                    .prefix(6)
                    .map { $0.debugSummary }
                    .joined(separator: "; ")
                log("ModeBounce: diag \(plan.label): plain=\(plainModes.count) dup=\(dupModes.count) matching(\(plan.originalDesc.width)x\(plan.originalDesc.height))=NONE; largest=[\(largest)]")
            }
        }

        func isAtOriginalMode(_ plan: BouncePlan) -> Bool {
            guard let current = CGDisplayCopyDisplayMode(plan.id) else { return false }
            return DisplayModeDescriptor(cgMode: current).matches(plan.originalDesc)
        }

        for p in plans {
            if p.strategy == .resolution {
                log("ModeBounce: \(p.label) \(p.originalDesc.formatted) (id=\(p.originalDesc.ioDisplayModeID) flags=\(String(format: "0x%x", p.originalDesc.ioFlags))) -> \(p.targetDesc.formatted) (id=\(p.targetDesc.ioDisplayModeID) flags=\(String(format: "0x%x", p.targetDesc.ioFlags))) [resolution] (hold \(holdSeconds)s)")
            } else {
                log("ModeBounce: \(p.label) \(p.originalDesc.formatted) -> \(p.targetDesc.formatted) [\(p.strategy.rawValue)] (hold \(holdSeconds)s)")
            }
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

        guard switchedDown else {
            return ModeBounceResult(bounced: false, usedResolutionFallback: false, allRestored: true)
        }
        let usedResFallback = appliedPlans.contains { $0.strategy == .resolution }
        Thread.sleep(forTimeInterval: holdSeconds)

        for p in appliedPlans {
            log("ModeBounce: restoring \(p.label) -> \(p.originalDesc.formatted)")
        }

        // Query fresh CGDisplayMode objects at restore time (plain list first, then duplicate list)
        var configuredInBatch = Set<CGDirectDisplayID>()
        let batchRestored = applyBatch({ cfg in
            for p in appliedPlans {
                let candidate = lookupRestoreCandidates(for: p).first
                let freshMode = candidate?.mode ?? p.original
                let err = CGConfigureDisplayWithDisplayMode(cfg, p.id, freshMode, nil)
                if err == .success {
                    configuredInBatch.insert(p.id)
                } else {
                    let src = candidate?.source ?? "cached-orig"
                    let mid = candidate?.desc.ioDisplayModeID ?? p.originalDesc.ioDisplayModeID
                    log("ModeBounce: restore mode on \(p.label) failed: \(err.rawValue) (src=\(src) id=\(mid))")
                }
            }
            return !configuredInBatch.isEmpty
        }, label: "restore")

        if batchRestored {
            Thread.sleep(forTimeInterval: 0.3)
        }

        // Verify EVERY bounced display actually returned to its original mode; retry any stragglers individually
        let pendingRestore = appliedPlans.filter { p in
            !batchRestored || !configuredInBatch.contains(p.id) || !isAtOriginalMode(p)
        }
        guard !pendingRestore.isEmpty else {
            return ModeBounceResult(bounced: true, usedResolutionFallback: usedResFallback, allRestored: true)
        }

        let retryDelays = [0.5, 1.2]
        var stillUnrestored: [BouncePlan] = []
        for p in pendingRestore {
            logRestoreDiagnostics(for: p)
            var restored = false

            for (roundIdx, delay) in retryDelays.enumerated() {
                Thread.sleep(forTimeInterval: delay)
                if isAtOriginalMode(p) {
                    log("ModeBounce: \(p.label) settled back to \(p.originalDesc.formatted)")
                    restored = true
                    break
                }
                let round = roundIdx + 1
                let candidates = lookupRestoreCandidates(for: p)
                for c in candidates {
                    // Method 1: Individual display configuration transaction
                    var txErr: CGError = .success
                    let txOK = applyBatch({ cfg in
                        txErr = CGConfigureDisplayWithDisplayMode(cfg, p.id, c.mode, nil)
                        return txErr == .success
                    }, label: "restore-\(p.id)-r\(round)-id\(c.desc.ioDisplayModeID)")
                    if txOK {
                        Thread.sleep(forTimeInterval: 0.3)
                        if isAtOriginalMode(p) {
                            log("ModeBounce: restored \(p.label) -> \(p.originalDesc.formatted) via tx (round \(round) src=\(c.source) id=\(c.desc.ioDisplayModeID))")
                            restored = true
                            break
                        }
                    } else if txErr != .success {
                        log("ModeBounce: retry \(round) tx on \(p.label) (src=\(c.source) id=\(c.desc.ioDisplayModeID)) failed: \(txErr.rawValue)")
                    }

                    // Method 2: Direct CGDisplaySetDisplayMode (bypasses transaction staging)
                    let directErr = CGDisplaySetDisplayMode(p.id, c.mode, nil)
                    if directErr == .success {
                        Thread.sleep(forTimeInterval: 0.3)
                        if isAtOriginalMode(p) {
                            log("ModeBounce: restored \(p.label) -> \(p.originalDesc.formatted) via CGDisplaySetDisplayMode (round \(round) src=\(c.source) id=\(c.desc.ioDisplayModeID))")
                            restored = true
                            break
                        }
                    } else {
                        log("ModeBounce: retry \(round) direct setMode on \(p.label) (src=\(c.source) id=\(c.desc.ioDisplayModeID)) failed: \(directErr.rawValue)")
                    }
                }
                if restored { break }
            }

            if !restored {
                stillUnrestored.append(p)
            }
        }

        // Method 3 (last resort): Revert our .forSession change back to the user's saved permanent config
        var allRestored = stillUnrestored.isEmpty
        if !stillUnrestored.isEmpty {
            let names = stillUnrestored.map(\.label).joined(separator: ", ")
            log("ModeBounce: direct restore failed for \(names); trying CGRestorePermanentDisplayConfiguration()")
            CGRestorePermanentDisplayConfiguration()
            Thread.sleep(forTimeInterval: 0.6)

            allRestored = true
            for p in stillUnrestored {
                if isAtOriginalMode(p) {
                    log("ModeBounce: restored \(p.label) -> \(p.originalDesc.formatted) via CGRestorePermanentDisplayConfiguration()")
                } else {
                    let curStr = CGDisplayCopyDisplayMode(p.id).map { DisplayModeDescriptor(cgMode: $0).debugSummary } ?? "nil"
                    log("ModeBounce: WARNING: \(p.label) still at [\(curStr)] after CGRestorePermanentDisplayConfiguration() (expected \(p.originalDesc.formatted))")
                    allRestored = false
                }
            }
        }
        return ModeBounceResult(bounced: true, usedResolutionFallback: usedResFallback, allRestored: allRestored)
    }

    /// Runs the escalating 2-step recovery sequence:
    /// - Step 1: Refresh-rate or resolution mode bounce (always runs for both auto and manual recovery).
    /// - Step 2: DisplayPort link sleep/wake via pmset + caffeinate (automatic wake recovery only;
    ///   never triggered on manual recovery so clicking "Recover Display Now" / ⌃⌥⌘R won't lock the screen).
    static func runRecovery(
        stormingPorts: [StormAnalysis],
        manual: Bool,
        onBeforeStep2: () -> Void,
        log: (String) -> Void
    ) -> RecoveryOutcome {
        // Step 1: Mode bounce (manual recovery always targets all external displays)
        let step1 = bounceExternalDisplayModes(
            stormingPorts: manual ? [] : stormingPorts,
            holdSeconds: 2.5,
            log: log
        )

        if step1.bounced {
            // Allow restored mode to settle (longer after resolution fallback so monitor resync IRQs complete),
            // snapshot EventTime baseline, then observe >5.01s for any continuing retry storm.
            let settleSeconds = step1.usedResolutionFallback ? 3.0 : 1.5
            Thread.sleep(forTimeInterval: settleSeconds)
            let baselines = Dictionary(
                uniqueKeysWithValues: StormDetector.scanAllPorts().map { ($0.portName, $0.lastEventTime) }
            )
            log("Step 1 settled (\(settleSeconds)s); observing 6.0s for new double-IRQ pairs...")
            Thread.sleep(forTimeInterval: 6.0)

            let postStep1 = StormDetector.scanAllPorts(sinceEventTimeByPort: baselines)
            if let stillStorming = postStep1.first(where: { $0.storm }) {
                if manual {
                    log("Step 1 post-check still saw IRQs on \(stillStorming.portName) (\(stillStorming.reason)); skipping display-sleep fallback on manual recovery")
                    return .failed(details: stillStorming.reason)
                }
                log("Step 1 did NOT clear storm on \(stillStorming.portName) (\(stillStorming.reason)) -> escalating to Step 2")
            } else {
                log(step1.allRestored
                    ? "Step 1 cleared storm (post-action quiet)"
                    : "Step 1 cleared storm (post-action quiet; restore warning logged)")
                return .recoveredStep1(details: "mode bounce cleared IRQ storm")
            }
        } else {
            log("Step 1 could not apply mode bounce")
            if manual {
                return .skipped(details: "mode bounce unavailable")
            }
        }

        // Step 2 fallback (auto-recovery only): Full DisplayPort link teardown & re-train
        onBeforeStep2()
        log("Step 2: pmset displaysleepnow -> 4.5s -> caffeinate -u -t 1")
        runShell("/usr/bin/pmset", ["displaysleepnow"], log: log)
        Thread.sleep(forTimeInterval: 4.5)
        runShell("/usr/bin/caffeinate", ["-u", "-t", "1"], log: log)

        // Wait for display wake to settle, then observe strictly NEW double-IRQ pairs (ignoring stale pre-Step-2 history)
        Thread.sleep(forTimeInterval: 3.5)
        let step2Baselines = Dictionary(
            uniqueKeysWithValues: StormDetector.scanAllPorts().map { ($0.portName, $0.lastEventTime) }
        )
        Thread.sleep(forTimeInterval: 6.5)
        let postStep2 = StormDetector.scanAllPorts(sinceEventTimeByPort: step2Baselines)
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
