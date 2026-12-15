<p align="center">
  <img src="docs/images/icon.png" width="128" alt="Menubar DDC Control icon: two circular arrows around two meshing gears">
</p>

# Menubar DDC Control

Control the hardware settings of ASUS monitors, the CORSAIR XENEON EDGE and other compatible DDC/CI displays from the macOS menu bar or CLI. On supported ASUS ProArt models you can also navigate the monitor’s on-screen menu with the keyboard.

Multiple ProArt monitors were tested over Thunderbolt and HDMI, including the PA27USD and PA32QCV. Available controls depend on the model, firmware and connection. Compatibility across all ASUS monitors is not guaranteed.

<p align="center">
  <img src="docs/images/popover.png" width="700" alt="The menu bar popover in Rosé Pine Moon (dark mode) and Rosé Pine Dawn (light mode): monitor brightness, contrast, colour preset and white point, with GPU adjustments collapsed">
</p>

> Not affiliated with or endorsed by CORSAIR. XENEON is a trademark of CORSAIR MEMORY, Inc.

## ASUS ProArt monitors

Select **PA27USD** or **PA32QCV** in the menu bar or in **Settings → Displays**. The arrow beside the display selector lists the currently connected monitors again and opens a fresh connection to the selection.

Choose **Show OSD Remote…**, then **Open Menu**. Arrow keys navigate (hold one to repeat it), Return selects, Esc goes back one level and **X** exits the OSD. The remote window must be active for these keys. **Global open shortcut** lets you record a different shortcut. The remote shows both the last request and whether the monitor answered a settings query. The physical menu is the confirmation for an OSD key.

If a monitor's menu freezes, switch the monitor off and on at its power switch and click Refresh. Avoid running other DDC software, such as ASUS DisplayWidget Center, at the same time: it does not know when this app is using the connection. The messages leading up to a freeze can be saved with:

```sh
log show --last 1h --info --predicate 'subsystem == "com.ip2k.DDCKit"' > ddc-log.txt
```

**ProArt monitor settings** uses the selected panel’s advertised controls and ranges. Picture controls include the ProArt preset, gamma, white balance, input and available PIP/PBP settings. Some vendor-specific values use numeric labels. Modes can restrict which controls answer or accept writes.

Under **ProArt backup and restore**, choose **Read All DDC Values** and then **Save as JSON…**. The file records replies and unanswered controls. **Load JSON and Write Back…** applies the known settings for the same monitor model and verifies them. A backup captures the current mode. Calibration LUTs, firmware, settings confined to a different preset and OSD-only actions are outside that file.

