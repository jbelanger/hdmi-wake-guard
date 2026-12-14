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
    /// IORegistry entry ID of the port service (0 when unknown, e.g. in tests).
    var registryID: UInt64 = 0

    /// Stable identity for matching the same port across scans. Several ports can share a
    /// registry name (e.g. two `iop-dcpext0-nub` entries), and enumeration order is not
    /// guaranteed, so the registry entry ID is used when available.
    var portKey: String {
        registryID != 0 ? String(registryID, radix: 16) : portName
    }
}

struct StormAnalysis: Equatable {
    let storm: Bool
    let portName: String
    let productName: String?
    let maxWidth: Int?
    let maxHeight: Int?
    let reason: String
    let irqCount: Int
    /// Mode B (wake): start of each recent double-IRQ pair, in seconds after link-up.
    /// Mode A (post-action): start of each new double-IRQ pair, in seconds after the baseline event.
    let doublePairOffsetsSec: [Double]
    let lastEventTime: UInt64
    var registryID: UInt64 = 0
    /// Mode A only: number of distinct IRQ bursts (pairs less than `burstMergeSeconds` apart count once).
    var burstCount: Int = 0

    var portKey: String {
        registryID != 0 ? String(registryID, radix: 16) : portName
    }

    /// Human-readable name for logs: the monitor name when known, else the port name.
    var label: String {
        productName ?? portName
    }
}

enum StormDetector {
    /// Mode B only counts double-IRQ pairs within this many seconds of `nowTicks` (or the port's
    /// latest event when `nowTicks` is omitted). That ignores stale history from hours earlier even
    /// if a dock kept `LaneCount > 0` across sleep, while still catching a fresh storm on a
    /// long-lived link.
    static let recentPairWindowSeconds = 30.0

    /// Mode A merges double-IRQ pairs closer than this into one burst. A real stuck-wake storm repeats
    /// every 3.5–5.01 s; a monitor resyncing after a mode change can emit several pairs back to back.
    static let burstMergeSeconds = 1.0

    /// How long to watch for a storm to repeat. The stuck-wake backoff is capped at 5.01 s, so a live
    /// storm always emits another pair within this window.
    static let repeatWindowSeconds = 5.5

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

