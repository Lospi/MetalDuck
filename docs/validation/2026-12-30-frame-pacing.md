# Frame pacing and overload checks on M1 Pro

Tested on macOS 27.3 with Xcode 27.3. The local checkout included the window
tracking changes from the earlier overlay validation. Each trial captured
a moving AppKit paddle game at 1920×1080. A temporary test host fed a window
filter to the real coordinator and read the renderer's performance counters.
The test copy's app sources matched the branch. The display reported a
120 Hz maximum. Instantaneous refresh and input-to-photon latency were
not measured.

## Renderer drops at a 30 fps capture target

Processing was fixed at 720p with automatic step-down disabled. Each session
warmed up for two seconds and measured four seconds. Only intervals with a
visible, unoccluded overlay at every check (roughly every 50 ms) qualify.
Each fraction gives AVFoundation drops over total renderer frames, pooled
by mode. Baselines come from the earlier investigation of the same game,
with the previous scheduling and capture policies. These were separate
sessions with varying system load.

| Multiplier | Prior schedule | New schedule | New visible intervals | Capture drops | Processing skips | Queue evictions |
|---|---|---|---|---|---|---|
| 2× | 10/234 | 0/232 | 1 | 0 | 0 | 0 |
| 3× | 91/645 | 6/696 | 2 | 1 | 0 | 0 |
| 4× | 377/1,404 | 20/1,402 | 3 | 0 | 0 | 0 |

At 4×, the three new intervals recorded 0/470, 15/464 and 5/468 drops.
During the earlier investigation, adding 10 ms to each original timestamp
alone left 130/1,392 drops. Combining that lead with a continuous timeline
also increased the prototype's median scheduling lead across all outputs
from 8–12 ms to 26–29 ms. Those lead measurements are from the prototype.

## Stress checks at a 60 fps capture target

The tests requested 720p with automatic resolution step-down enabled.
The visible 2× run recorded 21/436 renderer drops and no capture, processing
or queue losses. The 3× run with the HUD enabled reached 360p and still
discarded 173 waiting inputs. It recorded 18/120 renderer drops, 37 timed
batches and nine immediate presentations. The requested 180 fps at 3×
also exceeds this screen's maximum. Reducing resolution cannot guarantee
that the processor will sustain a given capture rate and multiplier.

Eight of ten final intervals passed the visibility filter. Two additional
2× intervals were briefly occluded. They recorded 2/230 renderer drops at
30 fps and 16/361 at 60 fps. Renderer counters can be misleading when the
overlay is covered. The HUD's capture, processing and queue counts are
cumulative per session. The counts above are differences over the measured
window. They cover different stages and should be read separately.

The 60 fps runs and 2× results are single observations. Repeat with sustained
commercial games, automatic capture rate, multiple display rates and the
macOS 26 renderer before drawing wider performance conclusions.
