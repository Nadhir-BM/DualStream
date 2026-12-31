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
- **FSR 2/3 and temporal MetalFX** need the game engine's depth and motion vectors. A video stream does not carry them, so only single-picture upscalers can be used: **FSR 1**, **MetalFX spatial** and, on macOS 26, **Apple's AI** (section 9). Nothing is faked.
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
                 3a. dsEdges: staircase of the edges smoothed along them (section 11)
                 3b. dsDetail (option): stronger textures and relief, before the enlargement
                 4. FSR 1 EASU + RCAS with FSR_RCAS_DENOISE, or MetalFX spatial
                    target = chosen output resolution (up to 2× the window), stream × FSR factor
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
- **Output resolution**: Automatic (the recommendation), Screen native, 1280×720, 1920×1080, 2560×1440, 2560×1600, 2880×1800, 3200×1800, 3840×2160. Without an upscaler, only outputs that fit a connected screen are offered; with one, all of them are, up to 4K. And 16:10 outputs only when a 16:10 panel is connected. This is the render resolution on the Mac, never the stream's.
- **Stream received from the console**: the resolution and codec actually received (live session or last session).
- **Profile**: Performance, Balanced, High quality, Maximum quality (and Custom as soon as an option is changed).
- **Scaling** (bicubic / MetalFX spatial / FSR 1 / Apple AI), **details**, **FSR level**, **sharpness** (bounded RCAS, active with every mode), **artifact reduction**, **flat-area denoise**, **temporal denoise**, **automatic HDR**, **detailed diagnostics**.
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

- **Output resolution** (section 4). The render fits inside the chosen output and keeps 16:9: a 2560×1600 output shows a 2560×1440 picture. With an upscaler it can exceed the picture shown (up to 2×) and is then reduced for display.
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
  | Balanced | 5 | FSR 1 | details 30 % | 30 % | normal |
  | High quality | 5 | FSR 1 | details 50 % | 50 % | normal |
  | Maximum quality | 5 | Apple AI (MetalFX during frame generation) | details 20 %; artifacts low with MetalFX | 20 % | 26 Mbps Wi-Fi / 40 Mbps Ethernet (PS5) |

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
- **Artifact reduction and denoise bring nothing measurable on this clip**: SSIM drops very slightly. It costs +1.05 ms per 1080p frame on an M3, so it was removed from High quality (December 2026). It does not apply to pictures enlarged by the AI and stays as a manual setting, for heavily compressed streams. Denoise stays manual.
- **Bitrate dominates**: going from 5 to 16 Mbps gives +1.4 dB, far more than any filter.
- On this M3, every chain stays under 5.2 ms at 4K, less than a third of a 60 Hz refresh.

### 8.4 Limits

- **No real PS5/PS4 session tested**: automatic step-down, in-game GPU utilisation, external screens, hot screen changes and sleep have only run in unit tests. These code paths exist, but have not been observed in game.
- **Only an M3 (8 GPU cores) was measured**. Recommendations for M1, M2, M4 and Pro/Max chips are starting points. In-game measurement corrects them downwards, never upwards.
- **The GPU utilisation shown is whole-system** (driver statistic), not DualStream alone.
- **HDR10** (AVSampleBufferDisplayLayer path): none of these treatments apply, unchanged.

## 9. Apple AI and details (29 December 2026)

- **Apple AI** (`NeuralUpscaler`, `VTLowLatencySuperResolutionScaler`, macOS 26): enlarges each frame on the Neural Engine. It does not accept 1080p in one piece: the frame is cut into two 992×1088 tiles, enlarged ×1.5 and joined into 2880×1620. FSR 1 covers the rest up to 4K.
- **Details** (`dsDetail`): strengthens textures and relief before the enlargement, with no halo on strong edges.
- **Fallback**: if the AI misses its time budget three times in a row, it pauses and MetalFX takes over. During frame generation, MetalFX is always used: both together take 29 to 31 ms out of 33 at 30 FPS, with peaks at 49.

Measured on a real GTA VI clip, MacBook Air M3:

| 2560×1440 output | Local contrast compared with "off" (sharpening raises it too) | Measured on-screen delay |
|---|---|---|
| Previous FSR 1 | +4 % | not measured |
| High quality (FSR 1 + details) | +38 to 39 % | 36 to 38 ms |
| Maximum quality (AI, 20 % details and sharpness) | +42 to 44 % | 51 to 68 ms (69 to 73 ms at 4K) |

- **Fidelity**: on a 540p → 1080p round trip, the AI has a lower PSNR (34.92 dB) than FSR 1 (36.70 dB). It recreates plausible detail, it does not recover the original. It is judged better by eye, not by PSNR.
- **Not tested**: a real PS5/PS4 session, an external 4K screen, chips other than the M3.

