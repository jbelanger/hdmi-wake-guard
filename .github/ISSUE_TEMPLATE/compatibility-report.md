---
name: Compatibility Report
about: Share whether hdmi-wake-guard detected and recovered your dock + monitor setup
title: "[Compat] <Dock / Adapter> + <Monitor>"
labels: compatibility
---

### Hardware Setup
- **Mac model & chip:** (e.g., MacBook Pro 14" M3 Pro)
- **macOS version:** (e.g., macOS 15.x / 26.x)
- **Dock / USB-C-to-HDMI adapter:** (e.g., CalDigit TS4, Plugable TBT4-UD5, Anker)
- **Monitor & resolution/refresh rate:** (e.g., 3840×2160 @ 60 Hz over HDMI 2.0)

### Bridge Chip Info
Run `ioreg -lw0 -r -c DCPDPDeviceProxy | grep -E "BranchDeviceID|BranchIEEEOUI"` and paste the output:
```text

```

### `--check` Output / Log Snippet
Paste `./build/hdmi-wake-guard --check` or relevant lines from `~/Library/Logs/hdmi-wake-guard.log`:
```text

```

### Outcome
- [ ] Auto-detected storm and recovered via Step 1 (mode bounce)
- [ ] Auto-detected storm and recovered via Step 2 (DP sleep/wake)
- [ ] Detected storm, but recovery did not restore picture
- [ ] Did not detect storm on black-screen wake
