# Changelog

All notable changes to `hdmi-wake-guard` are documented here.

To update an existing installation:

```bash
cd hdmi-wake-guard
git pull
make install
```

---

## 2026-12-10

### Added
- **Sound on Recovery** menu-bar toggle (off by default, remembered across restarts) — plays a short macOS chime (`Glass` on recovery, `Basso` on failure) when enabled so you know when a stuck wake was caught automatically.
- Added [SECURITY.md](SECURITY.md) documenting the app's permissions, touched paths, and vulnerability reporting process.
- Updated the menu-bar preview screenshot and README quick controls.

### Fixed
- Fixed a `launchctl bootout` / `bootstrap` timing race in `scripts/install.sh` when reinstalling over an already-running agent.

---

## 2026-12-09

### Added
- Initial release of `hdmi-wake-guard`:
  - Native Swift + `IOKit` detector for Apple Silicon DCP (`AppleDCPDPTXRemotePortUFP`) downstream HDMI 2.0 double-IRQ wake storms.
  - Two-step automatic recovery: session-scoped cross-340 MHz refresh-rate bounce (keeping resolution and window positions intact), with `pmset`/`caffeinate` DisplayPort link-cycle fallback.
  - Menu-bar status icon, `⌃⌥⌘R` manual recovery shortcut, bounded local log viewer (`~/Library/Logs/hdmi-wake-guard.log`), and `--check` / `--bounce` CLI flags.
  - LaunchAgent installer/uninstaller (`make install` / `make uninstall`) and unit tests (`make test`).
