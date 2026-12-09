import Foundation
import IOKit

struct DPPortEvent: Equatable {
    let timeTicks: UInt64
    let eventClass: String
    let state: String?
    let stateValue: Int?
    let action: String?
    let queueOp: String?
}

struct DPPortSnapshot {
    let portName: String
    let productName: String?
    let maxWidth: Int?
    let maxHeight: Int?
    let events: [DPPortEvent]
}

struct StormAnalysis: Equatable {
    let storm: Bool
    let portName: String
    let productName: String?
    let maxWidth: Int?
    let maxHeight: Int?
    let reason: String
    let irqCount: Int
    let doublePairOffsetsSec: [Double]
    let lastEventTime: UInt64
}

enum StormDetector {
    /// Converts a mach_absolute_time tick delta to seconds using the host's live timebase.
    /// (On Apple Silicon this is 125/3 ns per tick = 24 MHz.)
    static func ticksToSeconds(_ deltaTicks: UInt64, timebase: mach_timebase_info_data_t? = nil) -> Double {
        var tb = timebase ?? mach_timebase_info_data_t(numer: 0, denom: 0)
        if tb.denom == 0 {
            mach_timebase_info(&tb)
        }
        guard tb.denom != 0 else { return Double(deltaTicks) / 24_000_000.0 }
        return Double(deltaTicks) * Double(tb.numer) / Double(tb.denom) / 1_000_000_000.0
    }

