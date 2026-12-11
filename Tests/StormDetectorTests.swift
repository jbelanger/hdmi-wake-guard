import Foundation

@main
enum StormDetectorTests {
    static let tb24MHz = mach_timebase_info_data_t(numer: 125, denom: 3)
    static let sec: UInt64 = 24_000_000

    static func makeState(_ tSec: Double, _ state: String, _ val: Int) -> DPPortEvent {
        DPPortEvent(
            timeTicks: UInt64(tSec * Double(sec)),
            eventClass: "SetState",
            state: state,
            stateValue: val,
            action: nil,
            queueOp: nil
        )
    }

    static func makeIRQ(_ tSec: Double) -> DPPortEvent {
        DPPortEvent(
            timeTicks: UInt64(tSec * Double(sec)),
            eventClass: "SetAction",
            state: nil,
            stateValue: nil,
            action: "IRQ",
            queueOp: "Enqueue"
        )
    }

    static func assertEq<T: Equatable>(_ a: T, _ b: T, _ msg: String) {
        if a != b {
            fputs("FAIL: \(msg) (got \(a), expected \(b))\n", stderr)
            exit(1)
        }
    }

    static func main() {
        // 1. Healthy wake: link-up at 10.0s, single IRQ at +1.28s and +3.25s
        let healthy = DPPortSnapshot(
            portName: "test_healthy", productName: "Test Monitor", maxWidth: 3840, maxHeight: 1600,
            events: [
                makeState(0.0, "LaneCount", 0),
                makeState(0.01, "LinkRate", 0),
                makeState(10.0, "LinkRate", 30),
                makeState(10.01, "LaneCount", 4),
                makeIRQ(11.29),
                makeIRQ(13.26),
            ]
        )
        assertEq(StormDetector.analyze(port: healthy, timebase: tb24MHz).storm, false, "healthy wake must not trigger storm")

        // 2. Fresh cable hotplug: 1 early double pair at +2.27s followed by clean completion at +4.92s
        let hotplug = DPPortSnapshot(
            portName: "test_hotplug", productName: "Test Monitor", maxWidth: 3840, maxHeight: 1600,
            events: [
                makeState(10.0, "LaneCount", 4),
                makeIRQ(12.27),
                makeIRQ(12.281),
                makeIRQ(14.92),
            ]
        )
        assertEq(StormDetector.analyze(port: hotplug, timebase: tb24MHz).storm, false, "fresh hotplug with single early pair must not trigger storm")

        // 3. Stuck wake (1st late pair at +4.73s)
        let stuckEarly = DPPortSnapshot(
            portName: "test_stuck_early", productName: "Test Monitor", maxWidth: 3840, maxHeight: 1600,
            events: [
                makeState(10.0, "LaneCount", 4),
                makeIRQ(11.28),
                makeIRQ(14.73),
                makeIRQ(14.741),
            ]
        )
        assertEq(StormDetector.analyze(port: stuckEarly, timebase: tb24MHz).storm, true, "late double-IRQ pair at +4.73s must trigger storm")

        // 4. Stuck wake (multi-pair 5.01s backoff storm)
        let stuckMulti = DPPortSnapshot(
            portName: "test_stuck_multi", productName: "Test Monitor", maxWidth: 3840, maxHeight: 1600,
            events: [
                makeState(10.0, "LaneCount", 4),
                makeIRQ(12.09),
                makeIRQ(15.53),
                makeIRQ(15.541),
                makeIRQ(19.04),
                makeIRQ(19.051),
            ]
        )
        assertEq(StormDetector.analyze(port: stuckMulti, timebase: tb24MHz).storm, true, "multi-pair storm must trigger")

        // 5. Link currently down (display asleep)
        let asleep = DPPortSnapshot(
            portName: "test_asleep", productName: "Test Monitor", maxWidth: 3840, maxHeight: 1600,
            events: [
                makeState(10.0, "LaneCount", 4),
                makeIRQ(14.73),
                makeIRQ(14.741),
                makeState(20.0, "LaneCount", 0),
                makeState(20.01, "LinkRate", 0),
            ]
        )
        assertEq(StormDetector.analyze(port: asleep, timebase: tb24MHz).storm, false, "sleeping link must not trigger")

        // 6. Post-step verification: single IRQs after baseline -> quiet
        let postQuiet = DPPortSnapshot(
            portName: "test_post_quiet", productName: "Test Monitor", maxWidth: 3840, maxHeight: 1600,
            events: [
                makeState(10.0, "LaneCount", 4),
                makeIRQ(14.73),
                makeIRQ(14.741),
                makeIRQ(20.65),
                makeIRQ(23.39),
            ]
        )
        let baselineTicks = UInt64(19.0 * Double(sec))
        assertEq(StormDetector.analyze(port: postQuiet, sinceEventTime: baselineTicks, timebase: tb24MHz).storm, false, "post-action single IRQs must register as recovered")

        // 7. Post-step verification: new double pair after baseline -> still storming
        let postStillStorming = DPPortSnapshot(
            portName: "test_post_storm", productName: "Test Monitor", maxWidth: 3840, maxHeight: 1600,
            events: [
                makeState(10.0, "LaneCount", 4),
                makeIRQ(14.73),
                makeIRQ(14.741),
                makeIRQ(24.00),
                makeIRQ(24.012),
            ]
        )
        assertEq(StormDetector.analyze(port: postStillStorming, sinceEventTime: baselineTicks, timebase: tb24MHz).storm, true, "new double-IRQ pair after baseline must register as still storming")

        // 8. ModeBounce Tier 1: refresh-rate bounce wins when an alternate rate exists (picks lowest Hz)
        let orig120 = DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 120.0)
        let modesMultiHz = [
            DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60.0),
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 120.0),
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 75.0),
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60.0),
        ]
        assertEq(
            RecoveryEngine.chooseBounceMode(original: orig120, candidates: modesMultiHz),
            ModeBounceChoice(index: 3, strategy: .refreshRate),
            "must prefer lowest refresh rate at identical resolution"
        )

        // 9. ModeBounce Tier 2a (27GL850 case): single-Hz 1440p skips GPU-scaled 2048x1152 AND PAL 50Hz, picking 1920x1080 1x @ 60Hz
        let origSingleHz1440 = DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60.0)
        let modesSingleHz1440 = [
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60.0),
            DisplayModeDescriptor(width: 2048, height: 1152, pixelWidth: 2048, pixelHeight: 1152, refreshRate: 60.0),
            DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60.0), // HiDPI
            DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 50.0), // PAL 50Hz
            DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 120.0),
            DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60.0),
            DisplayModeDescriptor(width: 1280, height: 720, pixelWidth: 1280, pixelHeight: 720, refreshRate: 60.0),
        ]
        assertEq(
            RecoveryEngine.chooseBounceMode(original: origSingleHz1440, candidates: modesSingleHz1440),
            ModeBounceChoice(index: 5, strategy: .resolution),
            "single-Hz 1440p must fall back to non-HiDPI 1920x1080 @ 60Hz (avoiding PAL 50Hz)"
        )

        // 10. ModeBounce Tier 2a: 4K HiDPI scaled to "Looks like 2560x1440" (px 5120x2880) drops to 1920x1080 1x
        let orig4KScaled = DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, refreshRate: 60.0)
        let modes4K = [
            orig4KScaled,
            DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60.0),
            DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60.0),
        ]
        assertEq(
            RecoveryEngine.chooseBounceMode(original: orig4KScaled, candidates: modes4K),
            ModeBounceChoice(index: 2, strategy: .resolution),
            "HiDPI 4K single-Hz must pick non-HiDPI 1920x1080 to drop wire clock"
        )

        // 11. ModeBounce Tier 2a: single-Hz 1080p falls back to 1280x720
        let orig1080 = DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60.0)
        let modes1080 = [
            orig1080,
            DisplayModeDescriptor(width: 1600, height: 900, pixelWidth: 1600, pixelHeight: 900, refreshRate: 60.0),
            DisplayModeDescriptor(width: 1280, height: 720, pixelWidth: 1280, pixelHeight: 720, refreshRate: 60.0),
        ]
        assertEq(
            RecoveryEngine.chooseBounceMode(original: orig1080, candidates: modes1080),
            ModeBounceChoice(index: 2, strategy: .resolution),
            "single-Hz 1080p must prefer CEA-861 1280x720"
        )

        // 12. ModeBounce Tier 2a: portrait single-Hz 1440x2560 picks portrait 1080x1920
        let origPortrait = DisplayModeDescriptor(width: 1440, height: 2560, pixelWidth: 1440, pixelHeight: 2560, refreshRate: 60.0)
        let modesPortrait = [
            origPortrait,
            DisplayModeDescriptor(width: 1080, height: 1920, pixelWidth: 1080, pixelHeight: 1920, refreshRate: 60.0),
            DisplayModeDescriptor(width: 720, height: 1280, pixelWidth: 720, pixelHeight: 1280, refreshRate: 60.0),
        ]
        assertEq(
            RecoveryEngine.chooseBounceMode(original: origPortrait, candidates: modesPortrait),
            ModeBounceChoice(index: 1, strategy: .resolution),
            "portrait single-Hz 1440p must pick portrait 1080x1920"
        )

        // 13. ModeBounce: returns nil only when no alternate refresh rate OR usable resolution exists
        let modesOnlyOne = [orig1080]
        assertEq(
            RecoveryEngine.chooseBounceMode(original: orig1080, candidates: modesOnlyOne),
            nil,
            "single mode with no alternatives must return nil"
        )

        // 14. Multi-monitor targeting: display name matching handles identical twin suffixes
        assertEq(RecoveryEngine.displayNameMatches(screenName: "LG ULTRAGEAR", productName: "LG ULTRAGEAR"), true, "exact name match")
        assertEq(RecoveryEngine.displayNameMatches(screenName: "LG ULTRAGEAR (1)", productName: "LG ULTRAGEAR"), true, "duplicate twin suffix match")
        assertEq(RecoveryEngine.displayNameMatches(screenName: "LG ULTRAGEAR PLUS", productName: "LG ULTRAGEAR"), false, "different model must not false-match")

        // 15. Multi-monitor targeting: selects union of all storming ports (by name + HiDPI native fallback), manual targets all
        let disp2 = OnlineDisplayInfo(id: 2, name: "DELL U2723QE", width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, nativePixelWidth: 3840, nativePixelHeight: 2160)
        let disp4 = OnlineDisplayInfo(id: 4, name: "LG ULTRAGEAR", width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, nativePixelWidth: 2560, nativePixelHeight: 1440)
        let stormLG = StormAnalysis(storm: true, portName: "p1", productName: "LG ULTRAGEAR", maxWidth: 2560, maxHeight: 1440, reason: "late", irqCount: 3, doublePairOffsetsSec: [4.4], lastEventTime: 100)
        let stormDellNoName = StormAnalysis(storm: true, portName: "p2", productName: nil, maxWidth: 3840, maxHeight: 2160, reason: "late", irqCount: 3, doublePairOffsetsSec: [4.8], lastEventTime: 100)

        assertEq(
            RecoveryEngine.selectTargetDisplays(displays: [disp2, disp4], stormingPorts: [stormLG]),
            [4],
            "single storming port must target matching display by name"
        )
        assertEq(
            RecoveryEngine.selectTargetDisplays(displays: [disp2, disp4], stormingPorts: [stormLG, stormDellNoName]),
            [4, 2],
            "multiple storming ports must target union including HiDPI display matched via native dims"
        )
        assertEq(
            RecoveryEngine.selectTargetDisplays(displays: [disp2, disp4], stormingPorts: []),
            [2, 4],
            "manual recovery (empty stormingPorts) must target all online external displays"
        )

        // 16. ModeBounce Tier 1: high-refresh (>61Hz) prefers standard 60Hz over PAL 50Hz
        let modesWith50And60 = [
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 120.0),
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 50.0),
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60.0),
        ]
        assertEq(
            RecoveryEngine.chooseBounceMode(original: orig120, candidates: modesWith50And60),
            ModeBounceChoice(index: 2, strategy: .refreshRate),
            "120Hz bounce must prefer standard 60Hz over 50Hz"
        )

        // 17. ModeBounce Tier 1: 4K60 prefers 30Hz (below 340 MHz) over 50Hz and avoids 24Hz cinema
        let orig4K60 = DisplayModeDescriptor(width: 3840, height: 2160, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60.0)
        let modes4K60 = [
            orig4K60,
            DisplayModeDescriptor(width: 3840, height: 2160, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 24.0),
            DisplayModeDescriptor(width: 3840, height: 2160, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 50.0),
            DisplayModeDescriptor(width: 3840, height: 2160, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 30.0),
        ]
        assertEq(
            RecoveryEngine.chooseBounceMode(original: orig4K60, candidates: modes4K60),
            ModeBounceChoice(index: 3, strategy: .refreshRate),
            "4K60 bounce must pick 30Hz over 24Hz and 50Hz"
        )

        // 18. Fresh mode lookup on restore: prefers exact ioFlags, then closest refresh rate, rejecting mismatched Hz
        let targetOrig = DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60.0, isUsableForDesktopGUI: true, ioFlags: 0x02000007)
        let freshList = [
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 50.0, isUsableForDesktopGUI: true, ioFlags: 0x02000007),
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 59.94, isUsableForDesktopGUI: true, ioFlags: 0x00000007),
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60.0, isUsableForDesktopGUI: true, ioFlags: 0x00000007),
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60.0, isUsableForDesktopGUI: true, ioFlags: 0x02000007),
        ]
        assertEq(
            RecoveryEngine.findMatchingModeIndex(target: targetOrig, in: freshList),
            3,
            "fresh mode lookup must prefer exact ioFlags and 60.0Hz"
        )
        assertEq(
            targetOrig.matches(freshList[0]),
            false,
            "50Hz must not match 60Hz descriptor"
        )
        assertEq(
            targetOrig.matches(freshList[1]),
            true,
            "59.94Hz must match 60.0Hz within 0.5Hz tolerance"
        )

        // 19. ModeBounce clean timing preference: avoids TV/interlaced modes when clean PC 1080p exists, skips 1080i-only for 720p
        let tvFlag = UInt32(0x00100000)         // kDisplayModeTelevisionFlag
        let interlacedFlag = UInt32(0x00000040) // kDisplayModeInterlacedFlag
        let validSafe = UInt32(0x00000003)      // kDisplayModeValidFlag | kDisplayModeSafeFlag
        let modesMixed1080 = [
            origSingleHz1440,
            DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60.0, isUsableForDesktopGUI: true, ioFlags: validSafe | interlacedFlag, ioDisplayModeID: 10),
            DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60.0, isUsableForDesktopGUI: true, ioFlags: validSafe | tvFlag, ioDisplayModeID: 11),
            DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60.0, isUsableForDesktopGUI: true, ioFlags: validSafe, ioDisplayModeID: 12),
        ]
        assertEq(
            RecoveryEngine.chooseBounceMode(original: origSingleHz1440, candidates: modesMixed1080),
            ModeBounceChoice(index: 3, strategy: .resolution),
            "resolution fallback must prefer clean PC 1080p over TV/interlaced 1080p"
        )
        let modesInterlacedOnly1080 = [
            origSingleHz1440,
            DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60.0, isUsableForDesktopGUI: true, ioFlags: validSafe | interlacedFlag, ioDisplayModeID: 10),
            DisplayModeDescriptor(width: 1280, height: 720, pixelWidth: 1280, pixelHeight: 720, refreshRate: 60.0, isUsableForDesktopGUI: true, ioFlags: validSafe, ioDisplayModeID: 13),
        ]
        assertEq(
            RecoveryEngine.chooseBounceMode(original: origSingleHz1440, candidates: modesInterlacedOnly1080),
            ModeBounceChoice(index: 2, strategy: .resolution),
            "resolution fallback must skip interlaced-only 1080i and pick progressive 720p"
        )

        // 20. Ranked restore lookup: prefers exact ioDisplayModeID over ioFlags, and returns all matching indices
        let targetWithID = DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60.0, isUsableForDesktopGUI: true, ioFlags: 0x02000007, ioDisplayModeID: 72)
        let dupFresh = [
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60.0, isUsableForDesktopGUI: true, ioFlags: 0x02000007, ioDisplayModeID: 70),
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60.0, isUsableForDesktopGUI: true, ioFlags: 0x02000007, ioDisplayModeID: 72),
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60.0, isUsableForDesktopGUI: true, ioFlags: 0x00000003, ioDisplayModeID: 71),
        ]
        assertEq(
            RecoveryEngine.findMatchingModeIndices(target: targetWithID, in: dupFresh),
            [1, 0, 2],
            "ranked restore lookup must order exact ioDisplayModeID first, then exact ioFlags, then remaining matches"
        )
        let relaxedCandidates = [
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, refreshRate: 60.0, isUsableForDesktopGUI: true, ioFlags: validSafe, ioDisplayModeID: 80),
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 59.0, isUsableForDesktopGUI: true, ioFlags: validSafe, ioDisplayModeID: 81),
        ]
        assertEq(
            RecoveryEngine.findRelaxedMatchingModeIndices(target: targetWithID, in: relaxedCandidates),
            [1, 0],
            "relaxed lookup must prefer matching HiDPI state (non-HiDPI) first"
        )

        print("ALL 20 unit tests (StormDetector + RecoveryEngine) PASSED.")
    }
}
