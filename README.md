# hdmi-wake-guard

A lightweight, zero-dependency macOS menu-bar utility (pure Swift + native IOKit) that automatically detects and recovers from stuck external HDMI 2.0 wake black screens on Apple Silicon Macs—even while the Mac is locked in clamshell mode.

## What problem it solves

On Apple Silicon Macs driving a high-bandwidth HDMI 2.0 monitor (`> 340 MHz` pixel clock—e.g., 4K @ 60 Hz or 3840×1600 @ 60–85 Hz) through a Thunderbolt/USB-C dock or adapter with a DisplayPort-to-HDMI 2.0 protocol converter (such as Parade PS186 / LSPCON chips), display wake can intermittently stall on a black screen:

1. Apple DCP trains the DisplayPort link cleanly (`HBR3 × 4`) and keeps `HPD = High`, so macOS believes the display is on and healthy.
2. Downstream HDMI 2.0 high-rate (`> 340 MHz` scrambled / 1:40 TMDS clock ratio) resume misses its completion window and enters an infinite HPD short-pulse (`IRQ`) retry storm—pairs of IRQs ~11 ms apart repeating with exponential backoff capped at 5.0 s.
3. Because DisplayPort never drops, macOS never resets the output, leaving the panel black until you physically unplug the cable.

## How it works

`hdmi-wake-guard` listens for macOS display/system wakes and reads Apple DCP's hardware `EventLog` directly via native `IOKit` (`AppleDCPDPTXRemotePortUFP`—no polling, no Python, no Accessibility permissions required):

- **Zero interference on healthy wakes:** If no double-IRQ storm appears after wake, it does nothing.
- **Step 1 — Cross-340 MHz refresh-rate bounce (e.g., 85 Hz → 30 Hz → 85 Hz):** Temporarily switches the external display to its lowest refresh rate at identical resolution (`< 340 MHz`, turning HDMI 2.0 SCDC scrambling OFF) for 2.5 s, then restores the original mode (forcing a fresh SCDC scrambling ON / 1:40 clock commit). Works even on the lock screen and never moves or resizes windows.
- **Step 2 fallback — DisplayPort link cycle:** If double-IRQs are still firing after Step 1 (or if the monitor has no lower refresh rate), runs `pmset displaysleepnow` → 4.5 s → `caffeinate -u -t 5` to force a full DP link re-train.
- **Safety cap:** One pass per wake with a 90 s cooldown so it can never loop.

## Requirements

- Apple Silicon Mac (M1 / M2 / M3 / M4) running macOS
- Xcode Command Line Tools (`swiftc`) to build from source

## Build, Test & Install

```bash
make test      # Run StormDetector unit tests
make build     # Compile build/hdmi-wake-guard
make install   # Install binary + LaunchAgent (starts automatically at login)
```

To remove completely:

```bash
make uninstall
```

## Controls & CLI

- **Menu bar icon:** Toggle **Auto-Recover Stuck HDMI Wake**, trigger **Recover Display Now**, or **View Log** (`~/Library/Logs/hdmi-wake-guard.log`).
- **Global hotkey:** `⌃⌥⌘R` *(Control + Option + Command + R)* triggers manual recovery on demand.
- **CLI checks:**
  ```bash
  ./build/hdmi-wake-guard --check    # Inspect live DCP EventLog storm state (exit code 2 if storming)
  ./build/hdmi-wake-guard --bounce   # Run Step 1 refresh-rate bounce immediately
  ```