## 10. MetalFX and generated frames (29 December 2026)

Ten scenes of a real GTA VI clip, MacBook Air M3. "Detail": fineness compared with the real picture (100 % = identical, above = exaggerated edges).

- **MetalFX** now computes the picture a quarter larger than asked (4K at most), then the final draw reduces it. Asked directly for the right size, it sharpened too much. At 4K there is no room to go larger: nothing changes.

| Enlargement | 810p → 1080p | 540p → 1080p |
|---|---|---|
| FSR 1 | 45.28 dB, detail 100 % | 40.89 dB, detail 85 % |
| MetalFX before | 42.51 dB, detail 132 % | 39.91 dB, detail 110 % |
| MetalFX now | 44.87 dB, detail 106 % | 40.79 dB, detail 90 % |

  Half as large again gives 0.4 dB more, but the wait at 30 FPS went from 9 to 17 ms: rejected. These measurements replace the MetalFX ones in the earlier sections.
- **Safeguard**: when a picture takes more than 70 % of a refresh, 30 pictures in a row, MetalFX goes back to the size asked for until the end of the session, before the app has to lower the resolution.
- **Apple engine**: its frames kept 81 % of the detail of the game's (72 % at ×3). One picture out of two was softer. Their detail is strengthened during colour conversion, with no extra pass and never past the neighbouring pixels: 98 % at ×2, 97 to 99 % at ×3, 96 to 101 % at ×4.
- **Motion Flow**: where several motions meet, their versions are mixed according to how well the two frames agree. Fewer jagged seams (SSIM 0.908 → 0.913), but a slightly softer picture (detail 88 → 81 %). The minimap can still appear twice, more faintly. The Apple engine remains clearly better (29.96 against 27.95 dB).
- **Tried and rejected**: mixing Apple and Motion Flow frames, freezing still areas, detecting the interface over several frames. No gain.
- **Not tested**: real PS5/PS4 session, 120 Hz screen, chips other than the M3.

## 11. Edges (30 December 2026)

- **`dsEdges`**: each slanted edge is averaged along its length, never across it, before the enlargement. This is not sharpening. Corners, letters, foliage and straight lines are left alone. Active with FSR 1 and MetalFX; Apple's AI already smooths edges.
- **Measured** (three GTA VI scenes, MetalFX, 2560×1440): staircase −27 to −31 %, crispness across −5 %, +0.7 ms of GPU per frame on an M3 (4.8 → 5.5 ms, median at 60 frames/s).
- **Not tested**: a real PS5/PS4 session.

## 12. Less work for the GPU (30 December 2026)

On a MacBook Air M3, 1080p 30 → 60 frames/s with the Apple engine, MetalFX at 2560×1440. No setting or filter removed.

| Step (GPU time) | Before | After |
|---|---|---|
| Top and bottom bands of Apple's frames (two per frame) | 3.04 ms | 1.12 ms |
| Scene change detection | 0.78 ms | 0.38 ms |
| Conversion and artifact filter, game frame | 1.17 ms | 0.86 ms |
| Conversion, added frame | 0.53 ms | 0.31 ms |
| **Total for two displayed pictures** | **12.3 ms** | **9.5 ms (−23 %)** |

- **Bands**: only the 20 and 32 lines used are computed, instead of 256 (`neededLines`).
- **Scene change**: the brightness comes straight from the decoded frame, with no colour conversion. 59 identical answers out of 59.
- **Conversion**: colours are read once per block of 16×16 pixels. The filter stops where it would have changed nothing.
- **GPU power** at the pace of the game, without the Mac's idle power: about 1.1 → 0.86 W (medians of seven and eight measurements).
- **Picture**: conversion within 2/1023. Final picture: PSNR of 59 to 62 dB against the former one, at most 0.4 % of the pixels change by more than one level out of 255.
- **Not tested**: a real PS5/PS4 session, how long before the Mac gets hot.

## 13. DualStream super resolution and smoothness (30 December 2026)