On the PA27USD, **Settings → Displays → Information** shows the installed scaler firmware. The bundled CLI also reads it with `ddc-control --display PA27USD firmware`. For MCM103, ASUS supplies a Windows updater for both the calibration controller and scaler. Save a settings backup before following the ASUS reset and update procedure. [ASUS update guide](https://dlcdnets.asus.com/pub/ASUS/LCD%20Monitors/PA27USD/PA27USD_FW_OneKey_Update_SOP.pdf?model=PA27USD)

## Features

**Your monitor's real settings, first.** By default the app changes only the monitor's own
settings, over DDC/CI, exactly as its buttons or vendor software would.

- Brightness, contrast and sharpness, using the ranges the monitor reports.
- Colour presets, and a **White point** menu of the monitor's built-in white points. The
  Xeneon Edge has only four, at 5000, 6500, 7500 and 9300 K, and the app says so.
- Menu language, and the monitor's own restore commands.
- Controls are built from the monitor's capabilities string, so you only see what your monitor
  supports. A monitor that silently ignores a setting gets that control greyed out with an
  explanation, instead of a slider that does nothing.

**Optional GPU adjustments, off until you ask.** Tick **Adjust colours using GPU** for what the
hardware can't do: a fine white point from 3000 to 9300 K in 10 K steps with D50/D65/D75/D93
marks; a green ↔ magenta **Tint** that moves white across the blackbody curve (Lightroom's units,
−3000 × Duv) and drives the red/green/blue sliders; gamma; red/green/blue balance; and dimming below
the backlight's minimum. They're applied
on top of your colour profile's calibration, and unticking the box switches them off at once.

<p align="center">
  <img src="docs/images/popover-gpu.png" width="340" alt="The popover with Adjust colours using GPU ticked, showing the fine white point with D50, D65, D75 and D93 marks, the green–magenta tint, gamma and RGB balance">
</p>

**Back up and restore settings.**
- When the app starts, it reads every monitor's settings, without changing anything, before it
  allows a single write.
- **Restore Previous Values** reapplies the captured monitor settings, colour profile
  and GPU adjustments. It then reads each value back and names any the monitor refused.
- **Reset Values to Factory Defaults** asks for a second click first.
- A copy of each monitor's settings from the first time the app saw it is kept too.
- On the Xeneon Edge, returning to the User 1 preset automatically restores its factory
  calibration if another preset wiped it.

**Colour profiles.** Assign any installed ICC profile per display, import `.icc`/`.icm` files
(such as ones made with a colorimeter), or revert to the factory profile. This is the same setting
as System Settings → Displays.

<p align="center">
  <img src="docs/images/settings-monitor.png" width="720" alt="Settings: monitor picture and colour sections, with the Xeneon Edge's four built-in white points and read-only factory gains">
</p>

<p align="center">
  <img src="docs/images/settings-icc-gpu.png" width="720" alt="Settings: ICC colour profile picker, and the GPU adjustments section">
</p>

**Rosé Pine, light and dark.** The whole app uses [Rosé Pine](https://rosepinetheme.com): Moon
when macOS is in dark mode, Dawn in light mode, switching with the system. Secondary text is
tuned slightly so every caption meets the 4.5:1 contrast guideline in both variants.

**Snapshots.** Save a display's whole setup under a name, such as "Evening" or "Photo editing",
and apply it from the menu bar.

**Debug tools** (in Settings):
- **Read All DDC Values** lists every code the monitor advertises, with its value and range.
- **Save as JSON** saves that list.
- **Load JSON and Write Back** puts the settings from a saved file back. It only accepts files
  from the same monitor model, and checks every value afterwards.

<p align="center">
  <img src="docs/images/settings-restore-debug.png" width="720" alt="Settings: Restore buttons, and the Debug table of every DDC/CI value the Xeneon Edge reports">
</p>

**Updates.** A weekly check for new releases on GitHub, on by default, which you can switch off
in Settings. It tells you when there's a new version and never installs anything by itself.
**About** shows exactly which build you have: version, commit and build date.

<p align="center">
  <img src="docs/images/settings-general.png" width="720" alt="Settings → General: open at login, update checking, and About with version, commit and build date">
</p>

**`ddc-control` command-line tool**, bundled with the app:

```sh
ddc-control list                    # displays, and whether they answer DDC/CI
ddc-control get brightness
ddc-control set brightness 40
ddc-control caps                    # the monitor's capabilities string, parsed
ddc-control dump edge.json          # every value, as JSON (read-only)
ddc-control load edge.json          # write a saved file back, verified
ddc-control profile                 # the display's ICC profile
```

`--display <name>` picks a display; the default is the Xeneon Edge, else the first external one.

## Install

Apple Silicon, macOS 14 or later.

**Homebrew:**

```sh
brew tap ip2k/menubar-ddc-control https://github.com/ip2k/menubar-ddc-control
brew trust ip2k/menubar-ddc-control
brew install --cask menubar-ddc-control
```

Homebrew only loads casks from third-party taps you have trusted, which is what `brew trust` does
for this one. This also puts `ddc-control` on your `PATH`. Update with `brew upgrade --cask menubar-ddc-control`.

**Disk image:** download `Menubar-DDC-Control-<version>.dmg` from
[Releases](https://github.com/ip2k/menubar-ddc-control/releases), open it, and drag the app to Applications.

Starting with version 0.4.1, the release DMG contains a Developer ID–signed app and bundled CLI. The app and disk image carry Apple notarization tickets. Open the installed app from Applications. macOS may show its standard first-open confirmation for downloaded software.

## The connection matters

DDC/CI needs a link that carries it. **Connect the Xeneon Edge over USB-C (DisplayPort Alt Mode)**,
with a cable that carries video. The built-in HDMI port on M1-generation MacBook Pros blocks
DDC/CI, and some docks and adapters drop it too. On those links the app can only offer GPU
adjustments, and it tells you so.

## Xeneon Edge DDC/CI reference

[docs/xeneon-edge-ddc.md](docs/xeneon-edge-ddc.md) documents every VCP code the Edge advertises:
what each one controls, its range and factory value, and what happens when you write it. It also
covers the quirks (RGB gains are read-only; some presets wipe User 1's calibration) and how to
recover. It applies to any tool on any OS, not only this app.

[docs/research/](docs/research/) has the story around it: an investigation log, the colour science
behind the white point and tint, the contrast analysis for the theme, a decision record, and raw
readings from the device. [tools/](tools/) has the icon pipeline and the original probes.

## Privacy

The only network request the app makes is the update check, a weekly `GET` of this repository's
latest release from `api.github.com`, and you can switch it off. Everything else stays on your Mac.

## Build from source

Requires Xcode 16 or later.

```sh
swift test                            # unit tests (no monitor needed)
./scripts/build-app.sh --install      # builds "Menubar DDC Control.app" and copies it to ~/Applications
./scripts/make-dmg.sh                 # packages the built app as a disk image
```

The app is unsandboxed: it talks to the display over private `IOAVService` I2C functions (as
[m1ddc](https://github.com/waydabber/m1ddc) and MonitorControl do) and changes ColorSync profiles,
so it can't be distributed through the Mac App Store.

## Releasing

1. Move the `## [Unreleased]` entries in `CHANGELOG.md` under a new `## [x.y.z] - date` heading.
2. Merge that, then tag it: `git tag vx.y.z && git push origin vx.y.z`.

The **Release** workflow tests and builds the app with that version stamped in, packages the
disk image, and publishes a GitHub release. The release notes are that version's CHANGELOG
section plus the image's SHA-256. The workflow then updates the Homebrew cask on `main`.

## License

[MIT](LICENSE). The colour palette is [Rosé Pine](https://github.com/rose-pine/palette) (MIT).
