# DualStream video pipeline — image quality (overhaul)

**English** · [Français](VIDEO_QUALITY.fr.md)

This document covers the diagnosis, the chosen architecture, the before/after measurements and the known limits.

## 1. Diagnosis (state before the overhaul)

| # | Problem found in the code | Visible effect |
|---|---|---|
| 1 | Automatic quality on PS5 over Wi-Fi: **18 Mbps** (`SettingsStore.automaticProfile`) | blocking, mosquito noise, blurry foliage. **Main cause of the artifacts.** |
| 2 | `CAMetalLayer` **without a colour space**: on a Display P3 screen (every recent Mac), BT.709 values are shown as-is | oversaturated colours (greens, reds) |
| 3 | YUV→RGB matrix **hard-coded to BT.709**, 8-bit only; the stream's own matrix/range (VUI) is ignored | hue shift if the stream is not BT.709, a 10-bit stream gets truncated |
| 4 | 4:2:0 chroma upsampled bilinearly, ignoring the chroma sample position (0.5 px shift) | colour bleeding on edges |
| 5 | FSR RCAS **without "denoise"** | sharpening amplifies compression blocks and noise |
| 6 | No FSR levels; bilinear final scaling | soft picture without an upscaler |
| 7 | No artifact reduction or temporal processing | — |
| 8 | One `String` key allocated per texture and per frame, CoreVideo cache never flushed, GPU time not measured | waste, no diagnostics |

Checked and found **not to be a problem**: packet assembly + Reed-Solomon FEC (`VideoFrameAssembler`), VideoToolbox hardware decoding (zero copy through IOSurface → `CVMetalTextureCache`), keyframe resynchronisation, frame pacing (`FramePacer`).

## 2. What the protocol allows (and does not)

- **Stream resolution**: the Remote Play protocol only offers 360p, 540p, 720p and 1080p (`DSResolutionPreset`, same as chiaki-ng, which does not define 1440p or 4K either). **1440p and 4K are therefore local render resolutions only**, reached by upscaling. The UI explicitly separates "Stream requested from the PS5" from "Local render".
- **FSR 2/3 and temporal MetalFX** need the game engine's depth and motion vectors. A video stream does not carry them, so only **FSR 1** (spatial) and **MetalFX spatial** can be used. Nothing is faked.
- **No filter recreates detail the console's encoder destroyed**: bitrate remains the main quality lever.

## 3. Architecture

```
packets → FEC → Annex-B → VTDecompressionSession (hardware, NV12 8 or 10 bits depending on the SPS)
   └─ HDR10 → AVSampleBufferDisplayLayer (EDR, unchanged)
   └─ SDR   → MetalVideoPresenter (jitter buffer + CAMetalDisplayLink)
                 1. dsYUVToRGB: matrix/range/bit depth read from the buffer attachments (VUI),
                    Catmull-Rom chroma at the true sample position, anti-ringing
                 2. dsDering (option): 5×5 bilateral limited to flat areas / edge borders
                 3. dsTemporal (option): blend with the previous frame + neighbourhood clamp
                 4. FSR 1 EASU + RCAS with FSR_RCAS_DENOISE, or MetalFX spatial
                    target = min(window, chosen output resolution, stream × FSR factor)
                 5. final draw: Catmull-Rom (enlarging) / identity / bilinear + dithering
                 → bgr10a2 (10-bit) drawable, sRGB colour space
```

Efficiency:
- The chain's result is cached per frame: a refresh or a resize of the same frame reruns neither the conversion nor the filters.
- Intermediate textures are reused (hashable `struct` key, no per-frame allocation).
- `CVMetalTextureCacheFlush` is called every 120 frames.
- Nothing runs on the main thread.

## 4. Settings (Settings › Video › Video quality), persistent

- **Profile**: Automatic (based on this Mac) / Maximum quality / Balanced / Performance / Lowest latency / Custom. Changing any option switches to "Custom", starting from the profile's values. Existing installs start in "Custom" with their current settings.
- **Mac detection**: chip name (`machdep.cpu.brand_string`), Apple GPU family (7 = M1, 8 = M2, 9 = M3+), MetalFX spatial availability.
- **Output resolution**: native / 720p / 1080p / 1440p / 4K / custom. It caps the local render, never the stream.
- **Scaling**: off (bicubic) / MetalFX spatial / FSR 1. When MetalFX is unavailable, FSR 1 is used.
- **FSR level**: Automatic, Ultra Quality ×1.3, Quality ×1.5, Balanced ×1.7, Performance ×2.0, Ultra Performance ×3.0. In automatic quality the level also picks the stream resolution requested from the console (the smallest protocol resolution whose upscale covers the output), because at the same bitrate a smaller stream gets more data per pixel.
- **Sharpness** (RCAS with denoise), **artifact reduction** (off / low / medium / high), **temporal denoise**, **automatic HDR** (PS5 + EDR screen detected, automatic quality only), **detailed video diagnostics**.
- Image options apply **live** during the session. Stream resolution and bitrate apply at the next connection.
- The "Maximum quality" profile raises the automatic bitrate: PS5 to 26 Mbps on Wi-Fi and 40 Mbps on Ethernet (instead of 18 and 30), PS4 to 15 and 22 Mbps.

