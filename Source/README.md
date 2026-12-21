# ReelMend 2.0

Native SwiftUI video restoration on Apple silicon, macOS 26 or later. The application ZIP is self-contained. Extract the whole app and copy it to Applications. No Homebrew, separate FFmpeg, Xcode or model download is needed to use ReelMend.

## Guided restoration

1. Click **Choose original movie…** or drop the local recording onto the first screen. For an MKV or WebM, leave enough space for a temporary MP4.
2. Click **Choose color reference…** and select a local SDR trailer, clip or stills that show the same shots. Dropping a file at this step selects it as a reference. To work from the recording alone, use **Run Auto without a reference**.
3. Auto starts immediately. It checks picture quality, matches frames and applies the correction. A feature-length recording may need several minutes to scan. The visual index stays in memory for further searches on the same recording and framing. A canceled or unsuccessful search preserves existing settings.
4. Use **Compare** to see all adjustments. **AI split** isolates the texture model. **Review matches** displays each recording and reference pair. Uncheck an incorrect pairing to recalculate the color fit, or press **View match** to jump to it. **Details** explains the automatic choices.
5. Choose **Export movie…** and save under a new MP4 filename. The default is HEVC Main 10 SDR with the first audio track if present. During export the viewer supports seeking, zoom, comparison and Help. Changes to render settings, opening a new source and starting other jobs are unavailable until completion. Cancel discards the unfinished file.
6. Select **Play movie** in ReelMend, **Show in Finder**, **Back to settings**, or **Restore another movie…**. New Restoration (⌘N) also clears the current session. Keep the originals for future sessions. The export uses the recording’s timing and sound. Matched regions can receive texture and tonal information from your reference.

### Advanced editor

Choose **Advanced editor** to access Auto (⇧⌘A), **Add Reference…** (⇧⌘R), framing, reconstruction and export options. Keep the reference available through the end of the export. A change to the crop clears the matches. Use **Replace…** to refit after major tone changes.

### Reconstruction

The wizard runs Auto, checks the motion in the source, and estimates the other four sliders when the reference matches. The strengths are upper limits for spatially varying, confidence-weighted corrections. Low evidence can produce zero. **Details** shows the recommended strengths and the union of eligible time windows. Coverage is an upper bound because only aligned regions within those windows qualify. Use **Auto levels** to restore the recommended values after a manual edit.

| Control | How Auto decides | What the renderer does |
| --- | --- | --- |
| Reference color | Checks how much the color fit improved reserved patches | Combines a fitted curve with an edge-aware grid of local color differences |
| Reference detail | Measures how much low-pass filtering brings the clean image closer to the recording | Transfers bounded brightness detail in aligned regions |
| Highlight recovery | Counts bright areas with useful variation and evidence of loss in the recording | Blends supported highlight information from the guide |
| Shadow recovery | Separately measures usable dark regions with different levels and local contrast | Recovers low-light variations without extending the donor image to unrelated shots |
| Temporal recovery | Weighs noise, softness, banding, flicker and the fraction of stable neighboring frames | Reprojects the previous and following recorded frames, with local motion and cut checks |

**Reconstruction** switches the four reference adjustments together. Temporal recovery remains independent. The still viewer uses adjacent frames for temporal recovery. A moving preview also uses motion history for the rolling-band filter and smooths aligned recovery signals within each verified sequence. **AI split** isolates the separate Core ML detail model.

When **Extend to other shots** is on, a validated shared color transform and a bounded inverse of the estimated blur can affect other scenes. The blur adjustment requires consistent evidence across multiple matches. No trailer textures, highlights or shadows are transferred to an unrelated part of the recording. A trailer may contain different effects or a different creative grade. Review each pair and check motion for ghost edges.

### Editing and undo

Returning from a manual adjustment in Advanced editor keeps your settings and goes straight to the export step. Use **Add a reference…** if needed. After export, picture, reference, audio and codec changes clear the completion screen while the saved MP4 stays on disk. Scrubbing and comparison controls do not clear it.

Undo Auto restores the earlier picture settings, crop, color fit, reference pairs, exclusions and mix. It preserves your current export options and Fast or Full selection. A failed seek returns the slider to the displayed frame. New seeks cancel older requests.

### Export and session lifetime

ReelMend checks the picture endpoint against the final presentation sample when a track has a single usable edit mapping and supports sample cursors. For ambiguous timings it uses the reported track range. The timeline follows the picture, while a full export can retain a longer audio track.

