# hdmi-wake-guard

**Automatically fixes external HDMI monitors that stay black when your Apple Silicon Mac wakes from sleep—no more unplugging cables or switching ports.**

If you use an Apple Silicon Mac (M1 / M2 / M3 / M4—especially a MacBook in closed-lid clamshell mode with a Thunderbolt or USB-C dock) and your external HDMI monitor randomly wakes up to a black screen even though your Mac is awake, `hdmi-wake-guard` fixes it automatically in the background.

![How hdmi-wake-guard fixes black screens automatically](docs/how-it-works.png)

- **Silent on normal wakes** — does nothing when your monitor wakes up normally (zero flicker, no constant background polling).
- **Works even on the lock screen** — recovers automatically before you unlock or touch a cable.
- **No moved windows (where supported)** — bounces refresh rate at your exact resolution first so windows stay put; automatically falls back to a quick resolution bounce on single-refresh-rate monitors.
- **Simple & transparent** — ~2,200 lines of plain Swift, zero third-party libraries, zero network access, and no special macOS Accessibility or Screen Recording permissions required ([security details](SECURITY.md)).

---

## Easy Install (No Coding Needed)

### Option 1 — Download the App (Easiest, No Terminal)
1. Download **`HDMI-Wake-Guard-*.zip`** from the **[Latest Release](https://github.com/jbelanger/hdmi-wake-guard/releases/latest)** *(signed with Apple Developer ID and notarized by Apple — no Gatekeeper warnings)*.
2. Unzip it, drag **HDMI Wake Guard.app** into your **Applications** folder, and double-click to open.
3. Click the small monitor icon in your top menu bar and check **Start at Login**.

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
- **Automatic mode (default):** Just use your Mac normally. Next time your HDMI monitor gets stuck black on wake, wait ~15 seconds and it should recover on its own.
- **Manual shortcut:** Press **`⌃⌥⌘R`** *(Control + Option + Command + R)*—or click **Recover Display Now** in the menu bar—to trigger a quick refresh-rate bounce anytime. It targets the stuck monitor if one is detected, otherwise every external monitor.
- **Optional recovery chime:** Click the menu bar icon and check **Sound on Recovery** (off by default) to hear a short chime whenever a recovery completes.
- **Start at Login:** Check **Start at Login** in the menu bar if you installed the `.app` *(the Terminal `make install` method starts at login automatically)*.
- **Pause anytime:** Click the menu bar icon and uncheck **Auto-Recover Stuck HDMI Wake**. The setting is remembered across restarts.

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
- You’re on an **Apple Silicon Mac** (`M1` / `M2` / `M3` / `M4`)
- You’re connected to a high-resolution **HDMI monitor** (e.g., 4K @ 60 Hz, 3840×1600 @ 60–85 Hz, 5120×1440 @ 60 Hz) through a **Thunderbolt or USB-C dock / adapter** (Plugable, CalDigit, Anker, OWC, Satechi, Dell, etc.)
- The monitor intermittently stays black on wake while your Mac is clearly awake (keyboard lights up, audio plays, or opening the laptop lid works)

Monitors running a lower-bandwidth mode (pixel clock at or below 340 MHz, e.g. 2560×1440 @ 60 Hz or 4K @ 30 Hz) don't use HDMI 2.0 scrambling, so they can't hit this bug and automatic recovery leaves them alone.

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
   If it prints `storm ACTIVE`, this tool directly targets your failure mode. It also prints each external display's estimated pixel clock: only displays above 340 MHz use HDMI 2.0 scrambling, which is what gets stuck.

</details>

---

## Tested Hardware & Compatibility

| Mac | Dock / Adapter | Bridge Chip (`BranchDeviceID`) | Monitor & Mode | Auto-Recovery Result |
|---|---|---|---|---|
| MacBook Pro 14" (M4 Pro) | Plugable TBT4-UD5 | Parade `186GA1` (PS186) | Dell Alienware AW3821DW (`3840×1600 @ 85 Hz` HDMI 2.0) | Verified — Step 1 (`85→30→85 Hz`) recovers even on lock screen |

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
`hdmi-wake-guard` listens for `screensDidWakeNotification` / `didWakeNotification` and reads `AppleDCPDPTXRemotePortUFP` directly via native `IOKit` at `+5.5 s` and `+9.5 s`:

**Detect, then confirm:** a port is a candidate when the 30 s after its most recent link-up show a double-IRQ pair at `≥ 4.0 s` or two or more pairs. Recovery starts only if that port emits **another** pair within the next 5.5 s: a stuck wake repeats every ≤ 5.01 s forever, while old history or a one-off burst doesn't. Displays whose current mode is at or below 340 MHz (estimated from resolution × refresh rate) are left alone, since they never use scrambling.

1. **Step 1 — Cross-340 MHz mode bounce (e.g., `85 Hz → 30 Hz → 85 Hz`, with resolution fallback):**
   - Temporarily switches the storming external display(s) to a lower refresh rate at **identical logical + pixel resolution**, preferring one whose pixel clock drops below `340 MHz` (turning HDMI 2.0 SCDC scrambling and 1:40 TMDS clock ratio **OFF**), for 2.5 s, then restores the original mode (forcing a fresh SCDC scrambling **ON** / 1:40 clock commit).
   - If a display exposes only one refresh rate at its current resolution, Step 1 automatically falls back to a lower standard CEA/VESA hardware timing (such as `1920×1080` or `1280×720`) for 2.5 s and restores the original mode.
   - Uses `CGCompleteDisplayConfiguration(..., .forSession)` so permanent display settings are never modified and **no windows move or resize** during refresh-rate bounces.
   - Works even on the lock screen without dropping DisplayPort.
   - Checks **only the ports being recovered** for the next 6 s. A single burst of double IRQs is usually the monitor resyncing to the restored mode, so the step only counts as failed if the bursts keep repeating (two or more, waiting another 5.5 s when there's just one).
2. **Step 2 fallback — DisplayPort link cycle:**
   - Only runs if the storm is still repeating after Step 1 (or if no alternate refresh rate or resolution is available), and Auto-Recover is still on.
   - Runs `pmset displaysleepnow` → 4.5 s → `caffeinate -u -t 1` to force a full `LaneCount = 0 → HBR3` link teardown and re-train.
3. **Safety cap:** Stops after one pass with a 90 s cooldown so it can never loop.

### Developer build, tests & CLI flags
```bash
make test                          # Run StormDetector + RecoveryEngine unit tests
make build                         # Compile build/hdmi-wake-guard
./build/hdmi-wake-guard --check    # Print displays + live DCP EventLog storm state (waits 5.5 s to confirm a storm; exit code 2 if active)
./build/hdmi-wake-guard --bounce   # Run Step 1 mode bounce (refresh rate or resolution fallback) immediately
```

### Scope & Limitations
- **Apple Silicon only for automatic detection:** Intel Macs do not have Apple DCP (`AppleDCPDPTXRemotePortUFP`), though manual `--bounce` / `⌃⌥⌘R` still works via CoreGraphics.
- **Targeted detector (zero false positives):** Only auto-triggers on the trained-DP + downstream double-IRQ storm signature. Monitors whose DisplayPort link fails to train (`LaneCount = 0`) or that drop HPD silently without IRQ retries won't auto-trigger (you can still press `⌃⌥⌘R` manually).
- **Single-refresh-rate monitors:** Monitors that only expose one refresh rate at their current resolution automatically use the Step 1 resolution-bounce fallback (e.g., `2560×1440 → 1920×1080 → 2560×1440`), which may briefly nudge windows on that screen while recovering. Manual recovery only uses this fallback on a display above 340 MHz or one with a detected storm.
- **Link must re-train on wake:** Detection anchors on the DisplayPort link coming up (`LaneCount > 0`). If a dock keeps the link up through display sleep, there is no fresh link-up to anchor on and auto-recovery won't trigger (press `⌃⌥⌘R`).

</details>

## License

MIT
