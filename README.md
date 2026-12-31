# hdmi-wake-guard

**Automatically fixes external HDMI monitors that stay black when your Apple Silicon Mac wakes from sleep—no more unplugging cables or switching ports.**

If you use an Apple Silicon Mac (M1 / M2 / M3 / M4 / M5—especially a MacBook in closed-lid clamshell mode with a Thunderbolt or USB-C dock) and your external HDMI monitor randomly wakes up to a black screen even though your Mac is awake, `hdmi-wake-guard` fixes it automatically in the background.

![How hdmi-wake-guard fixes black screens automatically](docs/how-it-works.png)

- **Silent on normal wakes** — does nothing when your monitor wakes up normally (zero flicker, no constant background polling).
- **Works even on the lock screen** — recovers automatically before you unlock or touch a cable.
- **No moved windows (where supported)** — bounces refresh rate at your exact resolution first so windows stay put; automatically falls back to a quick resolution bounce on single-refresh-rate monitors.
- **Simple & transparent** — ~2,400 lines of plain Swift, zero third-party libraries, zero network access, and no special macOS Accessibility or Screen Recording permissions required ([security details](SECURITY.md)).

---

## Easy Install (No Coding Needed)

### Option 1 — Download the App (Easiest, No Terminal)
1. Download **`HDMI-Wake-Guard-*.zip`** from the **[Latest Release](https://github.com/jbelanger/hdmi-wake-guard/releases/latest)** *(signed with Apple Developer ID and notarized by Apple — no Gatekeeper warnings)*.
2. Unzip it, drag **HDMI Wake Guard.app** into your **Applications** folder, and double-click to open.
3. Click the small monitor icon in your top menu bar and check **Start at Login**. *(If you use Fast User Switching between multiple macOS accounts, keep the app in **Applications** and enable **Start at Login** in each account.)*

*(Switching from an earlier Terminal install? Opening `HDMI Wake Guard.app` will offer to cleanly replace your older background LaunchAgent so you don't get two menu-bar icons.)*

### Option 2 — Build from Source in Terminal (3 Lines)
Prefer to audit and compile it yourself? It builds directly on your Mac in a few seconds with no downloaded binaries:

1. Press **Command (`⌘`) + Space**, type **`Terminal`**, and press **Return**.
2. Paste these 3 lines (one at a time, pressing Return after each):

```bash
git clone https://github.com/jbelanger/hdmi-wake-guard.git
cd hdmi-wake-guard
make install
```

> **First time using Terminal?** If macOS pops up a window asking to install **“Command Line Developer Tools”**, click **Install**, wait a few minutes for it to finish, and then paste line 1 again.

![3-step Terminal installation guide](docs/install-steps.png)

Once you see **`Installed and started com.hdmi-wake-guard.agent`**, you can close Terminal. A small monitor icon will appear in your top-right menu bar, and it will start automatically whenever you restart your Mac.

![Menu bar icon and dropdown preview](docs/menubar-preview.png)

### Quick Controls
- **Automatic mode (default):** Just use your Mac normally. Next time your HDMI monitor gets stuck black on wake, wait ~14–15 seconds (detection + 5.5 s repeat check + 2.5 s mode bounce) and it should recover on its own.
- **Manual shortcut:** Press **`⌃⌥⌘R`** *(Control + Option + Command + R)*—or click **Recover Display Now** in the menu bar—to bounce all external displays anytime without locking your screen *(macOS disables global shortcuts on the lock screen, where only automatic recovery runs)*.
- **Optional recovery chime:** Click the menu bar icon and check **Sound on Recovery** (off by default) to hear a short chime whenever a recovery completes.
- **Start at Login:** Check **Start at Login** in the menu bar if you installed the `.app` *(the Terminal `make install` method starts at login automatically)*.
- **Pause anytime:** Click the menu bar icon and uncheck **Auto-Recover Stuck HDMI Wake** *(remembered across restarts)*.

---

## How to Update or Uninstall

See [CHANGELOG.md](CHANGELOG.md) for what’s new.

**If you downloaded `HDMI Wake Guard.app`:**
- **Update:** Click the menu bar icon → **Quit HDMI Wake Guard**, download the latest `.zip` from [Releases](https://github.com/jbelanger/hdmi-wake-guard/releases/latest), replace **HDMI Wake Guard.app** in **Applications**, and open it again.
- **Uninstall:** Uncheck **Start at Login**, click **Quit HDMI Wake Guard**, and move **HDMI Wake Guard.app** to the Trash.

**If you installed from source via Terminal:**
- **Update:**
  ```bash
  cd ~/hdmi-wake-guard && git pull && make install
  ```
- **Uninstall:**
  ```bash
  cd ~/hdmi-wake-guard && make uninstall
  ```
  *(You can also delete the `hdmi-wake-guard` folder afterward if you no longer want the source files.)*

---

## Is This Right for My Setup?

This helps most if:
- You’re on an **Apple Silicon Mac** (`M1` / `M2` / `M3` / `M4` / `M5`)
- You’re connected to a high-resolution **HDMI monitor** (e.g., 4K @ 60 Hz, 3840×1600 @ 60–85 Hz, 5120×1440 @ 60 Hz) through a **Thunderbolt or USB-C dock / adapter** (Plugable, CalDigit, Anker, OWC, Satechi, Dell, etc.)
- The monitor intermittently stays black on wake while your Mac is clearly awake (keyboard lights up, audio plays, or opening the laptop lid works)

<details>
<summary><strong>Optional: Check if your Mac hits this exact bug before installing</strong></summary>

1. Check if your dock/adapter uses a DisplayPort-to-HDMI bridge chip (such as Parade `186GA1` / PS186):
   ```bash
   ioreg -lw0 -r -c DCPDPDeviceProxy | grep -E "BranchDeviceID|BranchIEEEOUI"
   ```
2. Next time your external monitor stays black on wake (before unplugging anything, e.g., after opening the MacBook lid or over SSH), build and run:
   ```bash
   make build
   ./build/hdmi-wake-guard --check
   ```
   If it prints `storm ACTIVE (still repeating)` (exit code 2), this tool directly targets your failure mode.

</details>

---

## Tested Hardware & Compatibility

| Mac | Dock / Adapter | Bridge Chip (`BranchDeviceID`) | Monitor & Mode | Auto-Recovery Result |
|---|---|---|---|---|
| MacBook Pro 14" (M4 Pro) | Plugable TBT4-UD5 | Parade `186GA1` (PS186) | Dell Alienware AW3821DW (`3840×1600 @ 85 Hz` HDMI 2.0) | Verified — Step 1 (`85→30→85 Hz`) recovers even on lock screen |
| MacBook Pro (M5 Pro) | Dell WD19TB | Active DP→HDMI / USB-C→HDMI | LG UltraGear (`2560×1440 @ 120 Hz`) + LG 27GL850 (`2560×1440 @ 60 Hz`) | Verified — Step 1 (`120→60→120 Hz`) auto-recovers UltraGear; 27GL850 skipped on auto (`≤340 MHz`), bounces cleanly via `⌃⌥⌘R` |

**Using a different dock, adapter, or monitor?** Open a **[Compatibility Report](https://github.com/jbelanger/hdmi-wake-guard/issues/new?template=compatibility-report.md)** with your dock/monitor and `--check` output to help expand this table!

---

## Under the Hood (Technical Details)

<details>
<summary><strong>Click to expand: Root-cause hardware logs, recovery architecture & CLI flags</strong></summary>

### Why this happens
On Apple Silicon Macs driving a high-bandwidth HDMI 2.0 mode (`> 340 MHz` pixel clock, requiring HDMI 2.0 SCDC scrambling and 1:40 TMDS clock ratio) through a DisplayPort-to-HDMI 2.0 protocol converter (such as Parade PS186/PS196, Realtek RTD2172, or MegaChips MCDP2900):

1. Apple DCP trains the DisplayPort tunnel cleanly (`HBR3 × 4`) and keeps `HPD = High`, so macOS believes the display is on and healthy.
2. Downstream HDMI 2.0 resume misses its completion window and enters an infinite HPD short-pulse (`IRQ`) retry storm—**pairs of IRQs ~11 ms apart** repeating with exponential backoff capped at **5.01 s**.
3. Because DisplayPort never drops (`LaneCount` stays active), macOS never resets the output (even opening the lid logs `hw_reconfig_required: 0, modeset_required: 0`).

### Observed DCP Hardware `EventLog` Signature
Captured directly from `AppleDCPDPTXRemotePortUFP` (`M4 Pro` + `Plugable TBT4-UD5` / Parade `186GA1` + `Dell AW3821DW` at `3840×1600 @ 85 Hz`):

| Milestone after `LaneCount = 4` | Healthy wake (11/11) | Stuck black-screen wake | After Step 1 (`85 → 30 → 85 Hz`) |
|---|---|---|---|
| **1st `IRQ`** | `+1.28 s` (single) | `+1.28 s` (single) | `+1.98 s` (single) |
| **2nd `IRQ` (completion)** | `+3.21–3.29 s` (single → done) | *Never arrives* | `+4.72 s` (single → done) |
| **Retry storm (double `IRQ`, ~11 ms apart)** | None | `+4.73s`, `+8.24s`, `+11.84s`, `+15.65s`, `+19.86s`, then **every `5.01 s` indefinitely** | None — storm stops, video returns |

### Two-step recovery pipeline
`hdmi-wake-guard` listens for `screensDidWakeNotification` / `didWakeNotification`, reads `AppleDCPDPTXRemotePortUFP` directly via native `IOKit` at `+5.5 s` and `+9.5 s` (ignoring stale pairs older than 30 s and skipping displays running at or below the 340 MHz HDMI 2.0 scrambling threshold), and waits **5.5 s** to confirm the storm is still repeating before acting:

1. **Step 1 — Cross-340 MHz mode bounce (e.g., `85 Hz → 30 Hz → 85 Hz`, with resolution fallback):**
   - Temporarily switches the storming external display(s) to a lower refresh rate at **identical logical + pixel resolution** that drops the estimated pixel clock at or below **340 MHz** (turning HDMI 2.0 SCDC scrambling and 1:40 TMDS clock ratio **OFF** — preferring standard `~60 Hz`, else the highest PC rate `≥ 29 Hz` that crosses 340 MHz) for 2.5 s, then restores the original mode (forcing a fresh SCDC scrambling **ON** / 1:40 clock commit).
   - If a display exposes no usable lower refresh rate at its current resolution, Step 1 falls back to a standard progressive CEA/VESA lower hardware timing (such as `1920×1080 @ 60 Hz` or `1280×720 @ 60 Hz`, avoiding PAL `50 Hz` and TV/interlaced modes) for 2.5 s and verifies the original mode restores cleanly.
   - Uses `CGCompleteDisplayConfiguration(..., .forSession)` so permanent display settings are never modified and **no windows move or resize** during refresh-rate bounces.
   - Works even on the lock screen without dropping DisplayPort. Manual recovery (`⌃⌥⌘R` / menu) bounces all external displays via Step 1 only and never escalates to Step 2.
2. **Step 2 fallback (auto-recovery only) — DisplayPort link cycle:**
   - Only runs if repeating double-IRQ bursts continue on the recovered port(s) after Step 1 (merging resync pairs within 1 s and giving a lone burst 5.5 s to repeat), or if Step 1 couldn't bounce an eligible port. Aborts cleanly if Auto-Recover is turned off mid-run.
   - Runs `pmset displaysleepnow` → 4.5 s → `caffeinate -u -t 1` to force a full `LaneCount = 0 → HBR3` link teardown and re-train.
3. **Safety cap:** Stops after one pass with a 90 s cooldown so it can never loop.

### Developer build, tests & CLI flags
```bash
make test                          # Run StormDetector + RecoveryEngine unit tests
make build                         # Compile build/hdmi-wake-guard
./build/hdmi-wake-guard --check    # Print display clocks, live DCP EventLog state, and 5.5s confirmation (exit code 2 if storm active)
./build/hdmi-wake-guard --bounce   # Run Step 1 mode bounce (refresh rate or resolution fallback) immediately
```

### Scope & Limitations
- **Apple Silicon only for automatic detection:** Intel Macs do not have Apple DCP (`AppleDCPDPTXRemotePortUFP`), though manual `--bounce` / `⌃⌥⌘R` still works via CoreGraphics.
- **Targeted detector (zero false positives):** Only auto-triggers on the trained-DP + downstream double-IRQ storm signature. Monitors whose DisplayPort link fails to train (`LaneCount = 0`) or that drop HPD silently without IRQ retries won't auto-trigger (you can still press `⌃⌥⌘R` manually).
- **Single-refresh-rate monitors:** Monitors that only expose one refresh rate at their current resolution automatically use the Step 1 resolution-bounce fallback (e.g., `2560×1440 → 1920×1080 → 2560×1440`), which may briefly nudge windows on that screen while recovering.
- **Lock screen & Fast User Switching (multiple macOS accounts):**
  - **Lock screen (same user):** Automatic recovery works while your account is locked—your active session stays on-console, receives wake notifications, and bounces the display before you unlock. *(macOS disables global keyboard shortcuts on the lock screen, so `⌃⌥⌘R` only works after unlocking.)*
  - **Fast User Switching:** macOS only delivers display wake events and display-mode control to whichever user account is currently on screen. Put `HDMI Wake Guard.app` in `/Applications/` and enable **Start at Login** in each account you switch between. *(On a fresh reboot before any user logs in, menu-bar apps aren’t running yet.)*

</details>

## License

MIT