Export captures the input and settings once. AVFoundation, Core ML, Metal and file finalization run in an explicitly concurrent function. Scrubbing uses another reader and a separate monitor actor. The main actor receives progress messages associated with the active job. New sessions invalidate older preview tasks. Export writes a hidden partial file next to the destination and publishes only the finished MP4. Temporary preview cleanup excludes saved movies.

To open both files at launch, supply absolute paths to your local recording and reference.

```sh
open -n "../build/ReelMend 2.0.app" --args --source "/path/to/recording.mkv" --reference "/path/to/trailer.mp4"
```

### How matching works

* AVFoundation decodes the recording into timestamped luma samples. VisualIndex.swift compensates for orientation, projective framing and symmetric black bars. On a typical feature it indexes four samples per second, subject to a memory cap. The reference can be cut in a different order or use a different frame rate.
* Matching.swift uses Accelerate to compare normalized global and local contrast. It checks candidate geometry, gradients and neighboring timestamps. ReferenceMatcher.swift refines the best candidates using decoded presentation times within a short window. Each reference contributes up to 120 candidates before final verification. Repeated compositions, severe crops and very dark shots can defeat matching. Similarity reports a visual score, not a probability.
* The fit uses low-variance patches from the restored base and reference. Bright clipping, near-black pixels and high-contrast edges are excluded. The model is a regularized three-channel transform in log-odds space, with robust reweighting, separate limits for brightness and chroma and an error check on reserved patches. The fit skips AI texture and temporal filtering. Both the still and moving render paths apply the transform in Metal.
* The individual fit is weighted by visual similarity and proximity within seven seconds of a matched frame. A weaker common fit is offered only for at least four separate 12-second time bins. Three rounds of validation withhold entire bins. At least two thirds of tested pairs must improve by over 4%, with a median improvement above 10%. When accepted, a second calibration uses those held-out patches to choose distinct brightness and color strengths in four tonal ranges. The renderer transitions smoothly between ranges, limits sharpening at extreme levels and preserves faint shadow values above the recording’s black floor. Check unmatched scenes separately. Trailer mastering and lighting can differ from the intended release.

For matched scenes, a second Metal pass compares the graded result against aligned reference regions. It uses local patch means, rejects large discrepancies and interpolates with edge-aware weights. The separate texture pass transfers luminance residuals. In other scenes only the shared model, source and neighboring recording frames are available.

### Spatial and temporal checks

Reconstruction.swift grows each verified pair in both directions until timing or structure disagrees. It maps recorded sensor coordinates into the clean frame using the crop, margins, orientation and match transform. Restore.metal refines the alignment on a 12-pixel grid at multiple search scales. A return search, neighborhood coherence and per-frame support checks suppress unreliable locations. The guide is decoded at the required time, independent of frame rate. Original stills are limited to 3840 pixels on the longest side.

Capture calibration fits a sharp/blurred mixture in aligned patches. It estimates a compact model of exposure, color and blur. It does not train a neural network or produce HDR. Metal applies the local color residual after the reference curve, retaining detail in the source. The export worker reads one frame ahead and retains the previous sample and the prior recovery signal. This bounds memory independently of the movie duration apart from the capped search index and selected reference metadata.

## Building the app

Run the following from the Source directory on an Apple silicon Mac with Xcode installed.

```sh
bash build.sh
open "../build/ReelMend 2.0.app"
```

The Swift 6 build writes an ad-hoc signed app and `../build/ReelMend.zip`. Pass an absolute output directory to build.sh to change the destination. The Metal shader compiles locally at runtime. The icon is included and can be regenerated with `bash assets.sh`.

## Release and license

ReelMend is licensed under the [GNU General Public License, version 3 only](../LICENSE) (`GPL-3.0-only`). See [third-party notices](THIRD-PARTY.txt) for the model and converter licenses, attribution and modifications. The build places these notices and the full license texts in the app. The Help menu reveals the license and converter sources.

## Self-contained import

The app uses AVFoundation first. Extra formats such as MKV and WebM use the signed converter in Contents/Helpers/ffmpeg. The bundled helper accepts local files only and has no network protocols. ReelMend tries to copy the original picture stream into a temporary MP4 with AAC audio, then uses an H.264 VideoToolbox conversion if required. The temporary movie is removed at normal quit or when a different file is loaded. Make sure there is enough space for it.

Vendor/FFmpeg contains upstream sources with signatures and licenses plus the build recipe. Vendor/Prebuilt holds the verified arm64 binary used by normal offline app builds. The app never runs a system-installed converter. The app's Help menu reveals the bundled converter source and licenses. See the [release checklist](DISTRIBUTION.md) for packaging and signing.

## Still and playback color