- **Network** (`SuperResolutionNetwork`, 2,632 weights): reads the brightness and computes what to add to a plain enlargement, at twice the size. It runs on the GPU, added frames included, with no added delay. The Edges and Details passes (70 % of the setting) come first; it replaces MetalFX. Artifact reduction and denoise are ignored with it.
- **Fidelity**: seven GTA VI pictures not used for training, simulated 480×270 stream as soft as the real one, enlarged ×2 (trial network, 170 s of training, without Edges or Details): bicubic 32.2 dB, current MetalFX setting 32.8 dB, network 34.4 dB. The shipped network, trained longer, gains 0.06 dB more in training. On a synthetic drawing: 32.1 dB against 30.2 (MetalFX) and 29.5 (FSR 1).
- **Cost (M3, 1080p to 1440p)**: 3.2 ms per picture against 4.2. GPU power: 1.18 W against 1.31 W, less than the spread of the measurements: no more heat, no less either.
- **Added frames**: 98 % of the real ones' detail after the network; their crispness is raised by 15 % to come close to 100 %.
- **Smoothness** (30 FPS game doubled, real display, 16 s): when the window takes one more refresh, the buffer follows at once. Pictures thrown away: 17 to 34 before, 0 to 3 after (even arrival). "Internet" arrival: 1 (single run, large spread between runs).
- **Start**: a model slightly slow during the first second no longer removes the added frames; on the very first launch the pause lasts 1 s instead of 5.
- **Ruled out**: larger networks (no clear gain for 2 to 25 times the cost).
- **Not done**: HDR, Intel Macs. Profiles unchanged: the network is picked by hand.

### First real session (31 December 2026, GTA VI, PS5 over the internet, MacBook Air M3 charging)

| | MetalFX (version 1.0.9) | DualStream network |
|---|---|---|
| Length, average bitrate | 6 min 34, 16.5 Mbps | 14 min 27, 9.5 Mbps |
| Latency, average / p95 | 110 / 146 ms | 95 / 136 ms |
| Pictures thrown away per second, when not lightened | 1.8 | 1.3 |
| First heat alert | 3 min 11 | 3 min 52 |
| Time with a lightened picture | 27 % | 42 % |

Different scenes (almost half the bitrate with the network): neither latency nor smoothness proves a gain. **Heat is not solved**: an alert every 2 to 4 minutes, which turns off the upscaling and the added frames.

With a nearly empty battery (7 %), even plugged in, macOS slows the GPU down (12 ms per picture instead of 3 to 4, network and MetalFX alike). An automatic resolution lowered in that case now lasts for the current stream only.

### Heat: the effects go one by one (31 December 2026)

Power of the whole Mac, GTA VI clip 1080p 30 FPS to 1440p in full screen, MacBook Air M3 (two 11 s measurements; without added frames: four, one outlier at 10.0 W left out):

| Effects | Whole Mac |
|---|---|
| None | 6.0 and 6.1 W |
| DualStream network, no added frames | 7.3 to 7.7 W |
| MetalFX, no added frames | 7.1 W |
| Added frames, no upscaling | 9.0 W (added frames were paused in the other one, 8.3 W) |
| Everything (DualStream network and added frames) | 11.4 and 11.5 W |

- The added frames make up about three quarters of the cost of the effects. At the first alert they go alone: the upscaling stays.
- Still hot 4 minutes later, or a higher heat level: the other effects go too (`HeatStep`).
- They come back the other way, one step at a time, after at least one cool minute.
- **To check**: a long real session. Nothing proves yet that the first step is enough to cool the Mac down.

### Thrown-away pictures and a crash (31 December 2026)

Every real session threw 1 to 2 pictures away per second. Counters written at the end of each session ("Images jetées : …") say why: 471 of 486 in a 704 s session were two pictures due at the same refresh. The display itself was on time (15 late wakes, 5 ms at worst).

Cause: when the connection slips, every picture comes 20 to 80 ms later than before, and the buffer followed by 1 ms per picture only. One picture in two was lost meanwhile.

- After two late groups in a row, `FramePacer` now raises its delay at once by what is missing, and holds it for 5 s. As the smoothed clock follows the slip, the delay gives the same amount back.
- The first version did not give it back. In a real session (237 s, `test-fluide`) it threw away 0.5 picture per second, but latency averaged 124.5 ms, against 100 to 111 before: the slip was counted twice.
- "Very stable" pacing: the delay may reach 150 ms instead of 120.

| Arrival times recorded in a real session (109 s), replayed | Before | After |
|---|---|---|
| Pictures thrown away | 156 | 26 |
| Refreshes with a repeated picture | 201 | 71 |
| Average latency (simulated) | 106.5 ms | 102.3 ms |

These are simulated figures, from one recording (four harder variants of it agree: less latency than before, about a third of the losses): **a long real session with the final version is still to be measured.** A short one (89 s, `test-fluide2`): 0.5 picture thrown away per second, 33 ms in the buffer instead of 49, 116 ms in all with a slower reception (20 ms instead of 13).

The thread that draws also asks for real-time scheduling, as audio threads do. The sessions do not show that it was needed.

Crash fixed: when a stream closed while the GPU was finishing its last picture, the CoreVideo texture cache could go before its textures (`GPUHold` now keeps it). Seen once, in `testResetWhileDrawing`.

### Less work for the same picture (31 December 2026)

