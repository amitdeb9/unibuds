<div align="center">

# UniBuds

**One menu bar app for every pair of wireless earbuds on your Mac.**

Battery, noise control, EQ, touch controls and audio routing for QCY, Nothing, CMF, realme, OnePlus and more — without the phone app.

[![Latest release](https://img.shields.io/github/v/release/amitdeb9/unibuds?label=release)](https://github.com/amitdeb9/unibuds/releases/latest)
[![macOS 13+](https://img.shields.io/badge/macOS-13%2B-black?logo=apple)](#requirements)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

[**Download**](https://github.com/amitdeb9/unibuds/releases/latest/download/UniBuds.dmg) · [Install](#install) · [Supported earbuds](#supported-earbuds) · [Report a bug](https://github.com/amitdeb9/unibuds/issues/new/choose)

<img src="docs/menu-bar.png" alt="UniBuds menu bar panel" width="340">

</div>

## Features

**Earbuds**
- Left, right and case battery, with an optional percentage in the menu bar
- Noise control — Off, Transparency, ANC and Adaptive, with ANC strength where supported
- Equalizer presets and custom curves
- Touch controls, gaming (low-latency) mode, in-ear detection and multipoint
- Find My Buds — play a chime on the left or right bud

**Connection & audio**
- Connect, disconnect and switch between paired earbuds in one click
- Switches sound to your earbuds the moment they connect
- Keeps the Mac microphone in use, so calls don't drop your earbuds into low-quality headset mode
- Reconnects the control channel automatically after sleep or a dropped link

**Bluetooth mouse**
- Battery level, connect and disconnect
- Tracking speed, scrolling speed and left-handed button swap

**Automation**
- Global shortcuts: <kbd>⌘</kbd><kbd>⇧</kbd><kbd>A</kbd> cycles noise control, <kbd>⌘</kbd><kbd>⇧</kbd><kbd>G</kbd> toggles gaming mode
- Per-app noise control, e.g. ANC for Music and Transparency for Zoom
- Sleep timer that pauses playback
- Command-line interface for scripts and Apple Shortcuts
- Low-battery notifications and one-click in-app updates

## Install

**Homebrew**

```sh
brew tap amitdeb9/unibuds https://github.com/amitdeb9/unibuds
brew install --cask unibuds
```

**Disk image** — download [UniBuds.dmg](https://github.com/amitdeb9/unibuds/releases/latest/download/UniBuds.dmg), open it and drag UniBuds to Applications.

**Terminal**

```sh
curl -fsSL https://raw.githubusercontent.com/amitdeb9/unibuds/main/install.sh | bash
```

Allow Bluetooth access when macOS asks. Updates install from **Settings › About › Check for Updates**.

### Requirements

macOS 13 Ventura or later on an Apple silicon Mac.

## Supported earbuds

| Brand | Battery | Noise control | EQ | More | Status |
|---|:-:|:-:|:-:|---|---|
| **QCY** — JieLi models, e.g. MeloBuds N20 | L · R | ✓ | 8-band | Touch controls, gaming, in-ear, Find My | Verified |
| **QCY** — BLE models | L · R · Case | ✓ | 10-band | | Verified |
| **Nothing / CMF** — Ear (1), Ear (a), CMF Buds Pro | L · R · Case | ✓ | ✓ | Gaming, in-ear, multipoint, Find My | Verified |
| **realme / OPPO / OnePlus** — e.g. Buds Wireless 5 ANC | L · R · Case | ✓ | ✓ | Gaming, in-ear, multipoint, Find My | Verified |
| **Samsung Galaxy Buds** | ✓ | | | Find My | Beta |
| **Sony** WF / WH, LinkBuds | ✓ | | | Find My | Beta |
| **Anker Soundcore** | ✓ | | | Find My | Beta |
| **Xiaomi / Redmi Buds** | ✓ | | | Find My | Beta |
| **boAt** — Airdopes, Rockerz, Nirvana | ✓ | | | | Beta |

Beta brands get battery levels, audio routing and connection controls; their noise-control and EQ protocols are not implemented yet. Have a pair to test? [Request support for your model](https://github.com/amitdeb9/unibuds/issues/new/choose).

## Command line

```sh
UNIBUDS=/Applications/UniBuds.app/Contents/MacOS/UniBuds

$UNIBUDS --anc transparency   # off | transparency | anc | adaptive
$UNIBUDS --gaming on          # on | off
$UNIBUDS --battery
$UNIBUDS --diagnostics        # Bluetooth report for bug reports
```

## Troubleshooting

- **Controls stay greyed out.** Earbuds accept one control connection at a time. Close the manufacturer's phone app (QCY, Nothing X, realme Link), or turn off Bluetooth on your phone, then press reload.
- **Earbuds won't connect.** They may be connected to another device, or still asleep in the case. Take them out of the case, disconnect them from your phone and press Connect — UniBuds keeps retrying for about a minute.
- **Something else.** Copy the report from **Settings › About › Copy Bluetooth Debug Info** into a [bug report](https://github.com/amitdeb9/unibuds/issues/new/choose).

## Build from source

Requires Xcode 15 or later.

```sh
git clone https://github.com/amitdeb9/unibuds.git && cd unibuds
scripts/build-app.sh   # build/UniBuds.noindex/UniBuds.app
scripts/make-dmg.sh    # build/UniBuds.dmg
```

Protocol notes for every supported brand — framing, opcodes and checksums — are in [PROTOCOLS.md](PROTOCOLS.md).

## License

[MIT](LICENSE) © [Amit Debnath](https://github.com/amitdeb9)
