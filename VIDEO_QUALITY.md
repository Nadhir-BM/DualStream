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

## 4. Settings (Settings › Advanced › Video › Video quality), persistent

Updated in December 2026 (see section 8 for details and measurements).

- **Detected Mac**: model (`IODeviceTree:/product`, e.g. "MacBook Air (13-inch, M3, 2024)"), chip, GPU core count (`AGXAccelerator`), memory, MetalFX spatial availability.
- **Screen**: physical panel (largest native mode), macOS desktop render size, refresh rate.
- **Recommended for this Mac**: output resolution and profile, with the reason shown. "Restore recommended settings" goes back to the recommended profile and the automatic resolution.
- **Output resolution**: Automatic (the recommendation), Screen native, 1280×720, 1920×1080, 2560×1440, 2560×1600, 2880×1800, 3200×1800, 3840×2160. Only outputs that fit a connected screen are offered, and 16:10 outputs only when a 16:10 panel is connected. This is the render resolution on the Mac, never the stream's.
- **Stream received from the console**: the resolution and codec actually received (live session or last session).
- **Profile**: Performance, Balanced, High quality, Maximum quality (and Custom as soon as an option is changed).
- **Scaling** (bicubic / MetalFX spatial / FSR 1), **FSR level**, **sharpness** (bounded RCAS, active with every mode), **artifact reduction**, **flat-area denoise**, **temporal denoise**, **automatic HDR**, **detailed diagnostics**.
- **Local render** and **GPU passes per frame**: what the chain will do; **last in-game measurement**: real GPU time and resolutions of the last session.
- Image options apply live. Stream resolution and bitrate apply at the next connection.
- Migration: the former "Automatic" profile becomes the recommended profile, "Lowest latency" becomes Performance, a custom height becomes the closest preset below it.

## 5. In-game diagnostics

Enabled from the Video page (Advanced mode), it shows:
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

## 8. Output resolution, fused passes and per-Mac recommendation (December 2026)

### 8.1 Pipeline audit: where quality is lost

| Stage | Decided by | Finding |
|---|---|---|
| Console encoding | **Console / protocol** | Real-time encoder, 360p–1080p stream, bitrate set at connection. This is the main loss. DualStream can only ask for more bitrate (Maximum quality profile): no protocol parameter was changed. |
| Network | Network | A loss becomes a FEC-repaired or lost frame. No picture-quality loss as long as FEC copes. |
| Decoding | DualStream | Hardware VideoToolbox, 8- or 10-bit NV12, zero copy: lossless. |
| YUV→RGB conversion | DualStream | rgba16Float, the stream's own matrix, range and depth, chroma at the correct position (checked in December 2026): lossless. |
| Artifact filters | DualStream | Separate pass: a 16-bit 1080p texture written then read back. **Fused** into the conversion. |
| FSR 1 | DualStream | RCAS in a separate pass at output resolution: 66 MB written then read back at 4K. **Fused** into the display pass. |
| Sharpening | DualStream | Ignored with bicubic and MetalFX. **Available everywhere**, and bounded (no halo). |
| Resizes | DualStream | A single enlargement when the output matches the window (1:1 display). Two (upscaler then display bicubic) only when an output smaller than the window is chosen: this is inherent to that choice. |
| macOS scaling | macOS | On a Retina screen in a "scaled" mode, the desktop is rendered larger than the panel (2940×1912 for a 2560×1664 panel), then reduced by macOS. "Native" therefore means the desktop render size. Presets close to the panel (2560×1600) avoid computing pixels macOS throws away. |
| Temporal upscalers | Protocol | Temporal MetalFX and FSR 2/3 need depth and motion vectors, absent from the stream: not used. Two upscalers are never chained. |

### 8.2 What changed

