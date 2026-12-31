# Changelog

All notable changes to `hdmi-wake-guard` are documented here.

- **`.app` users:** Download the latest signed & notarized zip from [GitHub Releases](https://github.com/jbelanger/hdmi-wake-guard/releases/latest), quit the app from the menu bar, and replace `HDMI Wake Guard.app` in `/Applications`.
- **Terminal (`make install`) users:**
  ```bash
  cd ~/hdmi-wake-guard && git pull && make install
  ```

---

## v1.1.3 — 2026-12-31

### Added
- **Live repeat confirmation before recovering:** When a wake check spots a double-IRQ storm signature, the app now waits 5.5 s to verify the storm is still repeating (and ignores stale pairs older than 30 s) before acting — eliminating false bounces on self-resolving single wake retries.
- **340 MHz HDMI 2.0 scrambling threshold for auto-recovery:** Automatic wake recovery skips displays running at or below 340 MHz (e.g., 1440p @ 60 Hz, which cannot engage HDMI 2.0 SCDC scrambling) so noisy low-bandwidth monitors don't trigger false bounces or block recovery on a second high-bandwidth monitor. Manual recovery (`⌃⌥⌘R` / **Recover Display Now**) still bounces all external displays, including resolution fallback.
- **Persisted Auto-Recover toggle & richer `--check`:** The **Auto-Recover Stuck HDMI Wake** menu preference is now saved across restarts and cancels pending checks / aborts Step 2 if disabled mid-run. `--check` now prints each external display's mode, estimated pixel clock, auto-recovery eligibility, and live 5.5 s confirmation result.

### Fixed
- **Never lock the screen on manual recovery:** Clicking **Recover Display Now** or pressing `⌃⌥⌘R` now runs only Step 1 (mode bounce) and never escalates to `pmset displaysleepnow` (fixes [#1](https://github.com/jbelanger/hdmi-wake-guard/issues/1)).
- **Resolution fallback timing & restore reliability:** Resolution fallback now prefers standard `~60 Hz` over PAL `50 Hz` and avoids TV/interlaced/stretched timings. At restore time, the app re-queries fresh `CGDisplayMode` handles, verifies every bounced display returned to its original mode, retries stragglers individually (with `.forSession` re-commit after `CGDisplaySetDisplayMode`), and removes the global `CGRestorePermanentDisplayConfiguration()` call so other displays and tools like BetterDisplay are never reset (fixes [#1](https://github.com/jbelanger/hdmi-wake-guard/issues/1)).
- **Cross-340 MHz Tier 1 refresh-rate selection:** Refresh-rate bounce now picks a lower rate that crosses at or below 340 MHz (`~60 Hz` first, else highest PC rate `≥ 29 Hz`, preserving CEA-861 `4K @ 30 Hz` modes even when flagged as TV timing), and only bounces upward on `≤ 340 MHz` displays.
- **Scoped post-action checks & burst merging:** Ports are keyed by stable IOKit registry entry ID (with safe fallback if a service is recreated), post-recovery checks watch only the monitor(s) being recovered, back-to-back resync pairs within 1 s merge into a single burst, and a lone post-bounce burst gets 5.5 s to repeat before escalating to Step 2.
- **Concurrency & UI hardening:** Prevented overlapping manual recoveries (greying out **Recover Display Now** while active) and made file logging thread-safe.

---

## v1.1.2 — 2026-12-10

### Added
- **Resolution-bounce fallback for single-refresh-rate monitors:** Monitors that only expose one refresh rate at their current resolution (e.g., 60 Hz-only 1440p/4K displays) now fall back to a temporary lower hardware timing bounce (such as `1920×1080` or `1280×720`, orientation-aware for portrait displays) and restore the original mode after 2.5 s. Multi-refresh-rate monitors continue using refresh-rate bounce first so windows don't shift.
- **Better diagnostics & version visibility:** Added version to the menu-bar tooltip and startup log, display names + HiDPI pixel dimensions + `[refresh-rate]`/`[resolution]` strategy in mode-bounce logs, and `max=WxH` in `--check`.

### Fixed
- **Multi-monitor targeting:** Auto-recovery now handles **all** storming ports (not just the first), matches ports to displays via `NSScreen.localizedName` (including `"Name (1)"` twin suffixes) with a HiDPI-safe native resolution fallback, and manual recovery (`⌃⌥⌘R` / menu) always bounces all online external displays. Added per-display fallback restore if a combined CoreGraphics restore fails.
- **Upgrading over older `.app` versions:** Layered `NSRunningApplication` bundle-ID detection with the `flock` lockfile so launching a new copy while an older copy (such as `v1.1.0`) is running prompts to replace it cleanly instead of showing two menu-bar icons. Reopening the already-running `.app` pops open its menu bar dropdown.
- **Start at Login path guard:** Prompts to move the app to `/Applications` if enabled while running from `~/Downloads` as well as Gatekeeper App Translocation paths.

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
