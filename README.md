# hdmi-wake-guard

A tiny, zero-dependency macOS menu-bar utility (**~770 lines of auditable pure Swift + native IOKit**) that automatically detects and recovers from stuck external HDMI 2.0 wake black screens on Apple Silicon Macs—even while the Mac is locked in clamshell mode.

- **Zero third-party dependencies** — builds locally from source in ~2 seconds with `swiftc`
- **Zero Accessibility or Input Monitoring permissions** — uses native `IOKit`, `CoreGraphics`, and Carbon `RegisterEventHotKey`
- **Zero interference on healthy wakes** — event-driven on macOS wake notifications (no polling loop, no disk writes, no flicker unless an actual hardware retry storm is detected)
- **Works on the lock screen** — recovers automatically before you even unlock or touch a cable

---

## The Root Cause (What It Detects)

On Apple Silicon Macs driving a high-bandwidth HDMI 2.0 monitor (`> 340 MHz` pixel clock—e.g., `4K @ 60 Hz`, `3840×1600 @ 60–85 Hz`, `5120×1440 @ 60 Hz`) through a Thunderbolt/USB-C dock or active adapter with a DisplayPort-to-HDMI 2.0 protocol converter (such as **Parade PS186/PS196**, Realtek, or MegaChips LSPCON chips), wake from display sleep can intermittently stall on a black screen:

1. Apple DCP trains the DisplayPort tunnel cleanly (`HBR3 × 4`) and keeps `HPD = High`, so macOS believes the monitor is awake and healthy.
2. Downstream HDMI 2.0 high-rate (`> 340 MHz` scrambled / 1:40 TMDS clock ratio) resume misses its completion window and enters an infinite HPD short-pulse (`IRQ`) retry storm—**pairs of IRQs ~11 ms apart** repeating with exponential backoff capped at **5.01 s**.
3. Because DisplayPort never drops (`LaneCount` stays active), macOS never resets the output—even opening the MacBook lid often logs `hw_reconfig_required: 0, modeset_required: 0`—leaving the screen black until you physically unplug the cable.

### Observed DCP Hardware `EventLog` Signature

Captured directly from `AppleDCPDPTXRemotePortUFP` on macOS (M4 Pro + Plugable TBT4-UD5 / Parade `186GA1` + Dell Alienware AW3821DW at `3840×1600 @ 85 Hz`):

| Milestone after `LaneCount = 4` | Healthy wake (11/11) | Stuck black-screen wake | After Step 1 (`85 → 30 → 85 Hz`) |
|---|---|---|---|
| **1st `IRQ`** | `+1.28 s` (single) | `+1.28 s` (single) | `+1.98 s` (single) |
| **2nd `IRQ` (completion)** | `+3.21–3.29 s` (single → done) | *Never arrives* | `+4.72 s` (single → done) |
| **Retry storm (double `IRQ`, ~11 ms apart)** | None | `+4.73s`, `+8.24s`, `+11.84s`, `+15.65s`, `+19.86s`, then **every `5.01 s` indefinitely** | None — storm stops, video returns |

---

## How Recovery Works

`hdmi-wake-guard` listens for `screensDidWakeNotification` / `didWakeNotification` and inspects Apple DCP's hardware `EventLog` directly via native `IOKit` (`AppleDCPDPTXRemotePortUFP`) at `+5.5 s` and `+9.5 s`:

1. **Step 1 — Cross-340 MHz refresh-rate bounce (e.g., `85 Hz → 30 Hz → 85 Hz`):**
   - Temporarily switches the storming external display to its lowest refresh rate at **identical logical + pixel resolution** (`< 340 MHz` pixel clock, turning HDMI 2.0 SCDC scrambling and 1:40 TMDS clock ratio **OFF**) for 2.5 s, then restores the original mode (forcing a fresh SCDC scrambling **ON** / 1:40 clock commit).
   - Uses `CGCompleteDisplayConfiguration(..., .forSession)` so permanent display settings are never modified and **no windows move or resize**.
   - Works even while the Mac is locked in clamshell mode—without dropping or re-training the DisplayPort link.
