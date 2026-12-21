<h1 align="center">
  <a href="https://mc-hamster.github.io/ReelMend/">
    <img src="docs/reelmend.svg" width="100%" alt="ReelMend — Offline video restoration for Mac. Open the interactive gallery.">
  </a>
</h1>

<h2 align="center"><a href="https://mc-hamster.github.io/ReelMend/">▶ Explore the interactive gallery</a></h2>

<p align="center">
  Compare <strong>A · Degraded input</strong>, <strong>B · ReelMend 2.0</strong> and <strong>C · Trailer or teaser reference</strong>.<br>
  Play nine scenes from three open films, step through frames, or drag the divider to see what changed.
</p>

<p align="center">
  <strong><a href="https://github.com/mc-hamster/ReelMend/releases/latest/download/ReelMend.zip">Download for Mac</a></strong>
  &nbsp; · &nbsp; <a href="https://github.com/mc-hamster/ReelMend/releases">Release notes</a>
  &nbsp; · &nbsp; <a href="#build-from-source">Build from source</a>
  &nbsp; · &nbsp; <a href="Source/README.md">User guide</a>
</p>

**ReelMend uses a clean view of the same scene to bring color back to a faded recording.** Give it a movie and a trailer, clip, or stills. It finds matching sequences, estimates what the camera lost, and uses aligned regions to recover color, texture, highlights, and shadows. Everything runs locally on Apple silicon.

> [!IMPORTANT]
> **Apple silicon · macOS 26 or later.** Download [ReelMend 2.0](https://github.com/mc-hamster/ReelMend/releases/tag/v2.0), unzip `ReelMend.zip`, and move the app to Applications. The app includes FFmpeg and the AI model. This release is ad-hoc signed and has not been notarized by Apple. macOS may block it from opening. You can also [build it locally](#build-from-source).

## Why a reference helps

Imagine a night scene where the camera turned a navy coat and a charcoal wall into nearly the same gray. Increasing saturation can intensify the color cast across the whole shot. A matching frame lets ReelMend measure how blue the coat was and how dark the wall stayed in the reference.

| Step | What ReelMend does |
| --- | --- |
| **Find the shot** | Compares shapes, edges, and brightness patterns even when the colors are wrong. The trailer can be in a different order or run at a different frame rate. |
| **Measure the difference** | Aligns each pair and samples corresponding areas. It avoids clipped highlights, deep shadows, and strong edges. It checks the correction on areas it set aside. |
| **Follow the scene** | Fades the correction as the picture changes. ReelMend checks other shots it held back, then sets separate brightness and color strengths for shadows, midtones, and highlights. |

**Your recording supplies the timeline and audio.** ReelMend 2.0 also borrows image information from the reference where alignment is strong. A trailer can have a different edit or creative grade. Check the matches before exporting.

## Reconstruction in 2.0

Auto measures the recording and the verified reference pairs to set five independent strengths. A zero means the measurement did not justify a correction. The amount applied varies by frame and region. Auto measures local blur and tests color accuracy on separate groups of frames.

| Control | What it uses |
| --- | --- |
| **Reference color** | Color differences in corresponding patches, with a local adjustment where the images align. |
| **Reference detail** | Fine luminance texture from matched regions. A measured blur correction can also help other shots. |
| **Highlight recovery** | Aligned image information where the recording approaches clipping. |
| **Shadow recovery** | Variations in the reference that remain visible in dark areas. |
| **Temporal recovery** | Motion-aligned frames immediately before and after the current picture. This works without a reference. |

Local detail and exposure recovery require the same scene. A reference cannot establish the original appearance of an unseen scene or restore information missing from every input. Keep reference files accessible during preview and export.

## Restore your first movie

1. **Choose the original.** Open a local movie or drop it into the window. MP4, MOV, MKV, and WebM are supported.
2. **Choose a color reference.** Pick a local trailer, clip, or stills showing the same shots. No timestamps needed. If you only have the recording, choose **Run Auto without a reference**.
3. **Check Auto.** Open **Review matches** to compare poses and framing. Uncheck a wrong pair to recalculate the colors. **View match** jumps to the corrected frame.
4. **Preview and export.** Watch a short preview, then save a new MP4. The default 10-bit HEVC export preserves finer gradations in SDR. H.264 and 8-bit HEVC are also available.

> [!TIP]
> In **Advanced editor**, toggle **Reconstruction** to compare reference processing, or set any individual slider to zero. **Auto levels** restores the five measured settings. If other scenes look too dark, turn off **Extend to other shots**.

## Fine-tune the picture

Auto samples the recording and selects starting values, including **AI detail** and **Local tone**. Open **Details** to see why. Use **Compare** to see all corrections together.

| What you see | What to try |
| --- | --- |
| The picture pulses or stripes drift across it | Use **Deflicker** for whole-frame changes and **Rolling bands** for moving stripes. Check both in a moving preview. |
| Blacks look gray or blue | Raise **Black point** until the haze recedes. Use **Neutral blacks** for a tint in dark areas. Watch for lost folds in clothing. |
| Faces look flat or lighting changes between shots | **Local tone** increases local contrast. **Scene depth** adapts contrast and shadow color as the lighting changes. |
| The overall color still looks off | Set **Exposure** and **Shadows** first. Then adjust **Warmth**, **Tint**, and **Saturation**. |
| Skies or walls break into bands of color | **Smooth color** estimates intermediate shades from nearby pixels and stable frames. Lower it if subtle color variations disappear. |
| Fine detail looks noisy or soft | Start with **Denoise**. Use **Sharpen** for existing edges and **AI detail** for estimated texture. Inspect faces and lettering at 2×. |
| The screen is tilted or the camera drifts | Set the four corners in **Crop & perspective**. Use **Stabilize** for small movements. Finish cropping before matching a reference. |

### AI detail at the original resolution

ReelMend runs an adapted **Real-ESRGAN General x4v3** model locally through Core ML. It blends predicted brightness detail into the cleaned picture. **Fast** analyzes a smaller image. **Full** examines native-resolution tiles and takes longer. Auto can choose zero when the footage is already sharp or too noisy.

The model can invent texture. Use **AI split** to examine faces, small print, and fabric. In **Preview**, switch AI off and on at the same timestamp to check motion. The separate **2× upscale** option changes output dimensions using bicubic resampling. AI detail works with it off.

## Build from source

Install Xcode on an Apple silicon Mac running macOS 26 or later. Download the [2.0 source archive](https://github.com/mc-hamster/ReelMend/releases/download/v2.0/ReelMend-2.0-source.zip) and run these commands from the extracted ReelMend folder.

```sh
bash Source/build.sh
open "build/ReelMend 2.0.app"
```

The standard build works offline. It also creates `build/ReelMend.zip`. The app uses Metal, Core ML, AVFoundation, and VideoToolbox. The bundled FFmpeg helper handles additional local formats.

[How matching works](Source/README.md#how-matching-works) · [Build and release guide](Source/DISTRIBUTION.md) · [Third-party notices](Source/THIRD-PARTY.txt)

## License

Copyright © 2026 ReelMend contributors. ReelMend is free software under the [GNU General Public License, version 3 only](LICENSE) (`GPL-3.0-only`). It comes without warranty.

The [Real-ESRGAN model](Source/Models/RealESRGAN-LICENSE.txt), [FFmpeg helper](Source/Vendor/FFmpeg/COPYING.LGPLv2.1), and [dav1d decoder](Source/Vendor/FFmpeg/dav1d-COPYING.txt) retain their own licenses.