            var entryID: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(svc, &entryID) != KERN_SUCCESS {
                entryID = 0
            }
            let suffix = entryID != 0 ? String(entryID, radix: 16) : String(idx)
            let portName = rawName.isEmpty ? "port_\(suffix)" : "\(rawName)#\(suffix)"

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
                    events: parsed,
                    registryID: entryID
                ))
            }
        }
        return snapshots
    }

    /// Pairs up IRQ enqueue times: two IRQs at most 50 ms apart form one double-IRQ pair.
    /// Returns the tick time of the first IRQ of each pair.
    static func doublePairStarts(_ irqTicks: [UInt64], timebase: mach_timebase_info_data_t? = nil) -> [UInt64] {
        var starts: [UInt64] = []
        var i = 0
        while i + 1 < irqTicks.count {
            let delta = irqTicks[i + 1] >= irqTicks[i] ? (irqTicks[i + 1] &- irqTicks[i]) : 0
            let dtSec = ticksToSeconds(delta, timebase: timebase)
            if dtSec <= 0.050 {
                starts.append(irqTicks[i])
                i += 2
            } else {
                i += 1
            }
        }
        return starts
    }

    /// Counts bursts in a sorted list of pair offsets: pairs less than `mergeSeconds` after the
    /// start of the current burst belong to that burst.
    static func burstCount(_ offsetsSec: [Double], mergeSeconds: Double = burstMergeSeconds) -> Int {
        var count = 0
        var burstStart: Double?
        for offset in offsetsSec {
            if let start = burstStart, offset - start < mergeSeconds {
                continue
            }
            count += 1
            burstStart = offset
        }
        return count
    }

    /// True if the most recent LaneCount/LinkRate state transition tore the link down (`0`).
    static func isLinkCurrentlyDown(_ events: [DPPortEvent]) -> Bool {
        for ev in events.reversed() {
            if ev.state == "LaneCount" || ev.state == "LinkRate", let v = ev.stateValue {
                return v == 0
            }
        }
        return false
    }

    /// Analyzes a single port's EventLog for the stuck HDMI wake double-IRQ retry storm.
    ///
    /// Hardware signature on Apple Silicon DCP + DP-to-HDMI 2.0 protocol converters:
    /// - Healthy wake: 2 single HPD IRQs (~1.3s and ~3.2s after link-up), 0 double pairs.
    /// - Fresh cable hotplug: may emit 1 early double-IRQ pair (~2.2s) followed by clean completion.
    /// - Stuck wake: 1st IRQ (~1.3-2.1s), completion IRQ misses, then double-IRQ pairs
    ///   (10-15ms apart) begin at >=4.0s and repeat with exponential backoff capped at 5.0s.
    ///
    /// Mode B (`sinceEventTime == 0`) flags a wake *candidate* from recent pairs (within
    /// `recentPairWindowSeconds` of `nowTicks ?? lastEventTime`); callers confirm it is still live
    /// with `confirmStorms` before acting. Mode A (`sinceEventTime > 0`) looks only at events after
    /// the baseline and reports a storm when at least `minNewBursts` distinct bursts appeared.
    static func analyze(
        port: DPPortSnapshot,
        sinceEventTime: UInt64 = 0,
        minNewBursts: Int = 2,
        nowTicks: UInt64? = nil,
        timebase: mach_timebase_info_data_t? = nil
    ) -> StormAnalysis {
        let events = port.events
        guard let lastEventTime = events.last?.timeTicks else {
            return StormAnalysis(
                storm: false, portName: port.portName, productName: port.productName,
                maxWidth: port.maxWidth, maxHeight: port.maxHeight,
                reason: "no_events", irqCount: 0, doublePairOffsetsSec: [], lastEventTime: 0,
                registryID: port.registryID
            )
        }

        // Mode A: post-action check — only NEW double-IRQ pairs after the baseline count.
        if sinceEventTime > 0 {
            if isLinkCurrentlyDown(events) {
                return StormAnalysis(
                    storm: false,
                    portName: port.portName,
                    productName: port.productName,
                    maxWidth: port.maxWidth,
                    maxHeight: port.maxHeight,
                    reason: "link_currently_down",
                    irqCount: 0,
                    doublePairOffsetsSec: [],
                    lastEventTime: lastEventTime,
                    registryID: port.registryID
                )
            }
            let newIrqTicks = events
                .filter { $0.timeTicks > sinceEventTime && $0.action == "IRQ" && $0.queueOp == "Enqueue" }
                .map { $0.timeTicks }

            let offsetsSec = doublePairStarts(newIrqTicks, timebase: timebase).map { tick -> Double in
                let delta = tick >= sinceEventTime ? (tick &- sinceEventTime) : 0
                return (ticksToSeconds(delta, timebase: timebase) * 100.0).rounded() / 100.0
            }
            let bursts = burstCount(offsetsSec)
            let storm = bursts >= max(1, minNewBursts)
            let reason: String
            if storm {
                reason = "post_action_irq_bursts(\(bursts))"
            } else if bursts > 0 {
                reason = "post_action_irq_bursts(\(bursts))_below_\(minNewBursts)"
            } else {
                reason = "post_action_quiet"
            }
            return StormAnalysis(
                storm: storm,
                portName: port.portName,
                productName: port.productName,
                maxWidth: port.maxWidth,
                maxHeight: port.maxHeight,
                reason: reason,
                irqCount: newIrqTicks.count,
                doublePairOffsetsSec: offsetsSec,
                lastEventTime: lastEventTime,
                registryID: port.registryID,
                burstCount: bursts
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
                    doublePairOffsetsSec: [], lastEventTime: lastEventTime,
                    registryID: port.registryID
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
                doublePairOffsetsSec: [], lastEventTime: lastEventTime,
                registryID: port.registryID
            )
        }

        let upTime = events[upIdx].timeTicks
        let referenceTicks = nowTicks ?? lastEventTime
        let irqTicks = events[(upIdx + 1)...]
            .filter { $0.action == "IRQ" && $0.queueOp == "Enqueue" }
            .map { $0.timeTicks }

        let recentPairTicks = doublePairStarts(irqTicks, timebase: timebase).filter { pairTick in
            let ageTicks = referenceTicks >= pairTick ? (referenceTicks &- pairTick) : 0
            return ticksToSeconds(ageTicks, timebase: timebase) <= recentPairWindowSeconds
        }
        let pairStarts = recentPairTicks.map { pairTick -> Double in
            let delta = pairTick >= upTime ? (pairTick &- upTime) : 0
            return (ticksToSeconds(delta, timebase: timebase) * 100.0).rounded() / 100.0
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
            irqCount: irqTicks.count,
            doublePairOffsetsSec: pairStarts,
            lastEventTime: lastEventTime,
            registryID: port.registryID
        )
    }

    /// Scans all active external DP ports in wake-inspection mode (Mode B), using the live
    /// host clock so stale historical pairs from earlier wakes are ignored.
    static func scanAllPorts(nowTicks: UInt64? = nil) -> [StormAnalysis] {
        let now = nowTicks ?? mach_absolute_time()
        return readExternalPorts().map { analyze(port: $0, nowTicks: now) }
    }

    /// Records each port's newest EventTime, keyed by `portKey`, as the baseline for a post-action check.
    static func baselines(_ ports: [DPPortSnapshot]) -> [String: UInt64] {
        var result: [String: UInt64] = [:]
        for port in ports {
            result[port.portKey] = max(result[port.portKey] ?? 0, port.events.last?.timeTicks ?? 0)
        }
        return result
    }

    /// Picks the ports a post-action check should look at. An empty `watch` list means all ports.
    /// Matches by `portKey` first; if a watched port's registry ID disappeared (e.g. the IOKit
    /// service was re-created during Step 1 or Step 2, whether before or after `baselines` was
    /// snapshotted), falls back to matching ports carrying that missing watched monitor's name.
    static func portsToWatch(
        _ ports: [DPPortSnapshot],
        watch: [StormAnalysis]
    ) -> [DPPortSnapshot] {
        guard !watch.isEmpty else { return ports }
        let watchKeys = Set(watch.map(\.portKey))
        let presentKeys = Set(ports.map(\.portKey))
        let missingNames = Set(
            watch
                .filter { !presentKeys.contains($0.portKey) }
                .compactMap(\.productName)
        )
        return ports.filter { port in
            if watchKeys.contains(port.portKey) { return true }
            guard let name = port.productName else { return false }
            return missingNames.contains(name)
        }
    }

    /// Post-action check (Mode A) of the watched ports against `baselines`.
    /// A port missing from `baselines` appeared after the baseline, so all of its events are new.
    static func analyzeSince(
        ports: [DPPortSnapshot],
        baselines: [String: UInt64],
        watch: [StormAnalysis],
        minNewBursts: Int = 2,
        timebase: mach_timebase_info_data_t? = nil
    ) -> [StormAnalysis] {
        portsToWatch(ports, watch: watch).map { port in
            analyze(
                port: port,
                sinceEventTime: max(1, baselines[port.portKey] ?? 1),
                minNewBursts: minNewBursts,
                timebase: timebase
            )
        }
    }

    /// Keeps the wake candidates that are still live: at least one new double-IRQ pair since the
    /// candidate was flagged, and the link is still up. A stale or one-off burst produces none;
    /// a stuck wake repeats every <= 5.01 s. A candidate whose port disappeared is not confirmed.
    static func confirmStorms(
        candidates: [StormAnalysis],
        in ports: [DPPortSnapshot],
        timebase: mach_timebase_info_data_t? = nil
    ) -> [StormAnalysis] {
        candidates.compactMap { candidate in
            guard let port = ports.first(where: { $0.portKey == candidate.portKey }) else { return nil }
            guard !isLinkCurrentlyDown(port.events) else { return nil }
            let followUp = analyze(
                port: port,
                sinceEventTime: max(1, candidate.lastEventTime),
                minNewBursts: 1,
                timebase: timebase
            )
            guard followUp.storm else { return nil }
            return StormAnalysis(
                storm: true,
                portName: candidate.portName,
                productName: candidate.productName,
                maxWidth: candidate.maxWidth,
                maxHeight: candidate.maxHeight,
                reason: "\(candidate.reason)+repeating(\(followUp.doublePairOffsetsSec.count) new)",
                irqCount: candidate.irqCount,
                doublePairOffsetsSec: candidate.doublePairOffsetsSec,
                lastEventTime: followUp.lastEventTime,
                registryID: followUp.registryID
            )
        }
    }
}