- **Output resolution** (section 4). The render fits inside the chosen output and keeps 16:9: a 2560×1600 output shows a 2560×1440 picture. It is never larger than the picture shown.
- **Per-Mac recommendation**. Starting points:
  - MacBook Air M1/M2: 1080p, Balanced;
  - MacBook Air M3 and newer: 1440p/1600p, High quality;
  - MacBook Pro, Pro/Max/Ultra chips or 14+ GPU cores: native;
  - 10–13 GPU cores: 1440p;
  - other or unknown GPUs: 1080p;
  - 8 GB of memory: 1440p at most.

  Measurement then takes precedence. With the automatic resolution, if the GPU exceeds 80 % of a refresh period **and** at least one frame in ten is dropped for 3 s in a row, the output steps down one preset during the session. That ceiling is remembered, then tried again at the first game after 1 day (2, 4, 8 days… 30 at most if it comes back); "Forget this measurement" clears it. The resolution never steps back up mid-session (no oscillation), and an output chosen by hand is never changed.
- **Four profiles** that really change the chain:

  | Profile | GPU passes | Enlargement | Filters | Sharpness | Auto bitrate |
  |---|---|---|---|---|---|
  | Performance | 2 | bicubic in the display pass | none | 30 % | normal; auto output one step below the recommendation |
  | Balanced | 3 | FSR 1 | none | 30 % | normal |
  | High quality | 3 | FSR 1 | none (since December 2026, see below) | 50 % | normal |
  | Maximum quality | 3 | FSR 1 | artifacts low (fused) | 50 % | 26 Mbps Wi-Fi / 40 Mbps Ethernet (PS5) |

  MetalFX spatial and denoise remain manual choices: the measurements below show no fidelity gain for them.
- **Fused passes**:
  - conversion, artifact reduction and denoise in one kernel (16×16 tile with a 2 px apron in threadgroup memory);
  - RCAS in the display pass (exact at 1:1, otherwise around the resampled value);
  - FSR 1 now runs only EASU in its own pass.

  A test checks that the fused kernel matches the two separate passes (difference below 0.002). If a GPU cannot run 256 threads of this kernel, the two-pass version is used.
- **Halo-free sharpening**. RCAS alone only avoids clipping: a test measured a 0.4 % (of full scale) overshoot at maximum sharpness. The result is now bounded to its 5 neighbouring pixels, and a test checks it.
- **Flat-area denoise** (new, manual). It runs in the same kernel and only acts where the neighbourhood is nearly flat.
- **In-game diagnostics**:
  - source → render (upscaler actually used) → screen, and the chosen output;
  - filters, sharpness and pass count;
  - GPU time of processed frames and average, refresh period;
  - whole-system GPU utilisation (driver statistics, not DualStream alone);
  - any automatic step-down, with its reason.

### 8.3 Measurements (MacBook Air 13" M3, 8-core GPU, macOS 27, offline bench)

Bench: `DS_BENCH=1 swift test -c release -Xswiftc -enable-testing --filter VideoQualityBenchmarkTests`.

Protocol:
- **Reference**: 2560×1440. A macOS photo (Sonoma) with added UI text, thin lines and a fine procedural texture. The content is **synthetic and deterministic**, because the photo alone is too smooth to produce artifacts.
- **Sequence**: 90-frame pan at 6 px per frame, reduced to 1920×1080.
- **Encoding**: real-time VideoToolbox HEVC at 5, 16 and 50 Mbps, then decoded to NV12 as in the app.
- **Processing and comparison**: the Metal chain enlarges each frame to 2560×1440 (bgr10a2 output), then PSNR and SSIM are measured on luma against the reference.
- **GPU time**: median of 150 frames per chain, chains interleaved, 3 runs. The spread between runs is under 3 %.

**GPU time per frame, 1080p source (ms, before → after)**