The viewer copies the Metal-rendered BGRA bytes into a Core Graphics image tagged with the Core Media 709 profile. These bytes are already display-encoded. The original, restored, AI-off comparison, Vision input and Set levels picker share this interpretation. Small differences between the still and encoded video can result from compression, chroma subsampling and rounding.

## Color reconstruction and 10-bit export

SceneColor.swift analyzes the framed image on a 192 × 108 grid. It derives shadow bias from the darkest usable samples, limits its influence in saturated light, and adjusts the base black point, contrast and highlight response using the current histogram. The video path smooths the estimates within shots and resets after large histogram changes. A still or a preview starting in the middle of a shot may differ slightly from continuous playback because it lacks that history.

Smooth color combines guided pairs of nearby samples across multiple distances and suppresses chroma changes from quantization where the previous frame agrees. Near clipping, the shader estimates color only from compatible, less exposed neighbors. The optional reference pass runs after this stage. Fully clipped channels or missing hues cannot be recovered reliably.

The app defaults to HEVC Main 10 SDR. A 16-bit floating-point Metal render surface feeds a final Rec. 709 P010 conversion, with video-range 10-bit luma and 4:2:0 chroma. The reader decodes to 8-bit BGRA. The extra precision applies to computed gradations. The output is SDR. You can also choose 8-bit H.264 or HEVC.

## Tone calibration

Auto samples the selected picture after removing paired black margins. The lowest 1.2% and 5% brightness percentiles and the share of true blacks inform a clip-wide base black point. Two thirds of suitable reference shots must show an elevated floor. The Metal curve fixes both luminance endpoints and retains a positive shadow slope. Exposure uses a highlight shoulder, Local tone fades near black and white, and chroma is limited smoothly near the gamut boundary. Compare shows all changes. Auto switches to Restored for a geometric adjustment to avoid a misleading unaligned split.

Neutral blacks is optional. Automatic selection requires recurring color bias in at least three sampled sections with enough dark, smooth pixels. The slider reduces chroma near black, with less effect on strongly colored light. It leaves luminance unchanged. Use zero to keep intentional tint.

## Local AI

The source archive includes Models/Detail.mlpackage. The app builds and runs offline without Python. To reproduce the adaptation in an isolated build environment, use Python 3.12 with torch 2.8.0, coremltools 9.0 and NumPy 2.3.5. Run `python3 convert_model.py /path/to/realesr-general-x4v3.pth` on a working copy. Without an argument, this optional developer script retrieves the original checkpoint from the official release. It checks the digest before loading tensors. The Core ML compiler is invoked by build.sh.

Auto probes the neural model on a representative image from each usable burst, checks edge width and network response within the selected frame, and limits AI detail on noisy or already sharp footage. Shadow and highlight coverage within the same shots govern Local tone. These are clip-level starting values. Scene depth and Smooth color operate during rendering. Auto can select zero. Undo Auto restores the prior AI and tone values, and the Fast or Full preference is independent of the strength.

AI split compares two stills rendered with identical settings except for AI detail. When AI detail is nonzero the two-second motion preview renders paired temporary clips with matched timestamps. Export writes just the chosen result. Preview comparisons are removed when the preview closes.

AI detail is independent of output size. Fast computes predictions on a reduced image. Full combines native tiles with the wider context pass when the image is large enough. The model's original nearest-neighbor skip is rebased to a bilinear reference for smoother detail blending. Both retain the cleaned source raster and blend a limited luma residual. Core ML is restricted to CPU and GPU after a brightness error with automatic device selection. The network is a spatial GAN derivative with temporal smoothing in the app. It is not a multi-frame generative model. The Local tone adjustment works in SDR. No HDR master is reconstructed.

## Components

* Auto.swift runs the offline Auto scan over up to twelve evenly distributed bursts. It uses Metal statistics, motion estimates and Vision rectangle consensus to produce one editable tuning and crop.
* Model.swift contains movie metadata, display transforms, presets and projective mapping.
* BandScan.swift checks the frequency and direction of moving stripes. Neural.swift handles overlapping Core ML tiles.
* SceneColor.swift measures scene-dependent color and tone, with temporal stabilization.
* Tracking.swift estimates gain changes, row corrections and translation.
* Restore.metal and GPU.swift implement GPU measurement, temporal filtering, detail, tone and perspective.
* Media.swift handles import, native audio and video streams, bundled FFmpeg fallback, rendering and cancellation.
* Studio.swift owns main-actor state, Auto undo and level calibration. Wizard.swift implements the guided flow. Editor.swift and ReelMend.swift build the manual controls and native player.
