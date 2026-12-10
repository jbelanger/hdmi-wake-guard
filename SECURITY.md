# Security Policy

`hdmi-wake-guard` is intentionally kept small, self-contained, and compiled locally from source so anyone can audit the entire codebase before installing it.

## What the App Does (and Does Not Do)

- **Zero network access:** The app never opens network sockets, sends telemetry, checks for updates, or connects to the internet.
- **Zero third-party dependencies:** Built strictly against Apple's built-in macOS frameworks (`Cocoa`, `Carbon`, `CoreGraphics`, `IOKit`) from ~800 lines of plain Swift in [`Sources/`](Sources/).
- **No elevated privileges or privacy permissions:** Runs as a standard user-level LaunchAgent. It does **not** use `sudo`, root privileges, kernel extensions, Accessibility, Input Monitoring, Screen Recording, or Full Disk Access permissions.
- **No prebuilt binaries distributed:** `make install` compiles directly from the Swift source files in this repository using Apple's local `swiftc`.

### System APIs, Binaries, and Paths Touched

- **Hardware inspection (read-only):** Reads `AppleDCPDPTXRemotePortUFP` properties via `IOKit` to detect HDMI wake IRQ storms.
- **Wake & shortcut hooks:** Subscribes to `NSWorkspace` display/system wake notifications and registers a single Carbon hotkey (`⌃⌥⌘R`) for manual display recovery.
- **Display recovery:**
  - Step 1 calls `CoreGraphics` (`CGCompleteDisplayConfiguration(..., .forSession)`) to bounce refresh rate temporarily without modifying permanent display preferences.
  - Step 2 fallback (only if Step 1 does not clear an active storm) invokes `/usr/bin/pmset displaysleepnow` and `/usr/bin/caffeinate -u -t 5`.
- **Optional sound:** When **Sound on Recovery** is explicitly enabled by the user, plays macOS built-in system sounds (`Glass` / `Basso`) via `NSSound`.
- **Files written on disk (all inside your home directory):**
  - `~/Library/Application Support/hdmi-wake-guard/hdmi-wake-guard` — locally compiled binary
  - `~/Library/LaunchAgents/com.hdmi-wake-guard.agent.plist` — user login LaunchAgent
  - `~/Library/Logs/hdmi-wake-guard.log` (plus `.stdout.log` / `.stderr.log`) — local diagnostics log (automatically capped at ~256 KB)
  - `~/Library/Preferences/com.hdmi-wake-guard.agent.plist` — `UserDefaults` preference for the optional recovery sound toggle

Running `make uninstall` unloads the LaunchAgent and removes the installed binary and plist.

## Auditing Before You Install

All runtime logic lives in four Swift files plus the build/install scripts:

- [`Sources/main.swift`](Sources/main.swift)
- [`Sources/AppDelegate.swift`](Sources/AppDelegate.swift)
- [`Sources/StormDetector.swift`](Sources/StormDetector.swift)
- [`Sources/RecoveryEngine.swift`](Sources/RecoveryEngine.swift)
- [`Makefile`](Makefile) and [`scripts/install.sh`](scripts/install.sh)

## Supported Versions

Security fixes are applied to the latest commit on the `main` branch.

## Reporting a Vulnerability

If you discover a security issue or unintended behavior with security impact:

1. Please report it privately via GitHub's **Security → Report a vulnerability** feature on this repository if enabled.
2. Otherwise, open a brief GitHub issue noting that you have a security concern (without posting sensitive exploit details publicly) so we can coordinate a private follow-up.

Please do not disclose suspected vulnerabilities publicly until they have been reviewed and addressed.
