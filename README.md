# FP10 Control for Mac

An unofficial control panel for the PreSonus FP10 / FirePod FireWire audio interface.

![The control panel, with simulated units](screenshot.png)

- Choose between several connected units
- Set the sample rate, 44.1 to 96 kHz
- Choose the clock source: Internal, S/PDIF or Mac
- See input levels for all ten inputs, including S/PDIF

It is not an audio driver. Confirmed with three real units on macOS 12 Monterey. The app is
built for both Intel and Apple silicon Macs.

## Install

1. Download the zip from Releases and unzip it.
2. Open the app and approve it as described below.
3. Choose your unit at the top of the window.

> **This app is not signed with an Apple developer certificate**, so macOS blocks it the first time.
> You have to approve it once:
>
> 1. Open the app, and close the warning.
> 2. Go to **Privacy & Security** in System Settings. On macOS 12 Monterey this is
>    **System Preferences → Security & Privacy → General**.
> 3. Click **Open Anyway** next to the message about FP10 Control for Mac, and confirm.

Choose S/PDIF as the clock source only with a digital source connected.

## Build

`./build.sh` builds the app and needs Apple's command line tools. The app also runs from Terminal:

    "FP10 Control for Mac.app/Contents/MacOS/FP10Control" --report

`--report` prints a read-only report, `--demo` opens the window with simulated units and `--selftest`
runs the built-in tests.

## Input levels

Tick "Show" to see peak levels for all ten inputs of the chosen unit, from -60 to 0 dB. macOS asks
for microphone access because it treats every audio input that way. Nothing is recorded or saved.
The meters need the macOS audio driver, and show audio, not S/PDIF lock.

## Clock sources

- **Internal**: the FP10 uses its own clock.
- **S/PDIF**: the FP10 follows its digital input. The front light is blue when locked.
  The panel can't show lock: on a real FP10, about 40 status answers were identical with the
  cable in and out.
- **Mac**: the FP10 follows the Mac. This comes from Apple's driver, which calls the other choice "Device".

Each unit is set separately. Units are matched to their audio devices by the number in the
name, which Apple's driver takes from the low 12 bits of the hardware ID.

## How each Windows setting maps to the Mac

| Windows | Here |
|---|---|
| Sample rate | Core Audio, or AV/C plug signal format (0x18, 0x19) if there is no audio driver |
| Sync source (internal or S/PDIF) | AV/C signal source (0x1a), the same command Apple's Monterey driver sends |
| Output volume and mute | Removed: the FP10 accepts AV/C levels, but they had no audible effect |
| Latency | Not included: on a Mac each audio app sets its own buffer size |
| Unit name | Not included |

The command formats are the standard AV/C and BridgeCo ones, not recovered from the Windows code.

## macOS 13 and later

macOS 13 Ventura and later lack Apple's FireWire audio driver, `AppleFWAudio.kext`. Without it the FP10
can't play or record, and this app does not replace it. The app has not been tested with an FP10 on
those versions. macOS 26 Tahoe drops FireWire completely.

## Disclaimer

Not affiliated with or endorsed by PreSonus. No PreSonus or Apple files are included.
