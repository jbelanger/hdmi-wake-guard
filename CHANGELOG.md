# Changelog

All notable changes to `hdmi-wake-guard` are documented here.

- **`.app` users:** Download the latest signed & notarized zip from [GitHub Releases](https://github.com/jbelanger/hdmi-wake-guard/releases/latest), quit the app from the menu bar, and replace `HDMI Wake Guard.app` in `/Applications`.
- **Terminal (`make install`) users:**
  ```bash
  cd ~/hdmi-wake-guard && git pull && make install
  ```

---

## v1.1.1 — 2026-12-10

### Fixed
- Prevented duplicate menu-bar icons when switching between Terminal (`make install`) and `HDMI Wake Guard.app` via a shared single-instance lockfile (`~/Library/Caches/com.hdmi-wake-guard.lock`).
- Added a one-click migration dialog when opening `HDMI Wake Guard.app` while an older Terminal LaunchAgent is still installed.
- Added a clear prompt if **Start at Login** is clicked while macOS is running the app from a temporary Gatekeeper App Translocation path (before moving it to `/Applications`).

---

## v1.1.0 — 2026-12-10

### Added
- **Signed & notarized macOS `.app` release (`HDMI-Wake-Guard-1.1.0.zip`):** Universal binary (`arm64` + `x86_64`, macOS 13+) signed with Apple Developer ID and notarized by Apple so non-technical users can install without Terminal or Gatekeeper warnings.
- **Start at Login** menu-bar toggle for `.app` installs (powered by macOS native `SMAppService.mainApp`), plus duplicate-launch protection.
- **Sound on Recovery** menu-bar toggle (off by default, remembered across restarts) — plays a short macOS chime (`Glass` on recovery, `Basso` on failure) when enabled so you know when a stuck wake was caught automatically.
- Added [SECURITY.md](SECURITY.md), `make app` / `make release` targets, and updated README guides and menu-bar preview.

### Fixed
- Fixed a `launchctl bootout` / `bootstrap` timing race in `scripts/install.sh` when reinstalling over an already-running agent.

---

## v1.0.0 — 2026-12-09

### Added
- Initial release of `hdmi-wake-guard`:
  - Native Swift + `IOKit` detector for Apple Silicon DCP (`AppleDCPDPTXRemotePortUFP`) downstream HDMI 2.0 double-IRQ wake storms.
  - Two-step automatic recovery: session-scoped cross-340 MHz refresh-rate bounce (keeping resolution and window positions intact), with `pmset`/`caffeinate` DisplayPort link-cycle fallback.
  - Menu-bar status icon, `⌃⌥⌘R` manual recovery shortcut, bounded local log viewer (`~/Library/Logs/hdmi-wake-guard.log`), and `--check` / `--bounce` CLI flags.
  - LaunchAgent installer/uninstaller (`make install` / `make uninstall`) and unit tests (`make test`).
