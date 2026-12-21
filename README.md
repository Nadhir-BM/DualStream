<div align="center">

<img src="icon.png" width="112" alt="DualStream icon">

# DualStream

### PlayStation Remote Play, rebuilt natively for the Mac.

Stream your PS5 and PS4 to any Apple Silicon or Intel Mac with hardware decoding,<br>real-time error correction and full DualSense support.

[![Latest release](https://img.shields.io/github/v/release/Nadhir-BM/DualStream?label=release&color=6E56CF&style=flat-square)](https://github.com/Nadhir-BM/DualStream/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/Nadhir-BM/DualStream/total?color=2EA043&style=flat-square)](https://github.com/Nadhir-BM/DualStream/releases)
![macOS 13+](https://img.shields.io/badge/macOS-13%2B-111111?style=flat-square&logo=apple&logoColor=white)
![Apple Silicon and Intel](https://img.shields.io/badge/Apple_Silicon_%2B_Intel-native-1F6FEB?style=flat-square)
![Swift](https://img.shields.io/badge/Swift-SwiftUI-F05138?style=flat-square&logo=swift&logoColor=white)
[![License: AGPL-3.0](https://img.shields.io/badge/license-AGPL--3.0-informational?style=flat-square)](LICENSE)

<a href="https://github.com/Nadhir-BM/DualStream/releases/latest"><img src="https://img.shields.io/badge/Download_for_Mac-6E56CF?style=for-the-badge&logo=apple&logoColor=white" alt="Download for Mac" height="40"></a>

<sub>Free · Open source · Native Apple Silicon and Intel app · No dependencies</sub>

[Features](#features) · [Screenshots](#screenshots) · [Installation](#installation) · [Getting started](#getting-started) · [FAQ](#faq) · [Français](README.fr.md)

<br>

<img src="assets/screenshots/en/home.png" width="860" alt="DualStream home page: Play button, consoles and connected friends">

</div>

<br>

## Features

<table>
<tr>
<td width="33%" valign="top">

**▶ One click to play**<br>
<sub>DualStream wakes the console from rest mode, waits until it is ready and starts the session. The <b>Play</b> button on the home page starts the last console you played.</sub>

</td>
<td width="33%" valign="top">

**⚡ Smooth, even on Wi-Fi**<br>
<sub>Reed-Solomon error correction rebuilds lost packets in real time, and quality adapts to your connection. AirDrop is paused while you play to avoid Wi-Fi drops.</sub>

</td>
<td width="33%" valign="top">

**🖥 Hardware decoding**<br>
<sub>HEVC, HEVC HDR10 and H.264 decoded by the Mac's media engine and drawn with Metal: low latency, low power, quiet fans.</sub>

</td>
</tr>
<tr>
<td width="33%" valign="top">

**🎮 Full DualSense support**<br>
<sub>Rumble, adaptive triggers, light bar, touchpad and motion. DualShock 4, Xbox and other macOS controllers work too, wired or Bluetooth.</sub>

</td>
<td width="33%" valign="top">

**⌨️ Keyboard & mouse**<br>
<sub>Map every button on an interactive controller, tune the sticks, and save several profiles.</sub>

</td>
<td width="33%" valign="top">

**🔍 FSR 1 & MetalFX**<br>
<sub>Upscaling and sharpening with AMD FidelityFX Super Resolution 1 (every Mac) or Apple MetalFX, up to your display's native resolution.</sub>

</td>
</tr>
<tr>
<td width="33%" valign="top">

**🚀 Frame generation**<br>
<sub>DualStream Motion Flow (Metal optical flow, every Mac) or Apple frame interpolation (macOS 26): a 30 FPS game shown at 60 FPS.</sub>

</td>
<td width="33%" valign="top">

**🌐 Play from anywhere**<br>
<sub>Sign in with your PlayStation account: your consoles appear automatically and can be reached over the Internet.</sub>

</td>
<td width="33%" valign="top">

**🔄 Automatic updates**<br>
<sub>New versions install in one click, after their signature is checked. Your consoles and settings are kept.</sub>

</td>
</tr>
<tr>
<td width="33%" valign="top">

**💬 Friends and chats**<br>
<sub>Connected PlayStation friends on the home page, and your chats in a side panel. Read-only, with a separate sign-in.</sub>

</td>
<td width="33%" valign="top">

**🎚 Picture in one click**<br>
<sub>Automatic, Responsive or Best Picture, or simply pick your game. Every technical setting stays in Advanced mode.</sub>

</td>
<td width="33%" valign="top">

**🎨 Your colour**<br>
<sub>Five app icons: the background, buttons and outlines follow the one you choose.</sub>

</td>
</tr>
</table>

More on picture quality, profiles and the in-game diagnostics panel: **[VIDEO_QUALITY.md](VIDEO_QUALITY.md)**.

## Screenshots

<table>
<tr>
<td width="50%"><img src="assets/screenshots/en/chat.png" alt="PlayStation chats"><p align="center"><sub><b>Chat</b> · your PlayStation chats and friends, read-only</sub></p></td>
<td width="50%"><img src="assets/screenshots/en/controls.png" alt="Keyboard and mouse mapping"><p align="center"><sub><b>Controller</b> · map every button to keyboard and mouse</sub></p></td>
</tr>
<tr>
<td width="50%"><img src="assets/screenshots/en/video.png" alt="Picture and smoothness"><p align="center"><sub><b>Picture & Smoothness</b> · one card to choose, nothing technical</sub></p></td>
<td width="50%"><img src="assets/screenshots/en/performance.png" alt="Game cards"><p align="center"><sub><b>Game cards</b> · GTA VI, Call of Duty, The Sims 4</sub></p></td>
</tr>
<tr>
<td width="50%"><img src="assets/screenshots/en/consoles.png" alt="Console list"><p align="center"><sub><b>Consoles</b> · wake, pair and play</sub></p></td>
<td width="50%"><img src="assets/screenshots/en/appearance.png" alt="Language and app icon"><p align="center"><sub><b>Language & Style</b> · five icons, the whole app follows their colour</sub></p></td>
</tr>
<tr>
<td width="50%"><img src="assets/screenshots/en/audio.png" alt="Audio settings"><p align="center"><sub><b>Audio</b> · volume, headphones, microphone</sub></p></td>
<td width="50%"><img src="assets/screenshots/en/network.png" alt="Network settings"><p align="center"><sub><b>Network</b> · connection test, bitrate, AirDrop cut-off</sub></p></td>
</tr>
</table>

<p align="center"><a href="assets/demo/dualstream-demo.mp4">▶ Watch the 30-second demo</a></p>

## Requirements

| | |
|---|---|
| **Mac** | Apple Silicon (M1 or later), or Intel (2017 or later; not yet tested on a real Intel Mac) |
| **macOS** | 13 Ventura or later · Apple frame interpolation needs macOS 26 |
| **Console** | PS5 or PS4 with Remote Play enabled |
| **Network** | Same local network, or a PlayStation account for Internet play · Ethernet recommended |

## Installation

1. Download **`DualStream-vX.Y.Z.dmg`** from the [latest release](https://github.com/Nadhir-BM/DualStream/releases/latest).
2. Open the DMG and drag **DualStream** into **Applications**.
3. First launch: DualStream is not distributed through the App Store, so **right-click the app → Open**, then confirm.

> [!TIP]
> If macOS still blocks it, go to **System Settings → Privacy & Security** and click **Open Anyway**.
> Updating? Replace the app in Applications: your consoles and settings are kept.

Step-by-step guide with console setup and troubleshooting: **[INSTALL.md](INSTALL.md)**.

## Getting started

One-time setup, about two minutes:

| | In DualStream | On the console |
|:-:|---|---|
| **1** | **Settings** → **PSN Account** → sign in with PlayStation | — |
| **2** | **Settings** → **Consoles** → **Pair (PIN)** | Settings → System → Remote Play → **Link Device** |
| **3** | Enter the 8-digit code | — |

From then on, click **Play**. The interface switches between English and French under **Settings → Language & Style**.

> [!NOTE]
> For the smoothest stream, connect the console with an **Ethernet cable**, and use **5 GHz / Wi-Fi 6** on the Mac. While playing, the stream bar shows FPS, bitrate and packet loss.

## FAQ

<details>
<summary><b>My console doesn't show up</b></summary>
<br>

Check that the Mac and the console are on the same network, that the console is on or in rest mode, and that **Remote Play** is enabled on it. You can also add it by address with **Manual IP**.
</details>

<details>
<summary><b>The console doesn't wake from rest mode</b></summary>
<br>

On the console: **Settings → System → Power Saving → Features Available in Rest Mode**, then enable **Stay Connected to the Internet** and **Enable Turning On PS5 from Network**.
</details>

<details>
<summary><b>The picture stutters or gets blocky</b></summary>
<br>

Choose **Automatic** in **Settings → Picture & Smoothness**. On a weak connection, switch to **Advanced** and choose **Stream for weak / unstable Wi-Fi** in **Video**. An Ethernet cable remains the most effective fix.
</details>

<details>
<summary><b>The automatic update doesn't work</b></summary>
<br>

Download the latest version from the [releases page](https://github.com/Nadhir-BM/DualStream/releases/latest) and replace the app in **Applications**. Your consoles and settings are kept.
</details>

<details>
<summary><b>Where are my settings stored?</b></summary>
<br>

In `~/Library/Application Support/DualStream/`, readable only by your macOS account. Your PSN sign-in and console pairing keys never leave your Mac, except to talk to PlayStation and your consoles.
</details>

## Under the hood

| Module | Language | Role |
|---|---|---|
| `DualStreamCrypto` | C (`-O3`, NEON) | Cauchy Reed-Solomon FEC, ECDH secp256k1, real-time socket tuning |
| `DualStreamKit` | Swift | Takion protocol, frame assembly, Opus audio, discovery, pairing, PSN |
| `DualStream` | SwiftUI | Interface, VideoToolbox decoding, Metal rendering (FSR 1, MetalFX, frame generation), controllers, updates |

The receive path is allocation-free: packets are decrypted in place, frames are assembled in reused buffers and decoded by VideoToolbox into zero-copy Metal textures.

<details>
<summary><b>Build from source</b></summary>
<br>

Requires macOS 14+ and Xcode 15+ to build. The app itself runs on macOS 13+, Apple Silicon and Intel.

```bash
# Run the tests
swift test

# Release build, DMG and ZIP
./Scripts/build_dmg.sh 1.0.7
```
</details>

## Contributing

Bug reports and suggestions are welcome in [Issues](https://github.com/Nadhir-BM/DualStream/issues). Please include your Mac model, macOS version, console model and, if possible, the log from **Diagnostics**.

## License

DualStream is free software under the **[GNU Affero General Public License v3.0](LICENSE)**. You can use, study, share and modify it; if you distribute a modified version or run it as a network service, you must publish its source under the same license.

The Remote Play protocol code is a Swift port of parts of [chiaki-ng](https://github.com/streetpea/chiaki-ng) (AGPL-3.0). The FSR 1 shaders come from AMD FidelityFX (MIT). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

<br>

<div align="center">
<sub>DualStream is an independent project, not affiliated with or endorsed by Sony Interactive Entertainment.<br>PlayStation, PS4, PS5 and DualSense are trademarks of Sony Interactive Entertainment Inc.</sub>
</div>
