# MetalDuck

A macOS menu-bar app that captures any game window or display via **ScreenCaptureKit** and applies **real-time frame interpolation** (e.g. 30 fps → 60+ fps) using Apple's on-device VideoToolbox ML models (`VTLowLatencyFrameInterpolation`). The output is rendered as a transparent, click-through overlay that sits precisely on top of the original window — no game modifications required.

## Features

- **Frame interpolation** — doubles (or triples/quadruples) the frame rate of any window using Apple's VideoToolbox neural interpolation model, with optional **2× spatial upscale** interpolation mode where supported
- **Automatic capture FPS** — optionally adapts capture rate to the source window's frame rate instead of a fixed FPS cap
- **Transparent overlay** — borderless, click-through window rendered with `AVSampleBufferVideoRenderer.Receiver` + `AVSampleBufferRenderSynchronizer` on macOS 27 (and `AVSampleBufferDisplayLayer` + `CMTimebase` on macOS 26) so the game remains fully interactive underneath
- **Auto-fallback & throughput step-down** — queries OS processing limits on macOS 27, falls back on unsupported resolutions, and automatically steps down processing resolution for the current session if processing falls behind capture
- **Debug HUD & render metrics** — optional on-screen HUD displaying live FPS, processing resolution, and `AVVideoPerformanceMetrics` (dropped frames, deadline delay, optimized compositing %, corrupted frames)
- **Persistent preferences** — saves capture, interpolation, and HUD settings across launches
- **Device diagnostics** — built-in diagnostics runner that tests model capabilities on your chip, checks screen recording availability, and generates a markdown report for GitHub issues
- **Menu bar app & content picker** — lives in the menu bar with no Dock icon and uses `SCContentSharingPicker` to visually select any window or display

## Requirements

| Requirement | Minimum |
|---|---|
| macOS | 26.0 |
| Xcode | 27.0 (builds against the macOS 27 SDK) |

> Frame interpolation uses `VTLowLatencyFrameInterpolation`, available on Apple Silicon. On macOS 27 the app queries live OS processing limits before starting the model; on macOS 26 it uses the bundled compatibility database and runtime fallback. On an M1 Pro, macOS 26 supports up to **720p**, while macOS 27.2 advertises and produced frames at **1080p** in synthetic tests (see `docs/validation/`), with automatic throughput step-down protecting sustained FPS.

## Build

```bash
cd MetalDuck
xcodebuild build -scheme MetalDuck -destination 'platform=macOS'
```

Or open `MetalDuck/MetalDuck.xcodeproj` in Xcode and press **Run**.

### Permissions

On first launch MetalDuck will request **Screen Recording** permission. Grant it in **System Settings → Privacy & Security → Screen Recording**. On macOS 27, MetalDuck also respects Screen Time / device management availability reported by `SCContentSharingPicker`.

## Usage

1. Launch MetalDuck — a videogame controller icon appears in the menu bar.
2. Click the icon → **Preferences** to configure capture FPS (manual or Auto), processing mode, resolution, multiplier, and HUD visibility. Settings persist automatically across launches.
3. Click **Start Capture** in the menu (if no target is selected yet, the content picker opens automatically) — the overlay appears on top of your window.
4. To stop, click the menu bar icon → **Stop Capture** (or stop from the macOS menu bar sharing indicator).

### Processing Resolutions

| Resolution | Dimensions | M1 Pro (macOS 26) | M1 Pro (macOS 27) |
|---|---|---|---|
| 360p | 640 × 360 | Supported | Supported |
| 720p | 1280 × 720 | Supported | Supported |
| 1080p | 1920 × 1080 | Unsupported (auto-fallback) | Advertised (auto steps down if too slow) |
| 1440p | 2560 × 1440 | Unsupported (auto-fallback) | Skipped via OS limits |

If a model fails to load within five seconds, MetalDuck tries a lower resolution. With **Lower Resolution Automatically** enabled, it also checks each 30-frame window after a 10-frame warmup. It lowers resolution for the session if the median processing time exceeds the frame interval, or if it reaches 85% of that interval and at least 24 inputs were already one interval old. Saved preferences stay unchanged. If the HUD reports overload at 360p, try a lower capture rate or multiplier.

### Frame timing and the debug HUD

