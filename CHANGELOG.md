# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

## [0.5.0] - 2026-12-15

### Added

- Hold an arrow key, or an arrow button in the OSD remote, to repeat it. It starts after a third of a second and
  then goes as fast as the monitor confirms each step, about five a second on a PA27USD and a PA32QCV. Letting go stops it.

### Changed

- All DDC/CI traffic is slower, checked and spaced, to avoid the conditions suspected of freezing the on-screen
  menu of ASUS ProArt monitors. A trial of a pre-release build on a PA27USD and a PA32QCV had no freezes. The cause is not proven, so please report any that still happen.
  - After each key of the OSD remote, the monitor must answer a harmless question before the next key is sent.
    A frozen menu is noticed after one key.
  - Every message keeps a minimum gap from the one before it, including across reconnects and between the app and
    `ddc-control`. Previously a request could follow a reply immediately.
  - Replies are read the way ASUS's own software reads them.
  - Replies with the wrong length or result code are rejected, as are malformed or unknown outgoing messages.
  - Reset, calibration and menu commands are never read, not even by **Read All DDC Values**.
  - After three failed exchanges, or one that shows a frozen monitor, the app leaves the monitor alone for 30 seconds or more and says so.
    It must then answer a read before anything is written to it.
    While connecting, the app asks again by itself up to three times.
  - One setting without a usable reply no longer counts against the monitor if it still answers for another.
  - Bulk reads, restores and resets hold off for five seconds after a menu key, or two after Exit. Nothing is sent while the displays sleep.
  - Monitors are scanned again only when a display or its connection changed. Previously a change in HDR
    brightness was enough to read everything from every monitor.
  - Opening the menu bar popover reads only the settings it shows. A reconnect no longer reads the capabilities again.
  - While a slider is dragged, the monitor must answer after every five changes.
- `ddc-control set` accepts only advertised codes, and only values the monitor currently allows.
- Backups and snapshots are not saved if the monitor stops answering part-way. Settings it gives no value for in its
  current mode are listed. Reconnecting no longer interrupts a restore.
- The OSD remote is available once the monitor has answered.
- Bus traffic is in the system log, so a freeze can be investigated afterwards (see the README).

## [0.4.1] - 2026-12-11

- GitHub and Homebrew distribute the same Developer ID–signed, Apple-notarized disk image. The app includes a signed CLI and a stapled notarization ticket for offline verification.
- Clarified ASUS compatibility and ProArt testing over Thunderbolt and HDMI.

## [0.4.0] - 2026-12-11

### Added

- ASUS ProArt PA27USD and PA32QCV controls, an OSD keypad with a configurable shortcut, per-display reconnect, and capability-based JSON backup and verified restore.
- PA27USD scaler firmware identification in Settings and the CLI, with links to the Windows MCM103 guide and ASUS firmware downloads.

### Documentation

- `docs/research/`: the investigation log (including two incidents and their recovery), colour-science
  notes for the white point, tint and GPU gamma, the Rosé Pine contrast analysis, a decision record,
  the Edge's factory User 1 state and a full VCP dump.
- `tools/`: the icon pipeline (reproduces the shipped icon exactly), the menu bar icon comparison
  harness, and the two original DDC probes.

## [0.3.0] - 2026-09-29

### Added

- A green ↔ magenta **Tint** slider under "Adjust colours using GPU". It shifts white across the
  blackbody curve, at right angles to the white point. Values are in Lightroom's units (Tint =
  −3000 × Duv, so ±18 is the ANSI ±0.006 tolerance for lamps). Moving it adjusts the red, green and
  blue sliders, keeping any balance you set by hand. Tap Neutral to reset it.

### Fixed

- The Homebrew cask no longer triggers a deprecation warning for its macOS requirement.

## [0.2.0] - 2026-09-25

### Added

- An app icon, and a matching menu bar icon (two arrows around two gears) that follows the menu
  bar's light, dark and highlighted appearance.
