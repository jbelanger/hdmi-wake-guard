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

        print("ALL 7 StormDetector unit tests PASSED.")
    }
}
