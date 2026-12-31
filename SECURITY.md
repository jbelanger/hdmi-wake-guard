# Security Policy

`hdmi-wake-guard` is intentionally kept small and self-contained so anyone can audit the entire codebase before downloading a release or compiling it locally.

## What the App Does (and Does Not Do)

- **Zero network access:** The app never opens network sockets, sends telemetry, checks for updates, or connects to the internet.
- **Zero third-party dependencies:** Built strictly against Apple's built-in macOS frameworks (`Cocoa`, `Carbon`, `CoreGraphics`, `IOKit`, `ServiceManagement`) from ~2,400 lines of plain Swift in [`Sources/`](Sources/).
- **No elevated privileges or privacy permissions:** Runs as a standard user app or user-level LaunchAgent. It does **not** use `sudo`, root privileges, kernel extensions, Accessibility, Input Monitoring, Screen Recording, or Full Disk Access permissions.
- **Notarized releases or build from source:** Prebuilt `.app` zips on GitHub Releases are compiled from this repository with Hardened Runtime, signed with an Apple Developer ID certificate (`39A66QB723`), and notarized by Apple. You can also inspect the source and compile locally with `make install` or `make app`.

### System APIs, Binaries, and Paths Touched

- **Hardware inspection (read-only):** Reads `AppleDCPDPTXRemotePortUFP` properties via `IOKit` to detect HDMI wake IRQ storms.
- **Wake & shortcut hooks:** Subscribes to `NSWorkspace` display/system wake notifications and registers a single Carbon hotkey (`⌃⌥⌘R`) for manual display recovery.
- **Login item, single-instance & migration (`.app` builds):** Uses Apple's built-in `SMAppService.mainApp` only when the user checks **Start at Login** (manageable in **System Settings → General → Login Items**). Uses `NSRunningApplication`, a local advisory `flock` lockfile, and `DistributedNotificationCenter` (`com.hdmi-wake-guard.showMenu`) to prevent duplicate menu-bar icons and offer clean replacement of older copies. If an older Terminal LaunchAgent (`com.hdmi-wake-guard.agent`) is present when opening the `.app`, it prompts before invoking `/bin/launchctl bootout` to replace it.
- **Display recovery:**
  - Step 1 calls `CoreGraphics` (`CGCompleteDisplayConfiguration(..., .forSession)`, falling back to `CGDisplaySetDisplayMode` + session re-commit only if a display fails to restore) to bounce refresh rate temporarily (or fall back to a temporary lower resolution on single-refresh-rate monitors) without modifying permanent display preferences.
  - Step 2 fallback (automatic wake recovery only, if Step 1 does not clear a repeating storm) invokes `/usr/bin/pmset displaysleepnow` and `/usr/bin/caffeinate -u -t 1`.
- **Optional sound:** When **Sound on Recovery** is explicitly enabled by the user, plays macOS built-in system sounds (`Glass` / `Basso`) via `NSSound`.
- **Files written on disk (all inside your home directory):**
  - `~/Library/Logs/hdmi-wake-guard.log` (plus `.stdout.log` / `.stderr.log` for LaunchAgent installs) — local diagnostics log (automatically capped at ~256 KB)
  - `~/Library/Caches/com.hdmi-wake-guard.lock` — 0-byte advisory lockfile preventing duplicate menu-bar instances
  - `~/Library/Preferences/com.hdmi-wake-guard.agent.plist` — `UserDefaults` preferences for the Auto-Recover and optional recovery sound toggles
  - *(Terminal `make install` only)* `~/Library/Application Support/hdmi-wake-guard/hdmi-wake-guard` and `~/Library/LaunchAgents/com.hdmi-wake-guard.agent.plist`

Running `make uninstall` unloads the LaunchAgent and removes the installed binary and plist. For `.app` installs, uncheck **Start at Login**, quit the app, and move it to the Trash.

## Auditing Before You Install

All runtime logic lives in four Swift files plus the build/install scripts:

- [`Sources/main.swift`](Sources/main.swift)
- [`Sources/AppDelegate.swift`](Sources/AppDelegate.swift)
- [`Sources/StormDetector.swift`](Sources/StormDetector.swift)
- [`Sources/RecoveryEngine.swift`](Sources/RecoveryEngine.swift)
- [`Makefile`](Makefile), [`Resources/Info.plist`](Resources/Info.plist), [`scripts/install.sh`](scripts/install.sh), [`scripts/build-app.sh`](scripts/build-app.sh), and [`scripts/package-release.sh`](scripts/package-release.sh)

## Supported Versions

Security fixes are applied to the latest commit on the `main` branch.

## Reporting a Vulnerability

If you discover a security issue or unintended behavior with security impact:

1. Please report it privately via GitHub's **Security → Report a vulnerability** feature on this repository if enabled.
2. Otherwise, open a brief GitHub issue noting that you have a security concern (without posting sensitive exploit details publicly) so we can coordinate a private follow-up.

Please do not disclose suspected vulnerabilities publicly until they have been reviewed and addressed.