- Rosé Pine throughout: Moon in dark mode, Dawn in light mode, following macOS as it switches.

### Changed

- "Colour" is spelled the same way everywhere, including the "Adjust colours using GPU" checkbox.

### Fixed

- Sliders without a colour of their own no longer fall back to the system blue accent.

### Documentation

- The Homebrew instructions now include `brew trust ip2k/menubar-ddc-control`: current Homebrew
  refuses to load casks from a tap you haven't trusted.

## [0.1.0] - 2026-09-25

First public release.

### Added

- Downloadable disk image and a Homebrew cask (`brew tap ip2k/menubar-ddc-control …`).
- A weekly check for new releases on GitHub, on by default and switchable in Settings → General,
  with Check Now. It prompts when a newer version exists, and suggests `brew upgrade` for Homebrew installs.
- Settings → General → About: version, build, commit, build date and a link to the source.

- Menu bar app with quick controls for brightness, contrast, colour preset, white point and
  colour balance, and a settings window with every control the monitor advertises.
- Hardware control over DDC/CI: sharpness, OSD language, and restoring colour,
  brightness/contrast or factory defaults (the last one asks first).
- ICC colour profile assignment per display, profile import, and reverting to the factory profile.
- Software (GPU) brightness, RGB balance and gamma for connections without DDC/CI, such as
  the built-in HDMI port on M1 Pro/Max MacBook Pros. It stacks on top of the profile's calibration.
- Snapshots that save and re-apply a display's full setup.
- Open at login.
- `ddc-control` command-line tool: `list`, `caps`, `get`, `set`, `profiles`, `profile`, and
  `state show|save|restore` to save a monitor's settings to a file and put them back.
- **Restore Previous Values**: every monitor's settings are read, without changing anything,
  when the app starts, and one click puts them back (including the colour profile), checking
  each value afterwards. A copy from the first time each monitor was seen is kept too.
- **Reset Values to Factory Defaults**, with a confirmation step.
- **Monitor and GPU controls are now separate, clearly labelled sections.** By default only the
  monitor's own settings (DDC/CI) are adjustable. GPU adjustments (fine white point, gamma, colour
  balance, extra dimming) sit under a disclosure arrow and stay greyed out at their defaults until
  you tick "Adjust colours using GPU", which also opens them. Unticking it stops applying them and
  keeps their positions for next time.
- Hardware white point: a menu of the monitor's built-in white points (on the Xeneon Edge, only
  four: 5000, 6500, 7500 and 9300 K), with a note explaining the limit.
- Fine white point on the GPU from 3000 to 9300 K in 10 K steps, with D50, D65, D75 and D93 marks you can tap.
- Gamma in the menu bar popover (GPU; the Xeneon Edge has no hardware gamma).
- Switching the Xeneon Edge back to User 1 restores its factory calibration automatically if
  another preset reset it.
- Debug tools in Settings: read every DDC/CI value into a table, save it as JSON, and load a saved
  file to write its settings back (same monitor model only; verified afterwards).
  `ddc-control dump` and `ddc-control load` do the same from the command line.

### Documentation

- A DDC/CI reference for the Xeneon Edge (`docs/xeneon-edge-ddc.md`): every VCP code with its
  range, factory value and behaviour, the quirks, and a recovery procedure.

### Fixed

- Expanding Colour balance no longer pushes Settings and Quit out of the popover.
- The white point slider no longer jumps between 5000, 6500, 7500 and 9300 K. Those were the
  monitor's presets; the white point is now adjusted smoothly on the GPU instead, so the
  monitor's own calibration is never touched.
- The Xeneon Edge's RGB gains are shown read-only: the monitor ignores changes to them, and
  a slider that did nothing was misleading.
- A note under the preset menu explains that some presets on the Xeneon Edge can reset User 1's
  factory calibration, and that switching back restores it.
- Information messages no longer look like warnings.
- Running the app and `ddc-control` at the same time no longer produces wrong readings.