The whole picture chain read again, on a MacBook Air M3 with the GTA VI clip, 1080p at 30 FPS. No setting removed, no quality given up on purpose.

| Time per picture | Before | After |
|---|---|---|
| Motion Flow (30 → 60) | 9.56 ms | 6.35 ms (−34%) |
| Motion Flow (×4) | 12.6 ms | 9.35 ms (−26%) |
| Motion Predict | 8.4 ms | 5.1 ms (−38%) |
| Apple engine, generation delay | 14.6 to 15.0 ms | 14.3 ms |
| DualStream network | 2.17 ms | 2.08 ms (−4%) |

MetalFX and FSR 1 are unchanged: nothing to remove without touching the picture.

**Picture**: 15 modes out of 15 match the old code bit for bit (every upscaler, Motion Flow, Motion Predict). Apple engine: 77.2 dB, 1 level out of 255 apart at most, on 0.13% of the values.

**Whole Mac**, full screen, Apple engine 30 → 60 and DualStream network (5 runs before, 4 after, leaving out those where other programs were loading the Mac):

| | Before | After |
|---|---|---|
| Processor used by DualStream | 34.8% of a core | 27.3% (−22%) |
| Whole Mac | 10.8 W (10.6 to 11.2) | 10.6 W (10.4 to 10.8) |
| Buffer | 76 to 101 ms | 77 to 102 ms |

**Still picture** (pause, menu, fixed screen): the new code no longer makes pictures between two equal ones, nor processes the same picture again. Whole Mac: 10.9 W before (a second run gave 11.5 W while other programs were busy), 5.0 to 5.2 W after; processor 34%, then 8.5%. Measured with one picture repeated exactly: in a real stream, a pause whose background still moves does not get this gain.

- **Runs with Motion Flow**: 10.0 and 12.3 W before, 9.3 and 10.0 W after. **Motion Predict**: 7.4 W before, 6.8 W after (one run each).
- **Apple engine**: its added pictures cost about 4 W for the whole Mac, about 2.6 W of it for Apple's own model, which DualStream cannot make lighter. While the picture moves, **the gain on heat is therefore small with this engine**.
- **Receiving**: the network loop no longer wakes 500 times a second when nothing is pending. A packet still wakes it at once.
- **Windows**: the home page waves run at 20 pictures per second and stop while another app is in front (6.5% of a core, then about 0). Three blurs over the game are now plain dark fills. The statistics curve is redrawn 30 times a second instead of 60.

**First real session** (GTA VI, PS5 over the internet, 417 s, `test-optimise`), against a morning session with the same settings (704 s):

| | 09:32, before | 14:06, after |
|---|---|---|
| Heat alert | at 10 min 41 | none in 6 min 57 |
| Pictures thrown away per second | 0.69 | 0.42 |
| Average latency / p95 | 100 / 122 ms | 105 / 131 ms |
| Average latency without receiving | 94 ms | 96 ms |
| Average bitrate received | 7.5 Mbps | 10.7 Mbps |

Fewer pictures thrown away comes at least partly from the buffer fixed just before (0.53 per second with `test-fluide2`, over 89 s). For heat, **nothing is proven**: the session was too short, on a Mac just out of sleep and on battery. Two morning sessions of 6 to 7 min, with MetalFX, had no alert either. **To do again**: 15 to 20 min.

**Heat test** (GTA VI clip decoded live, 10.8 Mbps, full screen, Apple engine and DualStream network, `HeatStep` rule on, Mac on battery): 17 min 26 without any alert, stopped by hand. Whole Mac steady at 12.7 W, screen included. 9 pictures thrown away in the first 16 minutes, then one hiccup of unknown cause (62 in 20 s).

**Charging the battery is the most likely cause of the alerts.** Every session of 31 December with an alert was played plugged in, with the battery charging (from 2% at night, 50 to 84% in the morning). On battery, none: four morning sessions with the old code (18 min in all, between 9:02 and 9:26), the one at 14:06, and this test. So the absence of an alert does not prove the effect of the new code. This is a correlation: **the same test while charging is still to be done.**

**Advice added** (`adviseUnplugging`): Mac hot, battery charging and at 40% or more, DualStream suggests unplugging, once per game, without touching the picture. Below 40%, nothing: unplugged, about 50 minutes at most would be left before 20%. Same explanation in the performance panel and in Settings › General.

**Second real session** (14:48, 383 s, `test-conseil`, on battery): no alert, so no advice. Latency 119 / 153 ms (average / p95), 107 ms without receiving, against 96 ms at 14:06: the network was less steady (receiving p99 at 39 ms against 30) and the buffer went from 37 to 47 ms. 0.55 picture thrown away per second. The advice has still not been seen in a real session.