## 5. In-game diagnostics

Enabled from the Video tab, it shows:
- FPS received, decoded and displayed;
- codec, hardware or software decoding, average decode time;
- received resolution and colour matrix/range/bit depth;
- render resolution → on-screen resolution, upscaler actually used;
- GPU time per frame;
- pipeline latency (complete frame received → frame on screen) and the share of the anti-stutter buffer;
- bitrate, losses, frames lost or repaired by FEC;
- memory (`phys_footprint`).

## 6. Before / after measurements (MacBook Air M3, macOS 27, offline bench)

Method: a real game capture is turned into a 180-frame 1080p60 sequence (pan + zoom), encoded to real-time HEVC by VideoToolbox. It is decoded to NV12 exactly as in the app, then goes through the Metal pipeline. Fidelity is measured against the original frames, before upscaling. GPU time covers the full chain up to a 2560×1440 output.

| 16 Mbps | GPU avg | PSNR-Y | SSIM-Y | PSNR-RGB |
|---|---|---|---|---|
| Before (fixed BT.709, bilinear chroma, FSR) | 2.57 ms | 44.91 dB | 0.9889 | 42.01 dB |
| After: corrected conversion + FSR (RCAS denoise) | 2.63 ms | 44.91 dB | 0.9889 | **42.20 dB** |
| After + "low" artifact reduction | 3.79 ms | 44.91 dB | **0.9892** | **42.29 dB** |
| After + "medium" artifact reduction | 3.89 ms | 44.78 dB | 0.9889 | 42.24 dB |
| After + "high" artifact reduction | 3.87 ms | 44.59 dB | 0.9885 | 42.15 dB |
| After + "medium" + temporal | 4.49 ms | 43.76 dB | 0.9852 | 41.53 dB |
| After, MetalFX spatial instead of FSR | 1.79 ms | 44.91 dB | 0.9889 | 42.20 dB |
| *Reference: same clip at 25.5 Mbps, before* | — | *46.47 dB* | *0.9917* | — |

At 8 Mbps, PSNR-RGB goes from 40.26 dB before to 40.34 dB (corrected conversion), then to 40.42 dB with "low" artifact reduction.

Honest reading:
- The corrected conversion (matrix + chroma) gives a real, free and consistent colour gain: +0.1 to +0.3 dB in RGB.
- "Low" reduction is slightly positive. "Medium" and "high" smooth more and lower PSNR a little: keep them for very compressed streams.
- On this clip, **temporal denoise brings nothing measurable** and blurs motion. It stays a manual option, off in every profile.
- **Bitrate dominates**: going from 16 to 25.5 Mbps gives +1.6 dB PSNR-Y, far more than all the filters combined.
- Not measurable offline: the colour-space fix (oversaturation on P3 screens) and RCAS "denoise". They are correct by construction, to be confirmed by eye in game.

Soak test of the real presenter (AppKit window, `CAMetalDisplayLink`, 60 FPS with ±3 ms jitter, 90 s, live resize at 10 s):
- 60.0 FPS displayed throughout, no errors;
- stable memory (no leak);
- render recomputed correctly after the resize (2560×1440 → 3168×1782).

In real presentation, GPU times are inflated by low GPU clocks (DVFS) at light load, for the old code as for the new one. Under the same conditions: FSR goes from 9.6 ms before to ~10 ms after, and the no-upscaling mode from 1.2 ms to 2.9 ms (bicubic + quality chroma + dithering).

## 7. Limits and possible next steps

- A real PS5/PS4 session test (in-game diagnostics, real latency, automatic HDR) has not been done. Only the offline bench and the soak test ran.
- The bench uses Apple's encoder, which is cleaner than the PS5's real-time encoder: real artifacts are stronger, so the filters' effect may differ in game.
- Frame generation (Motion Flow / Apple) is unchanged. It can produce halos in fast motion: turn it off when sharpness matters most.