MetalDuck schedules each interpolation batch on one continuous timeline with a minimum 10 ms lead. This gives the renderer time to accept the first frame. The trade-off is extra presentation latency. When work finishes in a burst, the scheduler allows at most one extra input interval (capped at 33 ms) before skipping older outputs.

**Input** measures frames consumed by the app. **Submitted** measures outputs sent for presentation. The HUD separates losses at each stage.

| Counter | What it counts |
|---|---|
| Capture | Complete inputs displaced from the two-frame capture buffer while processing was busy |
| Processing | Generated outputs skipped to keep the presentation timeline bounded |
| Queue | Pending output evictions or samples rejected before reaching the renderer |
| Render | Drops reported by AVFoundation |

A capture drop can affect several generated frames. Read these counters separately. Check visibility when interpreting renderer metrics, since a covered overlay can report zero drops.

## Architecture

```
SCStream (+ CaptureStreamDelegate)
  └─ AsyncThrowingStream<CapturedFrame>   (CaptureSession)
       └─ AppCoordinator
            └─ RealTimeFrameInterpolation  (actor, zero-copy output, optional)
                 └─ OverlayManager.enqueueBatch()
                      ├─ macOS 27: AVSampleBufferVideoRenderer.Receiver + RenderSynchronizer
                      └─ macOS 26: AVSampleBufferDisplayLayer + CMTimebase
```

**Key components:**

| File | Role |
|---|---|
| `App/AppCoordinator.swift` | Central singleton — owns capture, interpolation, overlay, and settings |
| `Capture/CaptureFrameHandoff.swift` | Bounds waiting input and counts capture buffer drops |
| `Capture/CaptureSession.swift` | `SCStream` → `AsyncThrowingStream<CapturedFrame>` |
| `Capture/CaptureStreamDelegate.swift` | Handles external `SCStream` stops and errors cleanly |
| `Metal/RealTimeFrameInterpolation.swift` | `VTLowLatencyFrameInterpolation` actor (zero-copy destination buffers) |
| `Metal/VideoProcessingCapabilities.swift` | Live macOS 27 VideoToolbox capability queries |
| `Models/FramePacing.swift` | Schedules batches on the renderer clock and bounds presentation delay |
| `Models/InterpolationThroughputMonitor.swift` | Detects slow interpolation windows and triggers session step-down |
| `Overlay/OverlayManager.swift` | Borderless `NSWindow`, HUD metrics, and macOS 26/27 presentation |
| `Overlay/ReceiverFramePresenter.swift` | macOS 27 `AVSampleBufferVideoRenderer.Receiver` presenter + bounded queue |
| `Overlay/VideoPerformanceSummary.swift` | Formats `AVVideoPerformanceMetrics` for the debug HUD |
| `Services/SettingsStore.swift` | `UserDefaults` persistence for capture, upscale, and HUD settings |
| `Diagnostics/DiagnosticsRunner.swift` | Device capability tests + markdown report generator |
| `Models/DeviceCapabilityDatabase.swift` | Community-sourced chip compatibility database (`DeviceCapabilities.json`) |

## Device Diagnostics

MetalDuck includes a diagnostics tool to map which processing resolutions work on your chip. Run it via **Preferences → Debug → Run Device Diagnostics**. It will:

1. Detect your chip, CPU cores, RAM, macOS version, and screen recording availability
2. Report OS-advertised limits (macOS 27) and test each `ProcessingResolution` with the VideoToolbox interpolation model
3. Query super-resolution scaler capabilities
4. Generate a markdown report you can paste into a GitHub issue

This helps build the community compatibility database (`Resources/DeviceCapabilities.json`, currently covering 14 Apple Silicon chips).

## Contributing Compatibility Data

If you run the diagnostics on a chip that isn't in the database yet, please [open a GitHub issue](../../issues/new) and paste the generated report. This data improves the resolution recommendations shown in Preferences for all users.

## Known Limitations

- Capture is fixed at **1920×1080** regardless of the target window size — some system APIs return incorrect dimensions for game windows.
- SCStream's capture buffer contains ~3% black padding on the right edge; MetalDuck clips this automatically using the content-width ratio computed on the first frame.
- On macOS 26, super-resolution (`VTLowLatencySuperResolutionScaler`) is limited to 2× upscale at inputs ≤ 960×540; macOS 27 expands limits on supported hardware (e.g. up to 1280×1280 at 1.5× on M1 Pro / M4).
- Multipliers above 2× may introduce latency or quality artifacts; 2× is recommended.
