# Decisions

Each entry: what was decided, what was turned down, and why.

**A menu bar app, not a driver.** System Settings → Displays offers brightness and colour controls
only for Apple displays, and third-party code cannot add them to that panel. A SwiftUI menu bar app
with a settings window was the reachable equivalent.

**DDC/CI, not Corsair's HID channel.** The Edge's picture settings are standard MCCS over DDC/CI.
The `1b1c:1d0d` HID channel has no known picture commands, and guessing writes to a menu-less
monitor's firmware risked bricking it. HID stays an open question (it may be how iCUE sets gains).

**Capabilities-driven controls.** Controls are built from the monitor's capabilities string and
greyed out if the monitor acknowledges writes but ignores them (verified by read-back), so the app
works on other DDC/CI monitors and never shows a slider that does nothing.

**Private `IOAVService` I2C, resolved with `dlsym`.** It is the only DDC path on Apple Silicon (as in
m1ddc and MonitorControl). Resolving at runtime makes a future macOS that drops it lose DDC instead
of crashing. It rules out the Mac App Store.

**Hardware first; GPU opt-in.** By default only the monitor's own settings change. GPU adjustments
(fine white point, tint, gamma, balance, extra dimming) sit behind "Adjust colours using GPU", greyed
out at defaults until ticked; unticking stops applying them and keeps their values. The owner wanted
users to see what the hardware can do before reaching for the GPU.

**Hardware white point as a menu.** `0x0C` only selects presets, so a slider promised steps that do
not exist. It is a drop-down of the four temperature presets, with a note that the Edge has only four.

**Read-only launch snapshot, then verified restores.** Writes are refused until every monitor's state
has been read. Restores go preset → temperature → gains (falling back to `0x08`) → luminance, and read
every value back. A "first seen" copy is kept for good. This followed incident 1 in the log.

**Name: Menubar DDC Control.** "Xeneon Control" used CORSAIR's mark as the product name; the app names
the monitor it works with ("built for the CORSAIR XENEON EDGE") and says it is not affiliated.

**Developer ID distribution (0.4.1).** On December 11, 2026 the owner approved the personal Developer ID for public releases. CI builds the binaries, the release Mac signs them and submits them to Apple, and a fresh CI runner verifies the signed artifact before publication. The signing key and notarization credentials stay in the Mac’s Keychain. Releases through 0.4.0 used ad-hoc signatures.

**Releases from CI; Homebrew tap in the same repo.** The official `homebrew/cask` needs
notability and (as understood) notarized apps. A same-repo tap is bumped by the release workflow with
the built-in token, so no personal token goes into secrets. Users must `brew trust` the tap.

**Update checker instead of Sparkle.** A weekly `GET` of the latest GitHub release, on by default and
switchable, that prompts to download the DMG (or copies `brew upgrade` for Homebrew installs). Sparkle
needs EdDSA keys and an appcast: more than an unsigned app benefits from.

**Icons.** The owner's artwork, masked with macOS's continuous-corner shape (22.37 % radius, just
inside the artwork's 19 %) on Apple's 824/1024 grid. For the menu bar, a vector template glyph (two
arrows around two gears) drawn in code, chosen over a downscale of the artwork on the evidence of
[menubar-icon-comparison.png](menubar-icon-comparison.png). The Edge runs at 1x, where the gears merge;
a pixel-tuned 1x variant is possible if it matters.

**Rosé Pine with contrast fixes.** Moon/Dawn follow the system appearance. Secondary text is `subtle`
nudged towards `text`, Dawn's gold is kept off text, and links avoid Dawn's iris; see
[colour-science.md](colour-science.md).

**Debug builds are isolated.** Screenshot and debug runs use `scripts/build-app.sh --debug` (bundle
`com.ip2k.MenubarDDCControl.debug`) and never touch the installed app's process or settings, after
incident 2.

## 2026-12-11 · ProArt private preview

Keep the integrated candidate in the private backup repository until the owner approves a public release. The existing native forms, menu extra, IOAV transport and JSON tooling serve both the XENEON and the ProArt displays. An AppKit key monitor scoped to the remote window handles the arrow keys, Return and Esc. A Carbon hotkey opens the remote without requiring system-wide keyboard monitoring.

Use an explicit profile for each supported family. Filter editable registers by the target's live capabilities. Keep reset commands, calibration commands, OSD keypresses and unclassified registers out of snapshot replay. Compare readbacks after a write. Preserve unknown bits when restoring a partially known setting.

## 2026-12-11 · Public ProArt release

Release 0.4.0 adds the ProArt controls and read-only PA27USD firmware identification. Firmware installation stays with the ASUS Windows updater. The release workflow builds the public disk image and publishes its digest to the Homebrew cask.

## 2026-12-14 · One paced path to the bus

Every message goes through `DDCBus`, which validates it, keeps the minimum gap, logs it and stops after repeated failures. Gaps are stored per display as a "not before" time in the shared lock file, because the monitor sees messages from any connection or process alike. The alternative, more sleeps in callers, is what left the gap after replies out.

A monitor that fails three exchanges in a row is left alone for 30 s, doubling to 5 minutes. Null messages count as answers, since the PA32QCV leaves three neighbouring advertised codes unanswered.

After each OSD key the app asks for the brightness and waits for a valid reply before the next key. This limits a held arrow to about five steps a second, where blind presses could reach fifteen. The slower rate was chosen because a freeze costs a power cycle. Loosen it only after watching real monitors.

Held arrows are repeated single presses with one in flight. The monitor's own joystick switches to steps of ten in firmware, which DDC cannot trigger. Writing the value directly while the menu shows it was not attempted: the app cannot see which item is selected.

When a code gets no usable reply, the app asks the monitor something it has answered before. If that works, the fault is the code's: it gets a second chance and is written off after two reads in a row without a value. If it does not, the monitor is in trouble and the read stops. The first version judged each failed read by itself. Review showed that it took healthy monitors for frozen ones and saved partial states, in several different ways. The control question alternates between codes, as a frozen monitor could repeat its last good reply.
