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

        // 7. Post-step verification: one burst (including closely spaced resync pairs) is below the
        //    repeating-storm threshold; two distinct bursts (>=1s apart) register as still storming.
        let postOneBurst = DPPortSnapshot(
            portName: "test_post_one_burst", productName: "Test Monitor", maxWidth: 3840, maxHeight: 1600,
            events: [
                makeState(10.0, "LaneCount", 4),
                makeIRQ(14.73),
                makeIRQ(14.741),
                makeIRQ(24.00), makeIRQ(24.012),
                makeIRQ(24.50), makeIRQ(24.512),
            ]
        )
        let oneBurstRes = StormDetector.analyze(port: postOneBurst, sinceEventTime: baselineTicks, timebase: tb24MHz)
        assertEq(oneBurstRes.burstCount, 1, "closely spaced resync pairs (<1s) must merge into 1 burst")
        assertEq(oneBurstRes.storm, false, "a single post-action burst must not immediately fail recovery")

        let postRepeating = DPPortSnapshot(
            portName: "test_post_storm", productName: "Test Monitor", maxWidth: 3840, maxHeight: 1600,
            events: [
                makeState(10.0, "LaneCount", 4),
                makeIRQ(14.73),
                makeIRQ(14.741),
                makeIRQ(24.00), makeIRQ(24.012),
                makeIRQ(29.01), makeIRQ(29.022),
            ]
        )
        let repeatingRes = StormDetector.analyze(port: postRepeating, sinceEventTime: baselineTicks, timebase: tb24MHz)
        assertEq(repeatingRes.burstCount, 2, "pairs 5s apart must count as 2 bursts")
        assertEq(repeatingRes.storm, true, "repeating double-IRQ bursts after baseline must register as still storming")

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

        // 21. Mode B recency window: stale historical pairs (>30s before nowTicks) are ignored even on
        //     a link that stayed up, while a fresh storm on a long-lived link IS still detected.
        let longLivedLink = DPPortSnapshot(
            portName: "test_long_link", productName: "Test Monitor", maxWidth: 3840, maxHeight: 1600,
            events: [
                makeState(10.0, "LaneCount", 4),
                makeIRQ(11.29),
                makeIRQ(13.26),
                makeIRQ(5000.0), makeIRQ(5000.011),
                makeIRQ(5005.0), makeIRQ(5005.011),
            ]
        )
        let freshOnLongLink = StormDetector.analyze(
            port: longLivedLink, nowTicks: UInt64(5006.0 * Double(sec)), timebase: tb24MHz
        )
        assertEq(freshOnLongLink.storm, true, "fresh storm on a dock link that stayed up must still be detected")

        let staleOnLongLink = StormDetector.analyze(
            port: longLivedLink, nowTicks: UInt64(5600.0 * Double(sec)), timebase: tb24MHz
        )
        assertEq(staleOnLongLink.storm, false, "old pairs >30s before nowTicks must be ignored as stale history")
        assertEq(staleOnLongLink.reason, "clean", "stale long-link reason")

        // 22. Confirmation: a wake candidate only counts if the storm repeats and the link stays up
        let lgPort = DPPortSnapshot(
            portName: "dcp#a", productName: "LG ULTRAGEAR", maxWidth: 2560, maxHeight: 1440,
            events: stuckMulti.events, registryID: 0xA
        )
        let otherPort = DPPortSnapshot(
            portName: "dcp#b", productName: "27GL850", maxWidth: 2560, maxHeight: 1440,
            events: healthy.events, registryID: 0xB
        )
        let lgCandidate = StormDetector.analyze(port: lgPort, timebase: tb24MHz)
        assertEq(lgCandidate.storm, true, "multi-pair wake is a candidate")
        assertEq(lgCandidate.portKey, "a", "port key comes from the registry entry ID")
        let lgLater = DPPortSnapshot(
            portName: "dcp#a", productName: "LG ULTRAGEAR", maxWidth: 2560, maxHeight: 1440,
            events: lgPort.events + [makeIRQ(24.05), makeIRQ(24.061)], registryID: 0xA
        )
        assertEq(
            StormDetector.confirmStorms(candidates: [lgCandidate], in: [otherPort, lgLater], timebase: tb24MHz).map(\.label),
            ["LG ULTRAGEAR"],
            "candidate with a new pair since it was flagged is confirmed (matched by key, not list order)"
        )
        assertEq(
            StormDetector.confirmStorms(candidates: [lgCandidate], in: [lgPort], timebase: tb24MHz).count,
            0,
            "candidate with no new pairs (stale or single self-resolving retry) is not confirmed"
        )
        assertEq(
            StormDetector.confirmStorms(candidates: [lgCandidate], in: [otherPort], timebase: tb24MHz).count,
            0,
            "candidate whose port disappeared is not confirmed"
        )
        let lgWentAsleep = DPPortSnapshot(
            portName: "dcp#a", productName: "LG ULTRAGEAR", maxWidth: 2560, maxHeight: 1440,
            events: lgLater.events + [makeState(25.0, "LaneCount", 0)], registryID: 0xA
        )
        assertEq(
            StormDetector.confirmStorms(candidates: [lgCandidate], in: [lgWentAsleep], timebase: tb24MHz).count,
            0,
            "candidate whose link went down during confirmation must not confirm"
        )

        // 23. Post-action checks watch only the target port, handle twin monitors safely, and still
        //     follow a service re-created with a new registry ID (whether before or after baselines).
        let baselinesAB = StormDetector.baselines([lgPort, otherPort])
        let lgTwin = DPPortSnapshot(
            portName: "dcp#d", productName: "LG ULTRAGEAR", maxWidth: 2560, maxHeight: 1440,
            events: healthy.events, registryID: 0xD
        )
        let lgRecreated = DPPortSnapshot(
            portName: "dcp#c", productName: "LG ULTRAGEAR", maxWidth: 2560, maxHeight: 1440,
            events: healthy.events + [makeIRQ(30.0), makeIRQ(30.011), makeIRQ(35.0), makeIRQ(35.011)],
            registryID: 0xC
        )
        assertEq(
            StormDetector.portsToWatch([lgPort, otherPort], watch: [lgCandidate]).map(\.portKey),
            ["a"],
            "post-check watches only the storming port"
        )
        assertEq(
            StormDetector.portsToWatch([lgPort, lgTwin], watch: [lgCandidate]).map(\.portKey),
            ["a"],
            "identical twin monitor is not dragged in while original registry key is present"
        )
        assertEq(
            StormDetector.portsToWatch([otherPort, lgRecreated], watch: [lgCandidate]).map(\.portKey),
            ["c"],
            "a re-created port (new registry ID, same monitor) is still watched"
        )
        // Step 2 case: service recreated BEFORE baselines was snapshotted (baselines already contains "c")
        let baselinesStep2 = StormDetector.baselines([
            otherPort,
            DPPortSnapshot(portName: "dcp#c", productName: "LG ULTRAGEAR", maxWidth: 2560, maxHeight: 1440, events: healthy.events, registryID: 0xC),
        ])
        let step2RecreatedCheck = StormDetector.analyzeSince(
            ports: [otherPort, lgRecreated], baselines: baselinesStep2, watch: [lgCandidate], timebase: tb24MHz
        )
        assertEq(step2RecreatedCheck.map(\.portKey), ["c"], "Step 2 recreated port before baseline must still be watched")
        assertEq(step2RecreatedCheck.first?.storm, true, "repeating bursts on Step 2 recreated port must be caught")

        assertEq(
            StormDetector.portsToWatch([lgPort, otherPort], watch: []).map(\.portKey),
            ["a", "b"],
            "an empty watch list means all ports"
        )
        let otherStorming = DPPortSnapshot(
            portName: "dcp#b", productName: "27GL850", maxWidth: 2560, maxHeight: 1440,
            events: otherPort.events + [makeIRQ(30.0), makeIRQ(30.011), makeIRQ(35.0), makeIRQ(35.011)],
            registryID: 0xB
        )
        let scoped = StormDetector.analyzeSince(
            ports: [lgPort, otherStorming], baselines: baselinesAB, watch: [lgCandidate], timebase: tb24MHz
        )
        assertEq(scoped.map(\.portKey), ["a"], "analyzeSince reports only watched ports")
        assertEq(scoped.contains { $0.storm }, false, "IRQs on another monitor must not fail the recovered port's check")

        // 24. Pixel clock estimate vs the 340 MHz HDMI 2.0 scrambling threshold (including broken EDID guard)
        func clock(_ m: DisplayModeDescriptor, _ nw: Int? = nil, _ nh: Int? = nil) -> Double? {
            RecoveryEngine.estimatedPixelClockMHz(mode: m, nativePixelWidth: nw, nativePixelHeight: nh)
        }
        assertEq(RecoveryEngine.needsScrambling(clock(origSingleHz1440, 2560, 1440)), false, "1440p60 (27GL850) is below 340 MHz")
        assertEq(RecoveryEngine.needsScrambling(clock(orig120, 2560, 1440)), true, "1440p120 is above 340 MHz")
        let origAW85 = DisplayModeDescriptor(width: 3840, height: 1600, pixelWidth: 3840, pixelHeight: 1600, refreshRate: 85.0)
        assertEq(RecoveryEngine.needsScrambling(clock(origAW85, 3840, 1600)), true, "3840x1600@85 (AW3821DW) is above 340 MHz")
        let hidpi30 = DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, refreshRate: 30.0)
        assertEq(RecoveryEngine.needsScrambling(clock(hidpi30, 3840, 2160)), false, "HiDPI mode uses the panel's native timing (4K30), not the backing store")
        let hidpi4K60 = DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60.0)
        assertEq(RecoveryEngine.needsScrambling(clock(hidpi4K60, 1920, 1080)), true, "broken EDID flagging 1080p as native must not underestimate 4K60 HiDPI below 340 MHz")
        assertEq(RecoveryEngine.needsScrambling(clock(orig120, 1920, 1080)), true, "a too-small native size never lowers the estimate below a non-HiDPI mode itself")
        let unknownHz = DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 0)
        assertEq(clock(unknownHz) == nil, true, "unknown refresh rate gives no estimate")
        assertEq(RecoveryEngine.needsScrambling(nil), true, "unknown pixel clock never blocks recovery")

        // 25. Tier 1 prefers a lower rate that crosses at or below 340 MHz: AW3821DW 85Hz -> 30Hz, not 60Hz (~440 MHz)
        let modesAW = [
            origAW85,
            DisplayModeDescriptor(width: 3840, height: 1600, pixelWidth: 3840, pixelHeight: 1600, refreshRate: 60.0),
            DisplayModeDescriptor(width: 3840, height: 1600, pixelWidth: 3840, pixelHeight: 1600, refreshRate: 50.0),
            DisplayModeDescriptor(width: 3840, height: 1600, pixelWidth: 3840, pixelHeight: 1600, refreshRate: 30.0),
            DisplayModeDescriptor(width: 3840, height: 1600, pixelWidth: 3840, pixelHeight: 1600, refreshRate: 24.0),
        ]
        assertEq(
            RecoveryEngine.chooseBounceMode(original: origAW85, candidates: modesAW, nativePixelWidth: 3840, nativePixelHeight: 1600),
            ModeBounceChoice(index: 3, strategy: .refreshRate),
            "85Hz ultrawide must bounce to 30Hz, the highest rate at or below 340 MHz"
        )

        // 26. Tier 1 upward bounce only when allowed; otherwise the resolution fallback
        let orig1440at60 = DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60.0)
        let modesUpOnly = [
            orig1440at60,
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 144.0),
            DisplayModeDescriptor(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 120.0),
            DisplayModeDescriptor(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60.0),
        ]
        assertEq(
            RecoveryEngine.chooseBounceMode(original: orig1440at60, candidates: modesUpOnly),
            ModeBounceChoice(index: 2, strategy: .refreshRate),
            "with no lower rate, an allowed upward bounce takes the smallest step up"
        )
        assertEq(
            RecoveryEngine.chooseBounceMode(original: orig1440at60, candidates: modesUpOnly, allowUpwardRefresh: false),
            ModeBounceChoice(index: 3, strategy: .resolution),
            "with upward bounces disallowed, fall back to a lower resolution"
        )

        // 27. Gating: a storming port whose display is at or below 340 MHz is dropped; others are kept
        let dispLG = OnlineDisplayInfo(id: 4, name: "LG ULTRAGEAR", width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, nativePixelWidth: 2560, nativePixelHeight: 1440)
        let disp27 = OnlineDisplayInfo(id: 5, name: "27GL850", width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, nativePixelWidth: 2560, nativePixelHeight: 1440)
        let storm27 = StormAnalysis(storm: true, portName: "p27", productName: "27GL850", maxWidth: 2560, maxHeight: 1440, reason: "multi", irqCount: 12, doublePairOffsetsSec: [1.62, 2.19], lastEventTime: 100, registryID: 0x27)
        let stormUnnamed = StormAnalysis(storm: true, portName: "pX", productName: nil, maxWidth: nil, maxHeight: nil, reason: "late", irqCount: 3, doublePairOffsetsSec: [4.4], lastEventTime: 100)
        assertEq(
            RecoveryEngine.gatedPortKeys(stormingPorts: [stormLG, storm27, stormUnnamed], displays: [dispLG, disp27], targets: [4, 5], gatedIDs: [5]),
            ["27"],
            "only the port whose display was skipped is gated; an unmatched port stays watched while any target was bounced"
        )
        assertEq(
            RecoveryEngine.gatedPortKeys(stormingPorts: [stormUnnamed], displays: [dispLG, disp27], targets: [4, 5], gatedIDs: [4, 5]),
            ["pX"],
            "an unmatched port is gated when every target display was skipped"
        )

        // 28. Burst counting anchors to burstStart so continuous rapid pairs don't chain into 1 burst
        assertEq(StormDetector.burstCount([24.0, 24.4, 24.8]), 1, "brief flurry within 1s merges into 1 burst")
        assertEq(StormDetector.burstCount([24.0, 24.6, 25.2, 25.8]), 2, "continuous 0.6s pairs across 1.8s must not chain into 1 burst")

        // 29. Mode A stops reporting storm if link went down during observation
        let postAsleep = DPPortSnapshot(
            portName: "test_post_asleep", productName: "Test Monitor", maxWidth: 3840, maxHeight: 1600,
            events: postRepeating.events + [makeState(31.0, "LaneCount", 0)]
        )
        let postAsleepRes = StormDetector.analyze(port: postAsleep, sinceEventTime: baselineTicks, timebase: tb24MHz)
        assertEq(postAsleepRes.storm, false, "Mode A must not escalate when link is currently down")
        assertEq(postAsleepRes.reason, "link_currently_down", "Mode A link-down reason")

        // 30. Tier 1 keeps CEA-861 4K30 (TV flag) when crossing 340 MHz, while still preferring clean 30Hz if present
        let modes4KTV30 = [
            DisplayModeDescriptor(width: 3840, height: 2160, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60.0, isUsableForDesktopGUI: true, ioFlags: validSafe),
            DisplayModeDescriptor(width: 3840, height: 2160, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 120.0, isUsableForDesktopGUI: true, ioFlags: validSafe),
            DisplayModeDescriptor(width: 3840, height: 2160, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 50.0, isUsableForDesktopGUI: true, ioFlags: validSafe),
            DisplayModeDescriptor(width: 3840, height: 2160, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 30.0, isUsableForDesktopGUI: true, ioFlags: validSafe | tvFlag),
            DisplayModeDescriptor(width: 3840, height: 2160, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 24.0, isUsableForDesktopGUI: true, ioFlags: validSafe),
        ]
        assertEq(
            RecoveryEngine.chooseBounceMode(
                original: modes4KTV30[0], candidates: modes4KTV30, nativePixelWidth: 3840, nativePixelHeight: 2160, allowUpwardRefresh: false
            ),
            ModeBounceChoice(index: 3, strategy: .refreshRate),
            "4K60 must keep CEA-861 30Hz (TV flag) to cross below 340 MHz instead of staying at 50Hz or 24Hz"
        )
        let modes4KBoth30 = modes4KTV30 + [
            DisplayModeDescriptor(width: 3840, height: 2160, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 30.0, isUsableForDesktopGUI: true, ioFlags: validSafe),
        ]
        assertEq(
            RecoveryEngine.chooseBounceMode(
                original: modes4KBoth30[0], candidates: modes4KBoth30, nativePixelWidth: 3840, nativePixelHeight: 2160, allowUpwardRefresh: false
            ),
            ModeBounceChoice(index: 5, strategy: .refreshRate),
            "clean PC 30Hz must still beat TV-flagged 30Hz when both exist"
        )

        // 31. Gating: an identified storming port that is offline (unmatched) must NOT be gated by another online <=340 MHz display
        let stormOfflineDell = StormAnalysis(
            storm: true, portName: "pDell", productName: "DELL U2723QE", maxWidth: 3840, maxHeight: 2160,
            reason: "multi", irqCount: 6, doublePairOffsetsSec: [4.4, 9.4], lastEventTime: 100, registryID: 0xDE
        )
        assertEq(
            RecoveryEngine.gatedPortKeys(stormingPorts: [stormOfflineDell], displays: [disp27], targets: [5], gatedIDs: [5]),
            [],
            "offline high-bandwidth monitor must not be gated just because a different <=340 MHz monitor is online"
        )

        print("ALL 31 unit tests (StormDetector + RecoveryEngine) PASSED.")
    }
}