2. **Step 2 fallback — DisplayPort link cycle:**
   - Only runs if new double-IRQ pairs are still firing 6 s after Step 1 (or if the monitor has no alternate refresh rate at native resolution).
   - Runs `pmset displaysleepnow` → 4.5 s → `caffeinate -u -t 5` to force a full `LaneCount = 0 → HBR3` link teardown and re-train.
3. **Safety cap:** Stops after one pass with a 90 s cooldown so it can never loop.

---

## Check If You Have This Exact Bug

1. **Check if your dock/adapter uses a DP-to-HDMI bridge chip** (e.g., Parade `186GA1`):
   ```bash
   ioreg -lw0 -r -c DCPDPDeviceProxy | grep -E "BranchDeviceID|BranchIEEEOUI"
   ```
2. **After a black-screen wake** (before unplugging, e.g., over SSH or after opening the lid while the external monitor is still black), build and run:
   ```bash
   make build
   ./build/hdmi-wake-guard --check
   ```
   If you see `storm=true` (`late_double_irq_pair` / `multi_double_irq_pairs`), this tool directly targets your failure mode.

---

## Requirements

- Apple Silicon Mac (`M1` / `M2` / `M3` / `M4`) running macOS
- Xcode Command Line Tools (`xcode-select --install`) to compile locally

---

## Build, Test & Install

```bash
git clone https://github.com/jbelanger/hdmi-wake-guard.git
cd hdmi-wake-guard

make test      # Run StormDetector unit tests
make build     # Compile build/hdmi-wake-guard
make install   # Install to ~/Library/Application Support/hdmi-wake-guard + LaunchAgent
```

To unload and remove completely:

```bash
make uninstall
```

---

## Controls & CLI

- **Menu bar icon (`display`):**
  - Toggle **Auto-Recover Stuck HDMI Wake** (on by default)
  - **Recover Display Now (`⌃⌥⌘R`)** — run manual recovery on demand
  - **View Log** — opens `~/Library/Logs/hdmi-wake-guard.log` (auto-trimmed at 256 KB)
- **Global hotkey:** `⌃⌥⌘R` *(Control + Option + Command + R)*
- **CLI flags:**
  ```bash
  ./build/hdmi-wake-guard --check    # Print DCP EventLog storm state (exit code 2 if storming)
  ./build/hdmi-wake-guard --bounce   # Run Step 1 refresh-rate bounce immediately
  ```

---

## Tested Hardware & Compatibility

| Mac | Dock / Adapter | Bridge Chip (`BranchDeviceID`) | Monitor & Mode | Auto-Recovery Result |
|---|---|---|---|---|
| MacBook Pro 14" (M4 Pro) | Plugable TBT4-UD5 | Parade `186GA1` (PS186) | Dell Alienware AW3821DW (`3840×1600 @ 85 Hz` HDMI 2.0) | Verified — Step 1 (`85→30→85 Hz`) recovers even on lock screen |

**Using a different dock, converter chip, or monitor?** Open a **Compatibility Report** issue with your `BranchDeviceID`, monitor model/mode, and `--check` output to help expand this table.

---

## Scope & Limitations

- **Apple Silicon only for automatic detection:** Intel Macs do not have Apple DCP (`AppleDCPDPTXRemotePortUFP`), though manual `--bounce` / `⌃⌥⌘R` still works via CoreGraphics.
- **Targeted detector (zero false positives):** Only auto-triggers on the trained-DP + downstream double-IRQ storm signature. Monitors whose DisplayPort link fails to train (`LaneCount = 0`) or that drop HPD silently without IRQ retries won't auto-trigger (you can still press `⌃⌥⌘R` manually).
- **Single-refresh-rate monitors:** If a monitor exposes only one refresh rate at native resolution, Step 1 is skipped and recovery automatically falls back to Step 2 (`pmset` DP link cycle).

## License

MIT