    /// Reads all external DisplayPort transmitter remote port EventLogs directly via native IOKit.
    static func readExternalPorts() -> [DPPortSnapshot] {
        var iter: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("AppleDCPDPTXRemotePortUFP"),
            &iter
        )
        guard kr == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iter) }

        var snapshots: [DPPortSnapshot] = []
        var idx = 0
        while case let svc = IOIteratorNext(iter), svc != 0 {
            defer { IOObjectRelease(svc) }
            idx += 1

            var nameBuf = [CChar](repeating: 0, count: 128)
            IORegistryEntryGetName(svc, &nameBuf)
            let rawName = String(cString: nameBuf)
            let portName = rawName.isEmpty ? "port_\(idx)" : "\(rawName)#\(idx)"

            let hints = IORegistryEntryCreateCFProperty(
                svc, "DisplayHints" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? [String: Any]

            let productName = hints?["ProductName"] as? String
            let maxW = (hints?["MaxW"] as? NSNumber)?.intValue
            let maxH = (hints?["MaxH"] as? NSNumber)?.intValue

            let rawEvents = IORegistryEntryCreateCFProperty(
                svc, "EventLog" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? [[String: Any]] ?? []

            var parsed: [DPPortEvent] = []
            parsed.reserveCapacity(rawEvents.count)
            for item in rawEvents {
                guard let tNum = item["EventTime"] as? NSNumber else { continue }
                let cls = (item["EventClass"] as? String) ?? ""
                let payload = item["EventPayload"] as? [String: Any]
                parsed.append(DPPortEvent(
                    timeTicks: tNum.uint64Value,
                    eventClass: cls,
                    state: payload?["State"] as? String,
                    stateValue: (payload?["Value"] as? NSNumber)?.intValue,
                    action: payload?["Action"] as? String,
                    queueOp: payload?["QueueOp"] as? String
                ))
            }

            // Only include ports that have meaningful display history or active hints
            if parsed.count > 1 || productName != nil {
                snapshots.append(DPPortSnapshot(
                    portName: portName,
                    productName: productName,
                    maxWidth: maxW,
                    maxHeight: maxH,
                    events: parsed
                ))
            }
        }
        return snapshots
    }

    /// Analyzes a single port's EventLog for the stuck HDMI wake double-IRQ retry storm.
    ///
    /// Hardware signature on Apple Silicon DCP + DP-to-HDMI 2.0 protocol converters:
    /// - Healthy wake: 2 single HPD IRQs (~1.3s and ~3.2s after link-up), 0 double pairs.
    /// - Fresh cable hotplug: may emit 1 early double-IRQ pair (~2.2s) followed by clean completion.
    /// - Stuck wake: 1st IRQ (~1.3-2.1s), completion IRQ misses, then double-IRQ pairs
    ///   (10-15ms apart) begin at >=4.0s and repeat with exponential backoff capped at 5.0s.
    static func analyze(
        port: DPPortSnapshot,
        sinceEventTime: UInt64 = 0,
        timebase: mach_timebase_info_data_t? = nil
    ) -> StormAnalysis {
        let events = port.events
        guard let lastEventTime = events.last?.timeTicks else {
            return StormAnalysis(
                storm: false, portName: port.portName, productName: port.productName,
                maxWidth: port.maxWidth, maxHeight: port.maxHeight,
                reason: "no_events", irqCount: 0, doublePairOffsetsSec: [], lastEventTime: 0
            )
        }

        // Mode A: Post-recovery verification — check strictly for NEW double-IRQ pairs after baseline.
        if sinceEventTime > 0 {
            let newIrqTicks = events
                .filter { $0.timeTicks > sinceEventTime && $0.action == "IRQ" && $0.queueOp == "Enqueue" }
                .map { $0.timeTicks }

            var pairGapsMs: [Double] = []
            var i = 0
            while i + 1 < newIrqTicks.count {
                let dtSec = ticksToSeconds(newIrqTicks[i + 1] &- newIrqTicks[i], timebase: timebase)
                if dtSec <= 0.050 {
                    pairGapsMs.append((dtSec * 1000.0 * 10.0).rounded() / 10.0)
                    i += 2
                } else {
                    i += 1
                }
            }
            let storm = !pairGapsMs.isEmpty
            return StormAnalysis(
                storm: storm,
                portName: port.portName,
                productName: port.productName,
                maxWidth: port.maxWidth,
                maxHeight: port.maxHeight,
                reason: storm ? "post_action_double_irq_pairs(\(pairGapsMs.count))" : "post_action_quiet",
                irqCount: newIrqTicks.count,
                doublePairOffsetsSec: pairGapsMs,
                lastEventTime: lastEventTime
            )
        }

        // Mode B: Wake inspection — anchor to the most recent link-up (LaneCount > 0).
        var lastUpIdx: Int? = nil
        for idx in stride(from: events.count - 1, through: 0, by: -1) {
            let ev = events[idx]
            if (ev.state == "LaneCount" || ev.state == "LinkRate"), ev.stateValue == 0 {
                return StormAnalysis(
                    storm: false, portName: port.portName, productName: port.productName,
                    maxWidth: port.maxWidth, maxHeight: port.maxHeight,
                    reason: "link_currently_down", irqCount: 0,
                    doublePairOffsetsSec: [], lastEventTime: lastEventTime
                )
            }
            if ev.state == "LaneCount", let v = ev.stateValue, v > 0 {
                lastUpIdx = idx
                break
            }
        }

        guard let upIdx = lastUpIdx else {
            return StormAnalysis(
                storm: false, portName: port.portName, productName: port.productName,
                maxWidth: port.maxWidth, maxHeight: port.maxHeight,
                reason: "no_link_up_found", irqCount: 0,
                doublePairOffsetsSec: [], lastEventTime: lastEventTime
            )
        }

        let upTime = events[upIdx].timeTicks
        let irqOffsets = events[(upIdx + 1)...]
            .filter { $0.action == "IRQ" && $0.queueOp == "Enqueue" }
            .map { ticksToSeconds($0.timeTicks &- upTime, timebase: timebase) }

        var pairStarts: [Double] = []
        var i = 0
        while i + 1 < irqOffsets.count {
            if (irqOffsets[i + 1] - irqOffsets[i]) <= 0.050 {
                pairStarts.append((irqOffsets[i] * 100.0).rounded() / 100.0)
                i += 2
            } else {
                i += 1
            }
        }

        let latePairs = pairStarts.filter { $0 >= 4.0 }
        let storm = !latePairs.isEmpty || pairStarts.count >= 2
        let reason: String
        if pairStarts.count >= 2 {
            reason = "multi_double_irq_pairs(\(pairStarts.count))"
        } else if let firstLate = latePairs.first {
            reason = "late_double_irq_pair_at_\(firstLate)s"
        } else {
            reason = "clean"
        }

        return StormAnalysis(
            storm: storm,
            portName: port.portName,
            productName: port.productName,
            maxWidth: port.maxWidth,
            maxHeight: port.maxHeight,
            reason: reason,
            irqCount: irqOffsets.count,
            doublePairOffsetsSec: pairStarts,
            lastEventTime: lastEventTime
        )
    }

    /// Scans all active external DP ports and returns all analyses (plus any storming port first).
    static func scanAllPorts(sinceEventTimeByPort: [String: UInt64] = [:]) -> [StormAnalysis] {
        readExternalPorts().map { port in
            analyze(port: port, sinceEventTime: sinceEventTimeByPort[port.portName] ?? 0)
        }
    }
}
