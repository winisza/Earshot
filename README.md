# Earshot

<p align="center">
  <img src="logo/earshot-icon-512.png" alt="Earshot icon" width="180"/>
</p>

A small macOS recorder for the sound your Mac is playing.

- **Sources:** all system audio, one app (including its helper processes, e.g. a browser's
  web audio), or any microphone / audio interface input.
- **Formats:** AAC 256 kbps (.m4a), Apple Lossless (.m4a), WAV 24-bit.
- Saves to `~/Music/Earshot` by default (change it with the folder button).
- ⌘R starts/stops. Drag a recording into other apps; right-click for Open in Default App / Show in Finder / Move to Trash.
- **Monitoring before recording:** two live meters.
  - *Computer audio* follows the app or system source picked in the Source menu and says
    "Earshot hears it" when sound comes through. On by default; while it's on, macOS shows its
    audio-recording indicator.
  - *Microphone* has its own mic picker. Off by default, since it turns on the mic indicator.
  While recording, the meter for the recorded source shows the recording's level.
- **Preview:** click a recording's play button (or double-click it) to hear it in Earshot. The player bar
  shows a waveform: click or drag it to seek. Space plays/pauses, ← / → skip 5 seconds. Earshot's own
  playback is excluded from "All system audio", so previews don't end up in recordings.
- **Editing:** click a recording's scissors button (or right-click › Edit…).
  - Drag across the waveform to select a part; drag its edges to adjust, Shift-click to extend.
    Or choose by ear: *Mark Start* (I) and *Mark End* (O) work while it plays.
  - *Cut Selection* (Delete) removes the part, *Keep Only Selection* (⌘K) removes everything else.
    Fade in / fade out, undo (⌘Z) and redo (⇧⌘Z).
  - Space plays the selection, or from the playhead. ← / → move 1 second, with Shift 0.1.
    Zoom with ⌘+ / ⌘− / ⌘0 or by pinching; scroll sideways while zoomed in.
  - *Save as Copy* writes "Name (edited)" next to the original. *Replace Original* keeps the name and
    date and moves the original to the Trash. Nothing is written before you save.
  - Edits are saved in the recording's own format. AAC is encoded again (at up to 256 kbps); Apple
    Lossless and WAV stay lossless.

- **Control Center button (macOS 26+):** "Record What's Playing" records the one app that's playing
  sound, or all system audio if several apps (or none) are playing. Press again to stop. Add it via
  Control Center › Edit Controls › search "Earshot". In the app: ⌘⇧R does the same.
- **Links:** `earshot://toggle-playing`, `earshot://record-playing`, `earshot://record`, `earshot://stop`
  (usable from Shortcuts, Raycast, scripts: `open earshot://stop`).

Requires macOS 14.4+. Uses Core Audio process taps, so no extra audio driver is needed.

## Install

1. Download `Earshot-1.0.zip` from the [latest release](https://github.com/winisza/Earshot/releases/latest),
   unzip it and move Earshot to your Applications folder.
2. Open it. macOS blocks it the first time, because the app isn't signed with an Apple developer
   certificate. Go to *System Settings › Privacy & Security*, scroll down to the message about Earshot
   and click *Open Anyway*.
3. Allow audio recording when macOS asks.

The app runs on Apple Silicon and Intel Macs, but it hasn't been tested on a real Intel Mac yet.
If you'd rather not open an unsigned download, build it yourself:

## Build

```bash
git clone https://github.com/winisza/Earshot.git && cd Earshot
./build.sh            # builds build/Earshot.app
./build.sh --install  # also copies it to ~/Applications
./build.sh --release  # Apple Silicon + Intel, packed as build/Earshot-<version>.zip
```

Needs only the Xcode Command Line Tools, version 26 or later (the Control Center button uses the
macOS 26 SDK). The app is signed ad hoc, so after each rebuild macOS may ask for the recording
permission again.

## Permissions

- System or app audio: *System Settings › Privacy & Security › Screen & System Audio Recording*
  (the "System Audio Recording Only" list).
- Microphones: *System Settings › Privacy & Security › Microphone*.

Diagnostics are written to `~/Library/Logs/Earshot.log`.

## Notes

Editing (`Sources/Editing.swift`, `Sources/Editor.swift`) keeps a list of the parts to keep and renders
from the original file, for playback and saving alike. Cuts are joined with a 10 ms crossfade so they
don't click.

The Control Center extension (`Controls/`) runs `RecordWhatsPlayingIntent`, which opens
`earshot://toggle-playing` in the app. Without Xcode, two things are done by hand in `build.sh`:

- The extension is linked with `-e _NSExtensionMain` (otherwise it crashes on launch).
- `Controls/Metadata.appintents` is hand-written (Control Center refuses actions it can't find
  there). If you rename the intent or the module, update that file; the build checks the type name.

The tap needs a clock device. Earshot picks an output-only device (the default output if it has no
inputs, otherwise the built-in speakers), so recording never opens an interface's microphone inputs or
switches Bluetooth headphones into call mode. Nothing is played through that device.

## License

MIT — see [LICENSE](LICENSE).
