<div align="center">

<img src="icon.png" width="128" alt="DualStream icon">

# DualStream

**Play your PS5 and PS4 on your Mac, smoothly.**

A 100% native PlayStation Remote Play app for macOS (Swift / SwiftUI), built for Apple Silicon.

**English** · [Français](README.fr.md)

[![Latest release](https://img.shields.io/github/v/release/Nadhir-BM/DualStream?label=version&color=6E56CF&style=for-the-badge)](https://github.com/Nadhir-BM/DualStream/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/Nadhir-BM/DualStream/total?color=2EA043&style=for-the-badge)](https://github.com/Nadhir-BM/DualStream/releases)
![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000?style=for-the-badge&logo=apple&logoColor=white)
![Apple Silicon](https://img.shields.io/badge/Apple_Silicon-M1%20→%20M4-1F6FEB?style=for-the-badge)
[![License: AGPL v3](https://img.shields.io/badge/license-AGPL--3.0-blue?style=for-the-badge)](LICENSE)

<br>

<a href="https://github.com/Nadhir-BM/DualStream/releases/latest">
  <img src="https://img.shields.io/badge/⬇%20Download%20for%20Mac-Latest%20release-6E56CF?style=for-the-badge" alt="Download DualStream" height="44">
</a>

<sub>.dmg file • free • nothing else to install</sub>

<br><br>

<img src="assets/screenshots/en/consoles.png" width="820" alt="DualStream: console list">

▶️ [Watch the 30-second demo](assets/demo/dualstream-demo.mp4)

</div>

---

## ✨ Why DualStream?

<table>
<tr>
<td width="50%" valign="top">

### 🎮 One button: Play
DualStream wakes your console from rest mode, waits until it is ready and starts the session. Your last console always comes first with **Resume**.

</td>
<td width="50%" valign="top">

### ⚡ Smooth, even on Wi-Fi
Real-time error correction (Reed-Solomon FEC), no frozen picture after packet loss, and quality picked automatically for your connection (Ethernet or Wi-Fi).

</td>
</tr>
<tr>
<td width="50%" valign="top">

### 🖥️ Apple hardware decoding
HEVC, HEVC HDR10 and H.264 decoded by your Mac's chip: low latency, low power, quiet fans.

</td>
<td width="50%" valign="top">

### 🕹️ Any controller
DualSense (rumble, adaptive triggers, light bar, touchpad), DualShock 4, Xbox, Switch Pro and MFi controllers, wired or Bluetooth. Or play with keyboard and mouse, with custom button mapping.

</td>
</tr>
<tr>
<td width="50%" valign="top">

### 🔐 Built-in PSN sign-in
Sign in to your PlayStation account in the app. The consoles linked to your account show up automatically.

</td>
<td width="50%" valign="top">

### 🔄 Automatic updates
DualStream tells you when a new version is out and installs it in one click. Your paired consoles are kept.

</td>
</tr>
<tr>
<td width="50%" valign="top">

### 🚀 Frame generation
Two options: **DualStream Motion Flow** (Metal optical flow, every Mac) or **Apple** frame interpolation (Metal + Neural Engine, macOS 26). A 30 FPS stream shown at 60 FPS, or 60 → 120 FPS on a 120 Hz display.

</td>
<td width="50%" valign="top">

### 🔍 AMD FSR & MetalFX
Upscaling and sharpening with **AMD FidelityFX Super Resolution 1** (every Mac, 5 quality levels) or **Apple MetalFX Upscaling**, up to your display's native resolution. Quality profiles, compression artifact reduction and an in-game diagnostics panel: see [VIDEO_QUALITY.md](VIDEO_QUALITY.md).

</td>
</tr>
</table>

## 📸 Screenshots

<table>
<tr>
<td width="50%"><img src="assets/screenshots/en/consoles.png" alt="Console list"><p align="center"><sub>Your consoles, ready to play</sub></p></td>
<td width="50%"><img src="assets/screenshots/en/controls.png" alt="Keyboard and mouse mapping"><p align="center"><sub>Map every button to your keyboard and mouse</sub></p></td>
</tr>
<tr>
<td width="50%"><img src="assets/screenshots/en/video.png" alt="Video settings"><p align="center"><sub>Automatic quality, FSR 1 / MetalFX upscaling</sub></p></td>
<td width="50%"><img src="assets/screenshots/en/performance.png" alt="Performance settings"><p align="center"><sub>Smoothness, game profiles, frame generation</sub></p></td>
</tr>
<tr>
<td width="50%"><img src="assets/screenshots/en/audio.png" alt="Audio settings"><p align="center"><sub>Automatic audio/video sync, adaptive buffer</sub></p></td>
<td width="50%"><img src="assets/screenshots/en/controller.png" alt="Controller settings"><p align="center"><sub>DualSense rumble, light bar, remote keyboard</sub></p></td>
</tr>
<tr>
<td width="50%"><img src="assets/screenshots/en/network.png" alt="Network settings"><p align="center"><sub>Bitrate, AirDrop cut-off, stability</sub></p></td>
<td width="50%"><img src="assets/screenshots/en/appearance.png" alt="Language and app icon"><p align="center"><sub>English or French, four app icons</sub></p></td>
</tr>
</table>

<sub>The interface is available in English and French (Language & Style tab).</sub>

---

## 🚀 Installation

1. **Download** `DualStream-vX.Y.Z.dmg` from the [latest release](https://github.com/Nadhir-BM/DualStream/releases/latest).
2. **Open the DMG** and drag **DualStream** into **Applications**.
3. **First launch**: the app is not distributed through the App Store, so **right-click DualStream → Open**, then **Open**.
   <br><sub>If macOS still blocks it: System Settings → Privacy & Security → <b>Open Anyway</b>.</sub>

> [!TIP]
> Already have an older version? Just replace it in Applications: your consoles and settings are kept.

📖 Step-by-step guide with console setup and troubleshooting: **[INSTALL.md](INSTALL.md)**

## 🎯 Getting started (2 minutes, only once)

| Step | In DualStream | On the console |
|:-:|---|---|
| **0** | Optional: **Langue & Style** → **English** | — |
| **1** | **PSN Account** → *Sign in with PlayStation* | — |
| **2** | Click **Pair with PIN** on your console | Settings → System → Remote Play → **Link Device** |
| **3** | Type the 8-digit code, then **Play now** | — |

After that, just click **Play**. 🎉

## 💡 Tips for the smoothest stream

- 🔌 **Ethernet cable** on the console (and on the Mac if you can): this makes the biggest difference.
- 📶 On Wi-Fi, use **5 GHz / Wi-Fi 6** and stay close to the router.
- 📴 DualStream turns **AirDrop** off while you play: it causes Wi-Fi micro-drops.
- 📊 While playing, the top bar shows **FPS, bitrate and % loss** so you can check your connection.

## ❓ FAQ

<details>
<summary><b>My console doesn't show up</b></summary>
<br>

Check that the Mac and the console are on the same network, that the console is on or in rest mode, and that **Remote Play** is enabled on the console. You can also add its IP address with **IP Manuelle**.
</details>

<details>
<summary><b>The console doesn't wake up from rest mode</b></summary>
<br>

On the console: Settings → System → Power Saving → Features Available in Rest Mode → enable **Stay Connected to the Internet** and **Enable Turning On PS5 from Network**.
</details>

<details>
<summary><b>The picture stutters or gets blocky</b></summary>
<br>

Keep **automatic quality** on (Vidéo tab). If your Wi-Fi is weak, choose the **Wi-Fi faible / instable** preset. An Ethernet cable is still the best fix.
</details>

<details>
<summary><b>Automatic update doesn't work</b></summary>
<br>

Download the latest version from the [releases page](https://github.com/Nadhir-BM/DualStream/releases/latest) and drag it into **Applications**, replacing the old one. Your consoles and settings are kept.
</details>

---

<details>
<summary><b>🛠️ For developers</b></summary>
<br>

**Architecture**

| Module | Role |
|---|---|
| `DualStreamCrypto` (C, `-O3`) | ARM64 NEON vectorised Cauchy Reed-Solomon, ECDH secp256k1, real-time socket tuning |
| `DualStreamKit` (Swift) | Takion protocol, video assembly + FEC, Opus audio (AudioToolbox), discovery, pairing, PSN |
| `DualStream` (SwiftUI) | UI, VideoToolbox decoding, `AVSampleBufferDisplayLayer` or Metal rendering (FSR 1, MetalFX, Motion Flow and VideoToolbox interpolation), controllers, updates |

**Build**

```bash
# Unit tests
swift test

# Release build + DMG + ZIP
./Scripts/build_dmg.sh 1.0.6
```

Requirements: macOS 14+, Xcode 15+, Apple Silicon Mac.
</details>

## 📄 License

DualStream is free software, released under the **[GNU Affero General Public License v3.0](LICENSE)**.
You can use, study, share and modify it. If you distribute a modified version, or run it as a network service, you must publish your source code under the same license.

The Remote Play protocol code is a Swift port of parts of [chiaki-ng](https://github.com/streetpea/chiaki-ng) (AGPL-3.0). The FSR 1 shaders come from AMD FidelityFX (MIT). Details in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

<div align="center">
<sub>DualStream is not affiliated with Sony Interactive Entertainment. PlayStation, PS4, PS5 and DualSense are trademarks of Sony Interactive Entertainment Inc.</sub>
</div>