| Output | Bicubic | FSR 1 | FSR 1 + artifacts | MetalFX |
|---|---|---|---|---|
| 1920×1080 | 0.59 → 0.59 | 0.59 → 0.65 (*) | 1.70 → 1.71 | 0.59 → 0.59 |
| 2560×1440 / 2560×1600 | 0.82 → 0.82 | **2.53 → 1.97** | **3.66 → 3.03** | 1.67 → 1.68 |
| 2880×1800 | 0.92 → 0.94 | **3.10 → 2.40** | **4.27 → 3.48** | 2.01 → 2.03 |
| 3200×1800 | 1.05 → 1.07 | **3.75 → 2.88** | **4.93 → 3.98** | 2.40 → 2.40 |
| 3840×2160 | 1.36 → 1.39 | **5.35 → 3.99** | **6.65 → 5.14** | 3.29 → 3.28 |

(*) At 1080p on 1080p, RCAS sharpening now also applies at 1:1 (before, it only existed with an enlargement).

- **FSR 1: 22–25 % less GPU time** thanks to fused RCAS, with identical fidelity.
- Sharpening added where it did not exist: +0.3 ms at 1440p, +0.7 ms at 4K (bicubic or MetalFX).
- Fused conversion + filter kernel vs two passes (same run, interleaved): **1.39 vs 1.45 ms at 1080p (−4 %)**. The gain is small, because the conversion is redone on each tile's apron.

**Fidelity 1080p → 2560×1440 (luma PSNR in dB / luma SSIM), after**

| Chain | 5 Mbps | 16 Mbps | 50 Mbps |
|---|---|---|---|
| Bicubic | 33.34 / 0.9389 | 34.76 / 0.9690 | 35.14 / 0.9759 |
| Bicubic + 50 % sharpness | 33.38 / 0.9396 | 34.81 / 0.9690 | 35.21 / 0.9760 |
| FSR 1 (50 % RCAS) | **33.48** / 0.9391 | **34.92** / 0.9683 | **35.31** / 0.9750 |
| FSR 1 + artifacts low | 33.48 / 0.9387 | 34.91 / 0.9678 | 35.30 / 0.9745 |
| FSR 1 + artifacts + denoise low | 33.47 / 0.9381 | 34.90 / 0.9673 | 35.28 / 0.9741 |
| MetalFX spatial | 33.03 / 0.9311 | 34.11 / 0.9560 | 34.40 / 0.9619 |
| MetalFX + 30 % sharpness | 32.86 / 0.9270 | 33.80 / 0.9503 | 34.05 / 0.9558 |

Before the changes: the same values within ±0.01 dB for bicubic, FSR 1 and MetalFX without sharpening. Bounded RCAS does not change fidelity.

Honest reading:
- **FSR 1 is the most faithful enlargement measured**, and bicubic has the best SSIM. **MetalFX spatial is the least faithful** (−0.4 to −0.9 dB) but cheaper than FSR 1. Its sharpening may look pleasant, which PSNR and SSIM do not measure, so it stays offered without being imposed.
- **Artifact reduction and denoise bring nothing measurable on this clip**: SSIM drops very slightly. It costs +1.05 ms per 1080p frame on an M3, so it was removed from High quality (December 2026). It stays in Maximum quality and as a manual setting, for heavily compressed streams. Denoise stays manual.
- **Bitrate dominates**: going from 5 to 16 Mbps gives +1.4 dB, far more than any filter.
- On this M3, every chain stays under 5.2 ms at 4K, less than a third of a 60 Hz refresh.

### 8.4 Limits

- **No real PS5/PS4 session tested**: automatic step-down, in-game GPU utilisation, external screens, hot screen changes and sleep have only run in unit tests. These code paths exist, but have not been observed in game.
- **Only an M3 (8 GPU cores) was measured**. Recommendations for M1, M2, M4 and Pro/Max chips are starting points. In-game measurement corrects them downwards, never upwards.
- **The GPU utilisation shown is whole-system** (driver statistic), not DualStream alone.
- **The settings screen was not checked visually**: the code compiles and the logic is tested, but launching the app would have modified the user's real settings.
- **HDR10** (AVSampleBufferDisplayLayer path): none of these treatments apply, unchanged.
