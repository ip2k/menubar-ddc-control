# Investigation log

Hardware: an M1 Max MacBook Pro running macOS 26, with a CORSAIR XENEON EDGE (14.5", 2560×720) and a
second DDC/CI monitor for comparison. All VCP values are from that one Edge.

## 2026-09-25: how the Edge is controlled

**Starting point.** The Edge has no on-screen menu; iCUE (Windows only) is its only official control,
and it was assumed to use a proprietary protocol.

**Connected over HDMI, DDC/CI never answered.** A first probe (`tools/probes/ddc-probe.swift`) found
the Edge's `DCPAVServiceProxy`, read its EDID and sent Get VCP requests for nine common codes: no
reply to any. The same probe got full answers from the second monitor, so the probe was sound.
`tools/probes/ddc-return-codes.swift` then showed every I2C transfer on the Edge's port failing with
`IOReturn 0xE0114000`, while the EDID (with an HDMI vendor block) read fine. The monitor never saw the
request: the M1 Max MacBook Pro's built-in HDMI port blocks DDC/CI.

**The USB side.** The Edge's USB cable exposes `1b1c:1d0d` "XENEON EDGE" (vendor HID, usage page
`0xFF1B`, 64-byte reports with report ID 1: Corsair's "Bragi" channel) and `27c0:0859` "TouchScreen".
Prior work (linked from [README.md](README.md)) showed Bragi GET framing works, but no project had
found picture controls on it; OpenLinkHub's Edge module only renders widgets. Every existing tool did
picture settings over DDC/CI.

**Over USB-C (DisplayPort Alt Mode), everything answered.** The owner switched cables. The probe
returned brightness 95/100, contrast 50, preset User 1, gains 151/127/139, and a full MCCS 2.2
capabilities string from a Realtek scaler (`model(RTK)`). So the "proprietary protocol" was standard
DDC/CI all along; HDMI was the obstacle. Read-only probing of the rarer codes found the colour
temperature pair (`0x0B` = 100 K steps, `0x0C` = 35 → 6500 K), sharpness 0–4, 60.30 Hz, and no gamma
(`0x72` unsupported).

**Incident 1: the calibration was wiped.** To learn the factory presets' gains, presets were cycled
over DDC (`0x0C` writes, then presets 04, 05, 06, 08, 01 sRGB, 02 Native) and User 1 re-selected.
User 1's gains came back 255/255/255 and brightness/contrast 16/16: far too bright, washed-out blacks.
Gain writes (200, 100, 151) were acknowledged and ignored. The Edge has no menu, so the owner could
not fix it. Brightness and contrast were rewritten; **VCP `0x08` (restore colour defaults) brought back
151/127/139**, the factory calibration. Two lessons became rules: never experiment with writes on a
menu-less monitor without a saved state and a known way back; and verify every write by reading it back.
A stray reading of brightness "16" was also traced to the app and the CLI interleaving transactions on
the same bus, which led to the cross-process `flock` in `DDCChannel`.

**Narrowing the trigger (later that day).** With the state saved and the recovery known, a round trip
through only the temperature presets (`04`, `06`) and back to User 1 kept everything intact. The
wipe therefore came from sRGB/Native or the `0x0C` writes; which one was not isolated, on purpose.

**What followed from it.** The white-point slider had been writing `0x0C`, which only selects presets
(writes snap: 21→20, 25→20, 30→10 with sRGB selected, 40→35, 50→45). Hardware white point became a
menu of the four temperature presets; fine white point moved to the GPU. The app reads every monitor's
state, read-only, before allowing any write, offers "Restore Previous Values" and "Reset Values to
Factory Defaults" (`0x04` then `0x08`), and repairs User 1 automatically on return to it.

**Debug dump.** Reading every advertised code showed `0x52` (active control) simply echoes the previous
reply (35/63 after `0x0C`, 139/255 after `0x1A`) and the restore codes read as 0/1.

## 2026-09-25: first public release

Renamed from "Xeneon Control" to Menubar DDC Control to avoid using CORSAIR's mark as a product name.
Published at [ip2k/menubar-ddc-control](https://github.com/ip2k/menubar-ddc-control) (MIT) with CI, a
tag-driven release workflow and a same-repo Homebrew tap. The first `brew install` failed:
current Homebrew refuses casks from a tap until `brew trust <tap>`, which the README now says.

## 2026-09-25: icons and theme

The owner's artwork became the app icon (see [decisions.md](decisions.md)); a greyscale downscale
for the menu bar was unreadable at 18 pt, so the glyph is drawn in code
([menubar-icon-comparison.png](menubar-icon-comparison.png)). Rosé Pine Moon/Dawn were contrast-checked
before use ([colour-science.md](colour-science.md)).

## 2026-09-25: green–magenta tint

Researched Duv and implemented tint in Adobe's units ([colour-science.md](colour-science.md)).
Verified on the Edge at its 7500 K preset: Magenta 25 took green to 93 % and blue to 98 %.

**Incident 2: the installed app's settings were wiped.** Screenshot runs used `pkill -x
MenubarDDCControl` and `defaults delete com.ip2k.MenubarDDCControl`, which by then were the owner's
installed app and its settings. Relaunching re-ran the one-time migration from the old
`com.ip2k.XeneonControl` domain, which restored snapshots and first-seen originals; changes made in
0.2.0 were lost. Debug builds now have their own bundle ID (`scripts/build-app.sh --debug`).

## 2026-09-29/30

0.3.0 released. Research artefacts that had lived in a temporary directory were lost to a temp
cleanup; the tools and notes here were rebuilt from the session record, and the icon pipeline was
checked to reproduce the shipped `AppIcon.icns` byte for byte.

## 2026-12-11 · ProArt over Thunderbolt

Static analysis of the installed DisplayWidget Center 1.5.3 VCPLibrary using REA and Hopper identified VCP 0xEB as the remote keypad. Values 0–7 correspond to exit, open, up, down, right, left, select and back. Both models advertise those values. The dedicated ProArt preset setter uses 0xE3 with its mode in the high byte and specific variant IDs in the low byte. Vendor binaries and disassembly stay outside this repository.

The owner observed the standalone remote opening and navigating the PA27USD menu. Later the display continued carrying a 4K desktop over USB4 while repeated direct current-input requests returned identical malformed replies at 50, 120 and 200 ms. A successful IOKit return code alone cannot distinguish that condition. The cause remains unresolved after a monitor power cycle and cable reseat.

The PA32QCV answered 49 of 54 advertised features. Brightness read 250 of 400, changed to 249, read back at 249, then returned to 250 through verified state restore. An independent read confirmed 250. No full hardware restore was attempted. The PA27USD needs a responsive settings channel for equivalent hardware acceptance. The XENEON responded to a read-only probe.

Serena resolved symbols in this checkout. Rarefaction was rooted in the adjacent standalone project and could not index this sibling checkout. Source, tests and the native build supplied the cross-check.

## 2026-12-11 — ASUS ProArt OSD and PA27USD firmware

The PA27USD and PA32QCV support the ASUS OSD command family at VCP EB. The remote targets the selected EDID, and a successful transport write only confirms submission. The PA27USD answered firmware query FF with maximum 101 and current 48. The ASUS SDK interprets those words as scaler revision MCM101 and panel ID, respectively. The PA32QCV firmware encoding was not verified.

Static analysis with REA and Hopper found that the MCM103 Windows package configures two update stages. The calibration controller enters a USB HID bootloader and receives B00160. The scaler enters a separate mode and receives MCM103 over a USB SCSI interface identified as GCREADER. The additional hub and power-delivery plug-ins in the archive are outside this release's active configuration. Normal-mode USB enumeration cannot establish access to either update interface. Firmware reporting only issues a Get VCP request. Snapshots contain DDC settings and exclude calibration tables and firmware. [ASUS package](https://dlcdnets.asus.com/pub/ASUS/LCD%20Monitors/PA27USD/ASUS_PA27USD_MCM103_OnekeyUpdate_Windows.zip?model=PA27USD) · [Related scaler transport verified on the XG27UCG under Linux](https://github.com/iCoRe12/xg27ucg-linux-updater/blob/main/FLASH-RESULT-2026-07-12.md)

## 2026-12-14 · ProArt menus freezing

The owner reported that the PA32QCV and PA27USD menus sometimes freeze, with visual glitches, until the monitor is power-cycled. No freeze was reproduced and no monitor was probed during this work. The findings come from the source, the DDC/CI 1.1 text, other implementations and static analysis of ASUS DisplayWidget Center 1.5.3.

The first two freezes (PA27USD, 2026-12-11, about 19:20 UTC) came before this app had ProArt code. A standalone remote was in use that sent OSD keys at least 50 ms apart, with no bulk reads, and read replies at offset 0. So none of the 0.4.1 faults below is necessary for a freeze, and blind key presses are the leading suspect. The owner also thought a calibration might have been running.

Replies read while that monitor was frozen:

```
7C 82 01 3A B5 FF 9D 37 B3 63 23
7C 84 03 3A B5 FF 9D 37 B3 63 23
7C 82 01 6E A3 4E F9 AB 2F 9A 2D
```

`82 01` and `84 03` are the headers of our own Get and Set requests; a reply starts `6E 88 02`. IOKit reported success each time. The likely reading is that the I2C hardware still took messages into a buffer that the firmware had stopped processing. It is an inference: no bus capture was made.

What release 0.4.1 did:

- It sent the next request directly after a good reply. DDC/CI asks for 50 ms, and lets a display use one buffer for requests and replies.
- It read replies with `IOAVServiceReadI2C` offset 0x51. ASUS's library passes 0 (VCPLibrary 0x8E9C and 0x9A7C). What a non-zero offset puts on the wire was not measured.
- It read every setting twice on connecting, plus about 30 capabilities fragments, one second after each display change or wake.
- **Read All DDC Values** sent Get requests for advertised command codes (04, 05, 08, 0F, EB, EC).
- It retried three times per code, for every code, however long the monitor had been answering with garbage.
- Its lock file was in the temporary directory, which macOS purges after some days. A process started later would lock another file.

ASUS's library waits 50 ms after each write, reads 11 bytes (38 for capabilities), and holds one lock per process. Its CaliContrO dial plug-in repeats the Up and Down commands after 0.4 s at a configurable interval, so repeated single presses are normal for this firmware. The command list has no press-and-hold.

Light Illusion users report the same symptom on a PA27USD with calibration software and no known cause: the menu and its power button freeze until the mains switch is used. Firmware may therefore be part of it.

## 2026-12-15 · Trial on real monitors

The owner tried a build of 603b9e4 on a PA27USD and a PA32QCV: menu keys, held arrows, Read All, sleep and wake. Nothing froze. The log has 610 messages, of which 157 were menu keys and 117 of those held repeats, 0.19 s apart (median), or about five a second.

42 replies were unusable. All but three came straight after a key, about 120 ms later, and every exchange but one had its answer by the third attempt. The last one was answered for another code. What the monitors sent while they were not ready:

```
PA32QCV  6E 83 04 00 00 B9 | 00 64 00 50 92     valid three-byte frame, then the tail of an older reply
PA32QCV  29 00 B8 61 73 73 65 74 5F 65 65       text from its capabilities buffer
PA27USD  6E 80 BE | 00 E6 D2 D0 A4 0A F9 AB     null message, then the bytes also seen when it was frozen
```

So both monitors need well over 100 ms after some keys, and show buffer contents meanwhile. Keys sent blind every 50 ms would have arrived in that state. This fits the blind-key explanation and the visual glitches, but it does not prove it: one trial without a freeze is not a measurement of how often they happened before.
