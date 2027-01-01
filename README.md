# mac-edid-override

Unlock high refresh rates (100Hz/110Hz) on external displays connected to Apple Silicon Macs by injecting a custom EDID at runtime. No paid software needed.

## The Problem

Some external monitors support refresh rates above 60Hz, but macOS on Apple Silicon doesn't offer those options in System Settings. This is because the monitor's factory EDID doesn't include the right timing parameters for macOS to recognize the higher refresh rates.

Tools like [BetterDisplay](https://github.com/waydabber/BetterDisplay) Pro can fix this, but the high-refresh feature requires a $18 paid license.

This tool does the same thing for free.

## Tested On

| Monitor | Mac | macOS | Result |
|---------|-----|-------|--------|
| Dell U4025QW (5120x2160 ultrawide) | MacBook Pro M1 Max | 26 (Tahoe) | 110Hz at native 5120x2160 (up from 60Hz) |
| Dell U4025QW (5120x2160 ultrawide) | MacBook Pro M1 Pro | 27.2.1 | 100Hz at 3840x1620 scaled (up from 60Hz) |

> **Note:** This has only been tested on the above configurations. It may work on other Apple Silicon Macs and external displays, but your mileage may vary. The included EDIDs are specifically tuned for the Dell U4025QW. See [Using with Other Monitors](#using-with-other-monitors) below.

## Requirements

- Apple Silicon Mac (M1/M2/M3/M4 series)
- macOS 15 or later
- Xcode Command Line Tools (`xcode-select --install`)
- External display connected via Thunderbolt/USB-C

## Quick Start

### 1. Clone this repo

```bash
git clone https://github.com/YOUR_USERNAME/mac-edid-override.git
cd mac-edid-override
```

### 2. Run the installer

Run it without arguments to build the tool and list your connected monitors with their IDs:

```bash
./install.sh
```

Then pass the monitor ID and the EDID file to use for it. For the Dell U4025QW (5120x2160 with 110Hz support):

```bash
./install.sh 10AC0843 edids/dell-u4025qw.bin
```

To support several monitors, pass more pairs:

```bash
./install.sh 10AC0843 edids/dell-u4025qw.bin <MONITOR_ID> /path/to/other_edid.bin
```

Each EDID is only applied to the monitor model with that ID. See [Monitor IDs](#monitor-ids) below.

> **Note:** Tested with a U4025QW and an MSI MEG 342C OLED connected together, where only the U4025QW had a custom EDID. Custom EDIDs on two monitors at once have only been tested with simulated displays. Two identical monitors get the same EDID, including the serial number, so macOS may mix them up.

**Upgrading from a version that used a single `edid.bin`:** run `./install.sh` without arguments. It clears the old override and moves `edid.bin` to its monitor ID.

The EDID override will auto-apply on every login, on reconnect and after sleep/wake.

> **Note:** Your screen will briefly flicker after install, on each login, and after waking from sleep — this is normal. The display is rebuilding its mode table with the new refresh rate timings.

### 3. Select your refresh rate

Open **System Settings > Displays** and select **110 Hertz** (or 100 Hertz) from the refresh rate dropdown. macOS will remember this choice across reboots.

### 4. Verify

Or run the diagnostic tool:

```bash
~/.config/edid-override/edid_check
```

You should see output like:
```
Display 1 (ID=5) EXTERNAL: 600 modes, curMode=473
  Current: 5120x2160 @110.0Hz
  Refresh rates: 24 25 30 50 60 70 75 100 110 Hz
```

## Available EDIDs

| File | Resolution | Refresh Rates | Notes |
|------|-----------|---------------|-------|
| `edids/dell-u4025qw.bin` | 5120x2160 (native) | 30/60/100/110 Hz | Recommended. Full resolution with highest refresh rates. |
| `edids/dell-u4025qw-3840x1620.bin` | 5120x2160 + 3840x1620 | 30/60/100/110 Hz | Adds 3840x1620 timing descriptors for the scaled mode. |

### A Note on 3840x1620 Scaled Mode

Many users prefer the 3840x1620 "Default" scaling option for better UI sizing on the U4025QW. With the EDID override, this scaled mode gets **100Hz** (up from 60Hz).

**110Hz is not available at 3840x1620** — this is a macOS limitation, not a hardware one. When you select 3840x1620 in Display settings, macOS still drives the panel at 5120x2160 internally and applies UI scaling. macOS restricts the refresh rate options available for scaled modes, capping at 100Hz regardless of what the EDID advertises.

Your options:
- **3840x1620 @ 100Hz** — best balance of UI scaling and refresh rate
- **5120x2160 @ 110Hz** — maximum refresh rate at native resolution (labelled "More Space" in Display settings)
- **BetterDisplay** — can create a real 3840x1620 output mode (not scaled) which may allow 110Hz

## Monitor IDs

A monitor ID is bytes 8-11 of the monitor's EDID in hex: the manufacturer and product code. The Dell U4025QW is `10AC0843`.

```bash
# ID of an EDID file
./edid_override --id /path/to/edid.bin

# ID, name, current mode and override status of each connected monitor (built by ./install.sh)
./edid_override --status
```

Installed EDIDs are stored by monitor ID:

```
~/.config/edid-override/edids/
├── 10AC0843.bin
└── <MONITOR_ID>.bin
```

- **Add or replace one:** run `./install.sh <MONITOR_ID> <EDID_FILE>` again. The others are kept
- **Remove one:** delete its file, then replug the monitor
- **Update the tool only:** run `./install.sh` with no arguments once an EDID is installed

The installer refuses a corrupt EDID file, or one whose own ID doesn't match the ID you pass. Some monitors report a different ID on each input (HDMI, DisplayPort), and each one needs its own EDID file.

## How It Works

1. The tool calls `IOAVServiceSetVirtualEDIDMode`, a private IOKit API, to inject a modified EDID (Extended Display Identification Data) into the display pipeline
2. The DCP (Display Coprocessor) on Apple Silicon reads the new EDID and rebuilds the display mode table with the additional refresh rate timings
3. macOS sees the new modes and makes them available in System Settings
4. A background daemon runs via LaunchAgent — it injects the EDID at login, watches for display changes (sleep/wake, plug/unplug) via `CGDisplayRegisterReconfigurationCallback`, and also checks every 5 seconds as a safety net. If a display doesn't take its EDID after 3 attempts, the daemon waits 10 minutes before the next one, to avoid constant flickering. Unplugging the display or waking the Mac ends the wait

The modified EDID adds DisplayID Type I Detailed Timing descriptors for 100Hz and 110Hz with timing parameters that the M1 Max GPU can drive (pixel clock under ~1.33 GHz).

## Commands

```bash
# Check current display status
~/.config/edid-override/edid_check

# Apply the installed EDIDs and re-enable the daemon if needed
~/.config/edid-override/edid_override

# Apply a specific EDID file once, to the monitor model it was made for
~/.config/edid-override/edid_override /path/to/custom_edid.bin

# Stop daemon and clear the EDID override on all external displays, also if another tool set it (revert to factory)
~/.config/edid-override/edid_override --reset

# Explicitly re-enable daemon and apply the installed EDIDs (alias for the no-arg command)
~/.config/edid-override/edid_override --enable

# Show the ID, name, current mode and override status of each external display
~/.config/edid-override/edid_override --status

# Save the EDID of each external display to edids/private/ (run from the repo, git ignores that folder)
# Run --reset first if an older version or another tool may have set an override
./edid_override --dump

# Create a custom EDID with extra modes
./edid_override --add-modes edids/private/my-monitor-edid-dump.bin 5120x2160@100 5120x2160@110

# Show all commands
./edid_override --help
```

## Uninstall

```bash
./uninstall.sh
```

This removes the LaunchAgent, clears the EDID override, and deletes the installed files. You may need to restart or replug your display cable for the factory EDID to take effect.

## Troubleshooting

**"No connected display matches"**
- Run `~/.config/edid-override/edid_override --status` to see the ID of each connected monitor, and check that an EDID is installed for it

**"No external display found"**
- Make sure your external monitor is connected and recognized by macOS (it should appear in System Settings > Displays, even at 60Hz)

**EDID injects successfully but refresh rate doesn't change**
- Open System Settings > Displays and manually select the higher refresh rate
- If no new refresh rates appear, the EDID timings may not be compatible with your GPU. Check `edid_check` output for mode count — it should jump from ~396 to ~600 modes

**Display goes black or looks wrong**
- Run `~/.config/edid-override/edid_override --reset` to stop the daemon and clear the override
- Replugging the cable alone is not enough while the daemon runs, because it applies the EDID again
- The daemon starts again at the next login. Run `./uninstall.sh` to remove it for good
- To re-enable later: `~/.config/edid-override/edid_override`

**Screen flickers on login or after waking from sleep**
- This is normal. The EDID injection causes the display to rebuild its mode table, which triggers a brief flicker. It only lasts a second or two. The daemon automatically re-injects the EDID after sleep/wake.

**Display is at 60Hz after reboot instead of 110Hz**
- Open System Settings > Displays and select 110Hz. macOS should remember this choice for future reboots.

**Doesn't work after reboot or sleep**
- Check that the daemon is running: `ps aux | grep edid_override`
- Check that the LaunchAgent is loaded: `launchctl list | grep edid`
- Check the log: `cat /tmp/edid-override.log`
- Try reinstalling: `./install.sh` (keeps your installed EDIDs)

## Using with Other Monitors

The included EDIDs in `edids/` are specific to the Dell U4025QW. For other monitors, you'll need a custom EDID with appropriate timing parameters for your display's native resolution and desired refresh rate.

To create a custom EDID:

1. Dump your monitor's current EDID to `edids/private/`:
   ```bash
   # Build the tool, then dump
   ./install.sh
   ./edid_override --dump
   ```

2. Create a copy with the modes you want, using your monitor's native resolution:
   ```bash
   ./edid_override --add-modes edids/private/my-monitor-edid-dump.bin 5120x2160@100 5120x2160@110
   ```
   This adds standard reduced-blanking (CVT-RB) timings, like the included Dell EDIDs. It warns you if a mode is over the limit of your Mac or your monitor. The number of modes is limited by the free space in the EDID: two for the U4025QW, up to five for others. For anything else, use a tool like [AW EDID Editor](https://www.analogway.com/apac/products/software-tools/aw-edid-editor/)

3. Install it with its [monitor ID](#monitor-ids):
   ```bash
   ./install.sh <MONITOR_ID> /path/to/your/custom_edid.bin
   ```

## Tests

```bash
./tests/run.sh
```

The tests use simulated displays and a temporary home folder, so they don't change your displays or your installation.

## How This Was Built

This project was reverse-engineered from BetterDisplay's approach by:
1. Discovering the private `IOAVServiceSetVirtualEDIDMode(IOAVServiceRef, uint32_t mode, CFDataRef edid)` API
2. Capturing BetterDisplay's working EDID while running at 110Hz
3. Determining that EDID injection alone triggers the DCP to rebuild the display mode table
4. Finding that macOS remembers the refresh rate preference, so only injection is needed (no explicit mode switch)
5. Adding a daemon mode with `CGDisplayRegisterReconfigurationCallback` to automatically re-inject after sleep/wake

## License

MIT
