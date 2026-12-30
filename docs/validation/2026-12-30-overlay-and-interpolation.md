# Overlay tracking and interpolation on M1 Pro

Tested on macOS 27.3 with Xcode 27.3, starting from `v0.2` at `6e5dcb7`.
The measurements below include the local overlay fix unless marked otherwise.

## Window tracking

A separate AppKit process ran a paddle game with two automated players and a
same-level child window. A temporary integration test supplied the game's
single-window filter to the real coordinator, capture manager, VideoToolbox
interpolator and receiver. It counted calls to the window orderer while still
performing the requested ordering.

The original implementation reordered the overlay 241 times in four seconds
because AppKit kept the child between the game and the overlay. With one
WindowServer snapshot and the owner-aware check, there were zero reorder calls
in each of six steady four-second intervals. Raising the game caused one
corrective reorder. A foreground window stayed above the overlay. Resize,
hide, restore and quitting the game all passed. Capture ended without an error
or a leftover overlay.

The check treats intervening windows from the game's process as potential
children. The window list supplies ownership but does not establish parentage.

## Live capture at fixed 720p

Capture was 1920×1080 at a requested 30 fps. Spatial upscaling and automatic
resolution step-down were off. Each session warmed up for two seconds before
four seconds of measurement. The order was 4×, 3×, 2×, 2×, 3×, 4×.

| Multiplier | Original frames submitted per run | Total submitted per run | Renderer frame count deltas |
|---|---|---|---|
| 2× | 117, 117 | 234, 234 | 234, 236 |
| 3× | 118, 94 | 354, 282 | 354, 282 |
| 4× | 118, 117 | 472, 468 | 472, 468 |

Renderer metrics recorded zero drops and zero corrupt frames during these
intervals. Counters were sampled asynchronously, so interval boundaries can
differ. These totals do not establish physical display refresh or end-to-end
latency. The second 3× run processed only about 23.5 input frames per second.
In separate runs with automatic step-down enabled, 3× fell to 360p and 4×
sometimes did too. Keep 2× as the default.

### Separate motion check with automatic step-down enabled

After each four-second interval, the test sampled only the overlay window
with ScreenCaptureKit, with the HUD off. The bright ball moved across the
sampled frames at all three multipliers. This verifies changing video content
without judging smoothness. No images were saved.

| Multiplier | Renderer drops / total | Window lookup median | Window lookup p95 |
|---|---|---|---|
| 2× | 6 / 234 | 4.28 ms | 8.39 ms |
| 3× | 77 / 301 | 2.43 ms | 6.23 ms |
| 4× | 128 / 472 | 3.77 ms | 7.64 ms |

Each interval included 241 window lookups and no extra reorders. The
3× interval included a switch to 360p. No corrupt frames were reported.
These drops varied across runs. The measurements do not isolate the effect
of main-thread polling, system load or display cadence. Profile frame
deadlines on the target game and display before promising sustained 90 or
120 fps.

## [Issue #13](https://github.com/Lospi/MetalDuck/issues/13)

A separate VideoToolbox probe used identical 1280×720 moving luminance patches
at 12, 24 and 36 pixels per frame. It requested the same phases as MetalDuck,
warmed up for 30 pairs, then measured 150 consecutive pairs and 180 pairs
paced at 30 fps. Two passes ran in opposite order.

| Mode | Requested phases | Median per pair, unpaced | Median per pair, paced |
|---|---|---|---|
| 2× | ½ | 5.58–5.59 ms | 15.06–15.17 ms |
| 3× | ⅓, ⅔ | 27.88–28.13 ms | 28.80–28.89 ms |
| 4× | ¼, ½, ¾ | 16.70–16.87 ms | 21.33–21.53 ms |

All requested outputs arrived. One paced 2× pass had a 161.8 ms 95th
percentile, so the medians should not be used as latency guarantees.
Changing the 4× configuration count from three to two while keeping the
quarter phases gave 16.66–16.72 ms unpaced. There was no meaningful saving.

With thirds requested, matching the output images against the known motion
gave positions around 0.37 and 0.62 of the interval, even though the timestamps
specified thirds. This is consistent with quantization near ⅜ and ⅝ on this
system. The processor's internal algorithm is unknown. Changing the requested
phases to quarters would increase the motion error. Leave the phases unchanged.

The observed 3× processing cost exceeded 4×. The original M2 Pro power
report remains unverified. The accessible ANE counters returned no usable
data. Repeat with power telemetry on M2 Pro under a fixed input rate and
resolution before drawing conclusions about wattage. This run did not cover
macOS 26, full-screen Spaces, or a commercial game.
