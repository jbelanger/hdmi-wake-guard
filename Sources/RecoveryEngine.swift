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
    /// Storming ports whose display(s) were all skipped for running at or below the HDMI 2.0
    /// scrambling threshold (auto-recovery only).
    var gatedPortKeys: Set<String> = []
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

    /// HDMI 2.0 turns on SCDC scrambling and the 1:40 TMDS clock ratio above this pixel clock.
    /// The stuck wake this app fixes happens when that handshake fails, so modes at or below it
    /// cannot hit HDMI 2.0 scrambling stalls.
    static let hdmiScramblingThresholdMHz = 340.0

    /// Upper-end blanking overhead used to estimate the wire pixel clock from the active area.
    /// CTA-861 timings add ~19% (4K60 = 594 MHz), CVT reduced blanking ~9–12%, so this errs high:
    /// a display near the threshold is treated as needing scrambling rather than skipped.
    static let blankingOverhead = 1.2

    /// Estimates the pixel clock (MHz) a mode puts on the wire, or nil when the refresh rate is unknown.
    /// HiDPI modes render a larger backing store scaled to the panel, so the wire carries the native
    /// timing — provided `nativePixelWidth x nativePixelHeight` is larger than the logical desktop size
    /// (guarding against broken EDIDs that mis-flag 1080p as native on a 4K display). Non-HiDPI modes
    /// never estimate below the panel's native size.
    static func estimatedPixelClockMHz(
        mode: DisplayModeDescriptor,
        nativePixelWidth: Int? = nil,
        nativePixelHeight: Int? = nil
    ) -> Double? {
        guard mode.refreshRate > 0, mode.pixelArea > 0 else { return nil }
        var wireArea = Double(mode.pixelArea)
        if let nw = nativePixelWidth, let nh = nativePixelHeight, nw > 0, nh > 0 {
            let nativeArea = Double(nw * nh)
            if mode.isHiDPI {
                let logicalArea = Double(mode.width * mode.height)
                if nativeArea > logicalArea {
                    wireArea = nativeArea
                }
            } else {
                wireArea = max(wireArea, nativeArea)
            }
        }
        return wireArea * mode.refreshRate * blankingOverhead / 1_000_000.0
    }

    /// True when the mode is (or might be) above the HDMI 2.0 scrambling threshold.
    /// An unknown pixel clock counts as above, so it never blocks recovery.
    static func needsScrambling(_ clockMHz: Double?) -> Bool {
        (clockMHz ?? .infinity) > hdmiScramblingThresholdMHz
    }

    static func formatClock(_ clockMHz: Double?) -> String {
        clockMHz.map { String(format: "≈%.0f MHz", $0) } ?? "pixel clock unknown"
    }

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
        for port in stormingPorts {
            for id in matchDisplays(for: port, in: displays) where seen.insert(id).inserted {
                matchedIDs.append(id)
            }
        }
        return matchedIDs.isEmpty ? displays.map(\.id) : matchedIDs
    }

    /// Displays that belong to one port: by monitor name first, then by native/current dimensions.
    static func matchDisplays(
        for port: StormAnalysis,
        in displays: [OnlineDisplayInfo]
    ) -> [CGDirectDisplayID] {
        if let productName = port.productName, !productName.isEmpty {
            let byName = displays
                .filter { d in
                    guard let name = d.name else { return false }
                    return displayNameMatches(screenName: name, productName: productName)
                }
                .map(\.id)
            if !byName.isEmpty { return byName }
        }

        guard let pw = port.maxWidth, let ph = port.maxHeight else { return [] }
        return displays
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

    /// Storming ports whose displays were all skipped (`gatedIDs`).
    /// A port with a known name or dimensions that matched no online display is NOT treated as gated
    /// (it may simply not be online in CoreGraphics yet, so Step 2 must not be blocked).
    /// Only an unidentified port falls back to checking whether every target display was gated.
    static func gatedPortKeys(
        stormingPorts: [StormAnalysis],
        displays: [OnlineDisplayInfo],
        targets: [CGDirectDisplayID],
        gatedIDs: Set<CGDirectDisplayID>
    ) -> Set<String> {
        guard !gatedIDs.isEmpty else { return [] }
        var result = Set<String>()
        for port in stormingPorts {
            let matched = matchDisplays(for: port, in: displays)
            let hasIdentity = !(port.productName ?? "").isEmpty || (port.maxWidth != nil && port.maxHeight != nil)
            let ids: [CGDirectDisplayID]
            if !matched.isEmpty {
                ids = matched
            } else if !hasIdentity {
                ids = targets
            } else {
                continue
            }
            if !ids.isEmpty && ids.allSatisfy({ gatedIDs.contains($0) }) {
                result.insert(port.portKey)
            }
        }
        return result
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
    /// 1. Refresh-rate bounce at identical logical + pixel resolution (zero window rearrangement).
    ///    Prefers a lower rate whose estimated pixel clock drops at or below 340 MHz (so HDMI 2.0
    ///    scrambling turns off and back on): standard ~60Hz first, then the highest PC rate (>=29Hz,
    ///    e.g. 30Hz on 4K60 or 3840x1600@85Hz), avoiding 24Hz cinema timings.
    ///    With no lower rate, a step up is used only when `allowUpwardRefresh` is true; going up
    ///    keeps scrambling on, so it is only used on displays that never scramble.
    /// 2. Resolution bounce fallback when no usable alternate refresh rate exists, preferring standard
    ///    non-HiDPI CEA/VESA lower hardware timings (e.g., 1920x1080 or 1280x720) at standard ~60Hz
    ///    (avoiding interlaced/TV/stretched/unsafe modes and PAL 50Hz / cinema 24Hz timings).
    static func chooseBounceMode(
        original: DisplayModeDescriptor,
        candidates: [DisplayModeDescriptor],
        nativePixelWidth: Int? = nil,
        nativePixelHeight: Int? = nil,
        allowUpwardRefresh: Bool = true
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

        func preferSafeProgressive(
            _ list: [(offset: Int, element: DisplayModeDescriptor)]
        ) -> [(offset: Int, element: DisplayModeDescriptor)] {
            let safeProg = list.filter { $0.element.isValid && $0.element.isSafe && !$0.element.isInterlaced }
            if !safeProg.isEmpty { return safeProg }
            let prog = list.filter { !$0.element.isInterlaced }
            if !prog.isEmpty { return prog }
            return list
        }

        func pickTier1Rate(
            from rawList: [(offset: Int, element: DisplayModeDescriptor)]
        ) -> (offset: Int, element: DisplayModeDescriptor)? {
            let list = preferSafeProgressive(rawList)
            let positive = list.filter { $0.element.refreshRate > 0 }
            guard !positive.isEmpty else { return nil }

            let lower = positive.filter { $0.element.refreshRate < original.refreshRate }
            guard !lower.isEmpty else {
                guard allowUpwardRefresh else { return nil }
                return preferCleanModes(positive).min(by: { $0.element.refreshRate < $1.element.refreshRate })
            }

            func near60(_ pool: [(offset: Int, element: DisplayModeDescriptor)]) -> (offset: Int, element: DisplayModeDescriptor)? {
                let matches = pool.filter { $0.element.refreshRate >= 58.5 && $0.element.refreshRate <= 61.5 }
                guard !matches.isEmpty else { return nil }
                return preferCleanModes(matches)
                    .min(by: { abs($0.element.refreshRate - 60.0) < abs($1.element.refreshRate - 60.0) })
            }

            // Prefer rates that cross at or below the scrambling threshold; among them ~60Hz, then
            // the highest PC rate (smallest drop that still crosses), then the highest of the rest.
            // Prefer clean PC timing within the chosen rate bucket so CEA-861 4K30 (TV flag) isn't
            // discarded when only higher or non-crossing clean PC rates exist.
            let crossing = lower.filter {
                !needsScrambling(estimatedPixelClockMHz(
                    mode: $0.element, nativePixelWidth: nativePixelWidth, nativePixelHeight: nativePixelHeight
                ))
            }
            if !crossing.isEmpty {
                if let best = near60(crossing) { return best }
                let pc = crossing.filter { $0.element.refreshRate >= 29.0 }
                let bucket = pc.isEmpty ? crossing : pc
                guard let maxHz = bucket.map({ $0.element.refreshRate }).max() else { return nil }
                let atMaxHz = bucket.filter { abs($0.element.refreshRate - maxHz) < 0.5 }
                return preferCleanModes(atMaxHz).max(by: { $0.element.refreshRate < $1.element.refreshRate })
            }

            // Nothing crosses: ~60Hz, then the lowest PC rate (closest to the threshold), then the lowest.
            if let best = near60(lower) { return best }
            let pc = lower.filter { $0.element.refreshRate >= 29.0 }
            let bucket = pc.isEmpty ? lower : pc
            guard let minHz = bucket.map({ $0.element.refreshRate }).min() else { return nil }
            let atMinHz = bucket.filter { abs($0.element.refreshRate - minHz) < 0.5 }
            return preferCleanModes(atMinHz).min(by: { $0.element.refreshRate < $1.element.refreshRate })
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

        // Tier 2: Resolution fallback when no usable alternate refresh rate exists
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
        let natives = modes.filter { ($0.ioFlags & nativeBit) != 0 }
        if let largestNative = natives.max(by: { ($0.pixelWidth * $0.pixelHeight) < ($1.pixelWidth * $1.pixelHeight) }) {
            return (largestNative.pixelWidth, largestNative.pixelHeight)
        }
        let nonHiDPI = modes.filter { $0.isUsableForDesktopGUI() && $0.pixelWidth == $0.width && $0.pixelHeight == $0.height }
        if let largest = nonHiDPI.max(by: { ($0.pixelWidth * $0.pixelHeight) < ($1.pixelWidth * $1.pixelHeight) }) {
            return (largest.pixelWidth, largest.pixelHeight)
        }
        return nil
    }

    private struct ExternalDisplay {
        let info: OnlineDisplayInfo
        let original: CGDisplayMode
        let all: [CGDisplayMode]

        var label: String {
            "display \(info.id)\(info.name.map { " (\($0))" } ?? "")"
        }

        var originalClockMHz: Double? {
            estimatedPixelClockMHz(
                mode: DisplayModeDescriptor(cgMode: original),
                nativePixelWidth: info.nativePixelWidth,
                nativePixelHeight: info.nativePixelHeight
            )
        }
    }

    private static let duplicateModesOption =
        [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary

    private static func onlineExternalDisplays() -> [ExternalDisplay] {
        var displayCount: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &displayCount)
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        if displayCount > 0 {
            CGGetOnlineDisplayList(displayCount, &displays, &displayCount)
        }
        let externalIDs = displays.prefix(Int(displayCount)).filter { $0 != 0 && CGDisplayIsBuiltin($0) == 0 }
        guard !externalIDs.isEmpty else { return [] }

        let namesByID = screenNamesByDisplayID()
        var result: [ExternalDisplay] = []
        for extID in externalIDs {
            guard let original = CGDisplayCopyDisplayMode(extID),
                  let allModes = CGDisplayCopyAllDisplayModes(extID, duplicateModesOption) as? [CGDisplayMode] else {
                continue
            }
            let native = nativePixelSize(from: allModes)
            result.append(ExternalDisplay(
                info: OnlineDisplayInfo(
                    id: extID,
                    name: namesByID[extID],
                    width: original.width,
                    height: original.height,
                    pixelWidth: original.pixelWidth,
                    pixelHeight: original.pixelHeight,
                    nativePixelWidth: native?.0,
                    nativePixelHeight: native?.1
                ),
                original: original,
                all: allModes
            ))
        }
        return result
    }

    /// Splits wake candidates into ports eligible for automatic recovery (> 340 MHz or unmatched)
    /// and ports whose matched display(s) are all at or below the 340 MHz HDMI 2.0 scrambling threshold.
    static func filterAutoRecoveryCandidates(
        _ candidates: [StormAnalysis]
    ) -> (eligible: [StormAnalysis], skippedLowBandwidth: [StormAnalysis]) {
        guard !candidates.isEmpty else { return ([], []) }
        let externals = onlineExternalDisplays()
        guard !externals.isEmpty else { return (candidates, []) }

        let onlineInfos = externals.map(\.info)
        let targets = selectTargetDisplays(displays: onlineInfos, stormingPorts: candidates)
        let gatedIDs = Set(externals.filter { !needsScrambling($0.originalClockMHz) }.map(\.info.id))
        let gatedKeys = gatedPortKeys(
            stormingPorts: candidates,
            displays: onlineInfos,
            targets: targets,
            gatedIDs: gatedIDs
        )
        let eligible = candidates.filter { !gatedKeys.contains($0.portKey) }
        let skipped = candidates.filter { gatedKeys.contains($0.portKey) }
        return (eligible, skipped)
    }

    /// One line per external display with its current mode and estimated pixel clock (for `--check`).
    static func describeExternalDisplays() -> [String] {
        onlineExternalDisplays().map { d in
            let clock = d.originalClockMHz
            let verdict = needsScrambling(clock)
                ? "above 340 MHz: auto-recovery eligible"
                : "at or below 340 MHz: auto-recovery skips; manual ⌃⌥⌘R still bounces"
            return "\(d.label): \(DisplayModeDescriptor(cgMode: d.original).formatted) \(formatClock(clock)) (\(verdict))"
        }
    }

    /// Bounces refresh rate (or resolution as fallback when no alternate refresh rate exists)
    /// on matching external display(s), forcing a clean SCDC/TMDS or DisplayPort timing reconfigure.
    /// - `stormingPorts` empty (manual recovery / `--bounce`) targets every external display,
    ///   including resolution fallback on single-refresh-rate displays regardless of pixel clock.
    /// - `requireHighBandwidth` (auto-recovery) skips displays at or below the 340 MHz HDMI 2.0
    ///   scrambling threshold so noisy low-bandwidth ports don't false-trigger automatic recovery.
    static func bounceExternalDisplayModes(
        stormingPorts: [StormAnalysis] = [],
        requireHighBandwidth: Bool = false,
        holdSeconds: Double = 2.5,
        log: (String) -> Void
    ) -> ModeBounceResult {
        let externals = onlineExternalDisplays()
        guard !externals.isEmpty else {
            log("ModeBounce: no online external displays found")
            return ModeBounceResult(bounced: false, usedResolutionFallback: false, allRestored: true)
        }

        let opts = duplicateModesOption
        let onlineInfos = externals.map(\.info)
        let targets = selectTargetDisplays(displays: onlineInfos, stormingPorts: stormingPorts)

        struct BouncePlan {
            let id: CGDirectDisplayID
            let label: String
            let original: CGDisplayMode
            let originalDesc: DisplayModeDescriptor
            let originalClock: Double?
            let target: CGDisplayMode
            let targetDesc: DisplayModeDescriptor
            let targetClock: Double?
            let strategy: BounceStrategy
        }

        var plans: [BouncePlan] = []
        var gatedIDs = Set<CGDirectDisplayID>()
        for extID in targets {
            guard let display = externals.first(where: { $0.info.id == extID }) else { continue }
            let origDesc = DisplayModeDescriptor(cgMode: display.original)
            let candidateDescs = display.all.map { DisplayModeDescriptor(cgMode: $0) }
            let label = display.label
            let origClock = display.originalClockMHz
            let highBandwidth = needsScrambling(origClock)

            if requireHighBandwidth && !highBandwidth {
                log("ModeBounce: skipping \(label): \(origDesc.formatted) \(formatClock(origClock)) is at or below the 340 MHz HDMI 2.0 scrambling threshold (use ⌃⌥⌘R to bounce manually)")
                gatedIDs.insert(extID)
                continue
            }

            // Going up keeps scrambling on, so only step up on displays below the scrambling threshold.
            guard let choice = chooseBounceMode(
                original: origDesc,
                candidates: candidateDescs,
                nativePixelWidth: display.info.nativePixelWidth,
                nativePixelHeight: display.info.nativePixelHeight,
                allowUpwardRefresh: !highBandwidth
            ) else {
                log("ModeBounce: \(label) has no usable alternate refresh rate or resolution from \(origDesc.formatted)")
                continue
            }
            let targetDesc = candidateDescs[choice.index]
            if choice.strategy == .resolution {
                let reason = highBandwidth ? "no usable lower refresh rate" : "no alternate refresh rate"
                log("ModeBounce: \(label) has \(reason) at \(origDesc.formatted); using resolution fallback")
            }
            plans.append(BouncePlan(
                id: extID,
                label: label,
                original: display.original,
                originalDesc: origDesc,
                originalClock: origClock,
                target: display.all[choice.index],
                targetDesc: targetDesc,
                targetClock: estimatedPixelClockMHz(
                    mode: targetDesc,
                    nativePixelWidth: choice.strategy == .refreshRate ? display.info.nativePixelWidth : nil,
                    nativePixelHeight: choice.strategy == .refreshRate ? display.info.nativePixelHeight : nil
                ),
                strategy: choice.strategy
            ))
        }

        let gatedPorts = gatedPortKeys(
            stormingPorts: stormingPorts, displays: onlineInfos, targets: targets, gatedIDs: gatedIDs
        )
        guard !plans.isEmpty else {
            return ModeBounceResult(
                bounced: false, usedResolutionFallback: false, allRestored: true, gatedPortKeys: gatedPorts
            )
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
            let extNow = curIDs.prefix(Int(curCount)).filter { $0 != 0 && CGDisplayIsBuiltin($0) == 0 }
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
            let clocks = "\(formatClock(p.originalClock)) -> \(formatClock(p.targetClock))"
            if p.strategy == .resolution {
                log("ModeBounce: \(p.label) \(p.originalDesc.formatted) (id=\(p.originalDesc.ioDisplayModeID) flags=\(String(format: "0x%x", p.originalDesc.ioFlags))) -> \(p.targetDesc.formatted) (id=\(p.targetDesc.ioDisplayModeID) flags=\(String(format: "0x%x", p.targetDesc.ioFlags))) [resolution, \(clocks)] (hold \(holdSeconds)s)")
            } else {
                var note = ""
                if p.targetDesc.refreshRate > p.originalDesc.refreshRate {
                    note = ", upward: no lower rate available"
                } else if needsScrambling(p.originalClock) && needsScrambling(p.targetClock) {
                    note = ", stays above 340 MHz: no lower rate crosses it"
                }
                log("ModeBounce: \(p.label) \(p.originalDesc.formatted) -> \(p.targetDesc.formatted) [\(p.strategy.rawValue), \(clocks)\(note)] (hold \(holdSeconds)s)")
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
            return ModeBounceResult(
                bounced: false, usedResolutionFallback: false, allRestored: true, gatedPortKeys: gatedPorts
            )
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
            return ModeBounceResult(
                bounced: true, usedResolutionFallback: usedResFallback, allRestored: true, gatedPortKeys: gatedPorts
            )
        }

        // The last, longer round gives a monitor that dropped its mode list after the switch time
        // to re-advertise the original mode.
        let retryDelays = [0.5, 1.2, 2.5]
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

                    // Method 2: Direct CGDisplaySetDisplayMode (bypasses transaction staging).
                    // macOS ties this change to our process and puts the display back to its saved
                    // setting when we exit, so commit the restored mode for the session afterwards.
                    let directErr = CGDisplaySetDisplayMode(p.id, c.mode, nil)
                    if directErr == .success {
                        Thread.sleep(forTimeInterval: 0.3)
                        if isAtOriginalMode(p) {
                            let commitMode = CGDisplayCopyDisplayMode(p.id) ?? c.mode
                            let committed = applyBatch({ cfg in
                                CGConfigureDisplayWithDisplayMode(cfg, p.id, commitMode, nil) == .success
                            }, label: "commit-\(p.id)")
                            if committed {
                                log("ModeBounce: restored \(p.label) -> \(p.originalDesc.formatted) via CGDisplaySetDisplayMode, committed for the session (round \(round) src=\(c.source) id=\(c.desc.ioDisplayModeID))")
                            } else {
                                log("ModeBounce: WARNING: restored \(p.label) -> \(p.originalDesc.formatted) via CGDisplaySetDisplayMode only (round \(round) src=\(c.source) id=\(c.desc.ioDisplayModeID)); macOS will put it back to its saved display setting when HDMI Wake Guard quits")
                            }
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

        // No CGRestorePermanentDisplayConfiguration() here: it resets every display's session
        // settings (built-in display, other monitors, tools like BetterDisplay), not just this one.
        for p in stillUnrestored {
            let curStr = CGDisplayCopyDisplayMode(p.id).map { DisplayModeDescriptor(cgMode: $0).debugSummary } ?? "nil"
            log("ModeBounce: WARNING: could not restore \(p.label): still at [\(curStr)], expected \(p.originalDesc.formatted). Choose the resolution in System Settings > Displays.")
        }
        return ModeBounceResult(
            bounced: true,
            usedResolutionFallback: usedResFallback,
            allRestored: stillUnrestored.isEmpty,
            gatedPortKeys: gatedPorts
        )
    }

    /// Runs the escalating 2-step recovery sequence:
    /// - Step 1: Refresh-rate or resolution mode bounce (auto and manual recovery).
    /// - Step 2: DisplayPort link sleep/wake via pmset + caffeinate (automatic wake recovery only;
    ///   never triggered on manual recovery so clicking "Recover Display Now" / ⌃⌥⌘R won't lock the screen).
    ///
    /// Manual recovery always targets all external displays (including single-Hz displays below
    /// 340 MHz) so noisy/missing IOKit signals can never block the user's manual escape hatch.
    /// After each step only the ports being recovered are checked, and a step only counts as failed
    /// when the storm keeps repeating (see `observeForStorm`), not on a single burst of resync IRQs.
    static func runRecovery(
        stormingPorts: [StormAnalysis],
        manual: Bool,
        shouldContinueToStep2: () -> Bool,
        log: (String) -> Void
    ) -> RecoveryOutcome {
        let targetPorts = manual ? [] : stormingPorts

        // Step 1: Mode bounce. Auto-recovery leaves displays at or below the scrambling threshold alone.
        let step1 = bounceExternalDisplayModes(
            stormingPorts: targetPorts,
            requireHighBandwidth: !manual,
            holdSeconds: 2.5,
            log: log
        )

        let watchPorts = targetPorts.filter { !step1.gatedPortKeys.contains($0.portKey) }
        if !targetPorts.isEmpty && watchPorts.isEmpty {
            log("No recovery needed: every storming display runs at or below the 340 MHz HDMI 2.0 scrambling threshold")
            return .skipped(details: "storming display(s) at or below the HDMI 2.0 scrambling threshold")
        }

        if step1.bounced {
            // Allow restored mode to settle (longer after resolution fallback so monitor resync IRQs complete)
            let settleSeconds = step1.usedResolutionFallback ? 3.0 : 1.5
            Thread.sleep(forTimeInterval: settleSeconds)
            log("Step 1 settled (\(settleSeconds)s)")

            if let stillStorming = observeForStorm(watch: watchPorts, seconds: 6.0, phase: "Step 1", log: log) {
                if manual {
                    log("Step 1 post-check: IRQ bursts still repeating on \(stillStorming.label) (\(stillStorming.reason)); manual recovery does not use the display-sleep fallback")
                    return .failed(details: "\(stillStorming.label): \(stillStorming.reason)")
                }
                log("Step 1 did NOT clear storm on \(stillStorming.label) (\(stillStorming.reason)) -> escalating to Step 2")
            } else {
                log(step1.allRestored
                    ? "Step 1 cleared storm (no repeating IRQ bursts)"
                    : "Step 1 cleared storm (no repeating IRQ bursts; restore warning logged)")
                return .recoveredStep1(details: "mode bounce cleared IRQ storm")
            }
        } else {
            log("Step 1 could not apply mode bounce")
            if manual {
                return .skipped(details: "mode bounce unavailable")
            }
        }

        // Step 2 fallback (auto-recovery only): Full DisplayPort link teardown & re-train
        guard shouldContinueToStep2() else {
            log("Auto-Recover was turned off during recovery; skipping Step 2")
            return .skipped(details: "Auto-Recover turned off before Step 2")
        }
        log("Step 2: pmset displaysleepnow -> 4.5s -> caffeinate -u -t 1")
        runShell("/usr/bin/pmset", ["displaysleepnow"], log: log)
        Thread.sleep(forTimeInterval: 4.5)
        runShell("/usr/bin/caffeinate", ["-u", "-t", "1"], log: log)

        // Wait for display wake to settle, then look only at IRQs after that (ignoring pre-Step-2 history)
        Thread.sleep(forTimeInterval: 3.5)
        if let stillStorming = observeForStorm(watch: watchPorts, seconds: 6.5, phase: "Step 2", log: log) {
            log("Step 2 did NOT clear storm on \(stillStorming.label) (\(stillStorming.reason))")
            return .failed(details: "\(stillStorming.label): \(stillStorming.reason)")
        }
        log("Step 2 cleared storm")
        return .recoveredStep2(details: "DP sleep/wake cycle cleared IRQ storm")
    }

    /// Watches the given ports (all ports when `watch` is empty) for `seconds` and returns the first one
    /// whose storm is still repeating, or nil.
    ///
    /// A mode change makes many monitors resync, which can emit one burst of double IRQs. So two or
    /// more bursts in the window count as still storming; a single burst gets another
    /// `StormDetector.repeatWindowSeconds` to repeat (a live storm repeats within 5.01 s) before
    /// the step counts as failed.
    private static func observeForStorm(
        watch: [StormAnalysis],
        seconds: Double,
        phase: String,
        log: (String) -> Void
    ) -> StormAnalysis? {
        let baselines = StormDetector.baselines(StormDetector.readExternalPorts())
        let scope = watch.isEmpty ? "all external ports" : watch.map(\.label).joined(separator: ", ")
        log("\(phase): watching \(scope) for \(seconds)s for repeating double-IRQ bursts...")
        Thread.sleep(forTimeInterval: seconds)

        var results = StormDetector.analyzeSince(
            ports: StormDetector.readExternalPorts(), baselines: baselines, watch: watch
        )
        if let stillStorming = results.first(where: { $0.storm }) {
            return stillStorming
        }
        let singleBurst = results.filter { $0.burstCount == 1 }
        guard !singleBurst.isEmpty else { return nil }

        let names = singleBurst.map(\.label).joined(separator: ", ")
        log("\(phase): one IRQ burst on \(names) (often the monitor resyncing); watching \(StormDetector.repeatWindowSeconds)s more to see if it repeats")
        Thread.sleep(forTimeInterval: StormDetector.repeatWindowSeconds)
        results = StormDetector.analyzeSince(
            ports: StormDetector.readExternalPorts(), baselines: baselines, watch: watch
        )
        return results.first(where: { $0.storm })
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
