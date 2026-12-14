import Cocoa
import Foundation

let args = Array(CommandLine.arguments.dropFirst())

if args.contains("--help") || args.contains("-h") {
    print("""
    hdmi-wake-guard — Automatic recovery for stuck HDMI 2.0 wakes on Apple Silicon

    Usage:
      hdmi-wake-guard            Run menu-bar agent (default)
      hdmi-wake-guard --check    Inspect external DisplayPort EventLogs and exit (code 2 if storm active)
      hdmi-wake-guard --bounce   Run Step 1 mode bounce (refresh rate or resolution fallback) and exit
      hdmi-wake-guard --help     Show this help
    """)
    exit(0)
}

if args.contains("--check") {
    for line in RecoveryEngine.describeExternalDisplays() {
        print(line)
    }
    let analyses = StormDetector.scanAllPorts()
    if analyses.isEmpty {
        print("No active external DisplayPort/HDMI ports found.")
        exit(0)
    }
    for a in analyses {
        let dims = (a.maxWidth != nil && a.maxHeight != nil) ? " max=\(a.maxWidth!)x\(a.maxHeight!)" : ""
        print("\(a.label) [\(a.portName)\(dims)]: storm=\(a.storm) reason=\(a.reason) irqs=\(a.irqCount) pairs=\(a.doublePairOffsetsSec)")
    }
    let candidates = analyses.filter { $0.storm }
    guard !candidates.isEmpty else { exit(0) }

    // Same confirmation the app uses before recovering: the storm must still be repeating.
    print("Storm signature on \(candidates.count) port(s); watching \(StormDetector.repeatWindowSeconds)s to see if it repeats...")
    Thread.sleep(forTimeInterval: StormDetector.repeatWindowSeconds)
    let confirmed = StormDetector.confirmStorms(candidates: candidates, in: StormDetector.readExternalPorts())
    for c in candidates {
        let live = confirmed.contains { $0.portKey == c.portKey }
        print("\(c.label) [\(c.portName)]: \(live ? "storm ACTIVE (still repeating)" : "not repeating (stale history or a one-off burst)")")
    }
    exit(confirmed.isEmpty ? 0 : 2)
}

if args.contains("--bounce") {
    let result = RecoveryEngine.bounceExternalDisplayModes(holdSeconds: 2.5) { print($0) }
    exit((result.bounced && result.allRestored) ? 0 : 1)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
