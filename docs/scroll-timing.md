# Read a Mac scroll timing report

The Mac CI summary records the same session list, menu and reader twice on the runner’s display. **Suite** keeps any windows and views left by earlier tests. **Fresh** runs the measurement alone in a new process. Compare each group with its own history. Use the display rate printed in the report.

Read a downloaded `scroll-performance` artifact without launching Vapor.

```sh
python3 -IB scripts/scroll-report.py --require-pair scroll-performance.json
python3 -IB scripts/scroll-report.py before/*/scroll-performance.json
python3 -IB scripts/scroll-report.py after/*/scroll-performance.json
```

Use the same build configuration, display, workload and runner class for both sets. Alternate revisions across repeated runs. Keep a slow first pass. The command rejects a mixture of requested rates, incomplete main passes and broken sample pairs. Older artifacts can lack a fresh process. Use `--require-pair` to exclude an incomplete comparison.

- **First**, **Return** and **Updating** traverse the same list. **On edit** selects the 16 intervals immediately following headline changes during Updating. Do not add their counts a second time.
- **Menu** and **Menu with links** send wheel input through the native viewport. Look for work proportional to the number of visible rows. Preserve keyboard focus, hit targets, the visible reading position and the first input response.
- **84 sessions + 16 Missions** fills the tracked list. **100 sessions + 16 Missions** adds work beyond that limit. These probes share a deadline. Check how many completed before comparing their percentiles.
- **Late** counts intervals longer than one and a half frames. The CPU column counts late intervals in which the main thread used more than a frame’s time. Inspect layout, text and row binding in those cases. When CPU is low, check waits, event delivery and scheduling before attributing the delay.
- **Worst** keeps the largest interval across all runs. A median of the per-run peaks shows how often a similar delay recurs. A percentile on 16 edits can miss the most expensive edit.

These Debug measurements locate costly work. A 60 Hz display cannot qualify 120 Hz scrolling. On a dedicated high-refresh test Mac, repeat in a release build with a display capable of 120 Hz. Use Instruments to inspect delivered frames, hitches and input response. Record the build, display mode, visible workload and interruption. A passing structural check cannot establish a latency target.

For a headless check, run `python3 -IB scripts/test-scroll-report.py`. The opt-in XCTest window takes focus. Run that measurement only on a dedicated display or in CI.

## Follow a selection into the session reader

**Reader from selection** starts in a grid of 100 sessions. The test opens the first session and supplies a bound reply on the next display callback. **First wheel at** includes every callback until the reader has enough content to scroll and shows all eight chapter links and the linked reply. A long delay here can hide behind a smooth wheel pass.

Reader fixture 2 adds a short result paragraph after each linked check. Both readers need enough text for the full wheel sweep even at the smaller chapter size. Compare reader timings within one fixture version. On a timeout, inspect the document and clip heights, link count and first reply check before attributing a delay to the frame loop.

**Reader wheel** measures two seconds of requested input through the native viewport, 360 points down and 360 back. **Reader wheel and reply** selects the 16 moves that also replace the reply. Both are subsets of the first row. The check follows the selected session, each clip position, the document height and the stationary grid. It reads the latest reply after timing stops. The fixture supplies parsed replies directly to the cache, so the timings exclude network and parsing work.

Compare the synchronous selection, reply and wheel costs with the corresponding callback intervals. A small call cost and a late callback can point to deferred layout. For the overhead of hit testing and edits in other rows, run the hidden reader workload in `SessionScrollWorkTests`. Its reader starts with a reply already installed.

After 12 warmup callbacks the runner records 24 idle intervals just before selection. **Estimated misses at 120 Hz** counts operations returning at or after the display link’s predicted target, including operations that started late. Runs are **Unscored** unless the display requested 120 Hz and the mean idle rate rounded to 120 Hz. You can still inspect every call and interval on a slower display. Only a presentation trace can confirm which frames reached the screen.

**Retained reader** isolates the new renderer. It starts at the latest reply, moves up 360 points and back, then verifies the chapter start and latest text. Frame costs cover applying a requested frame to layers. Reflows count text layouts during scrolling. Scene version 2 lays out nine interactive links. It checks that one chapter survives all 17 replies, then presses each link after timing and rejects a stale action for the first response. The fixture records requests to review a destination without opening it. Version 1 rendered the nine URLs as plain text. Compare runs from the same version only.

**Sessions window** clicks a card, waits for the reply editor, inserts three pieces of text and receives a synthetic update. It sends nothing. Compare the time until the editor mounts, Send becomes available and the new text reaches the reader. Then check the first move in each direction during 12 down and 12 back. **Clip lag** counts moves whose next callback saw a section still awaiting its viewport update. Each pass needs its own 120 Hz idle cadence for an estimate. An unscored run still shows delays. A callback cannot confirm when a frame reached the display.

The **Window builders** table uses the main thread's CPU clock between the first window layout start and reader mount. It counts time inside the session header body, sidebar body and sidebar geometry closure. Repeated evaluations add up. When builders nest, only the innermost gets the time. Other includes any later SwiftUI sizing or placement in this interval. The host and grid tables can include the same work. Older runs and traces with dropped events or missing pairs have no breakdown.

### Read the Sessions window drawable outcomes

The Sessions grid and reader use the retained frame loop on every Mac. The visible display test opts these two surfaces into the Metal text pass. For a separate run on a dedicated test Mac, launch Vapor with `VAPOR_METAL_SCENE=1`. Without that setting, the app keeps its native text layers. Formatted paragraphs keep their native link and selection layout in either mode. The menu uses one display link for both lists.

Check the grid and reader separately for displayed drawables. A completed test with only native draws gives no evidence of Metal presentation. Keep the opt-in until a visible run records both surfaces and verifies input, clipping and ordering. A 60 Hz test leaves 120 Hz delivery unqualified.

The visible window observes each grid or reader surface when the workload first finds it. The observer can miss the first frame, especially while mounting the reader. **Observing from** shows the attachment time relative to the selection callback. Negative values indicate an earlier attachment. The test filters received outcomes to requests from selection through the callback that closes the last grid move. It waits another 250 ms for outcomes without adding measured intervals. A renderer reset can withdraw a pending drawable before it reports an outcome. A surface with no observations has zero counts and unavailable latency. The hidden test drives frames manually and collects no presentation data.

Each row covers one surface in one process. **Displayed** counts Metal drawables with a presentation timestamp. **Dropped** counts drawables reported without a display time. **Expired** counts drawables whose outcome was still unknown at the renderer’s timeout. **Native** counts draws using native layers, including fallback. Only displayed drawables contribute to the request-to-display and draw-to-display times. These measurements cover the observed drawable, so they cannot establish when the entire window became visible, how long a click took to reach the screen or whether the app sustained 120 Hz.

In `sceneWindow.presentations`, `captureEndMs`, `attachedAtMs` and the frame times use milliseconds from the selection callback. Match `requestedAtMs`, `drawnAtMs`, the optional predicted `targetAtMs` and actual `displayedAtMs` by surface ID and frame. For a Metal drawable, the draw timestamp marks the point just before submission. Each frame carries a scene revision. Revisions can repeat or skip, and callbacks can arrive out of order. `presentationMeasured` is true only if at least one observed drawable had a presentation timestamp. Read older artifacts without this table separately.

Run the continuity checks offscreen without starting a display measurement.

```sh
bash scripts/check-apple.sh debug VaporAppTests.ReaderDisplayPassTests
bash scripts/check-apple.sh debug VaporAppTests.VaporSceneDisplayPassTests
bash scripts/check-apple.sh debug VaporAppTests.VaporSceneWindowPassTests
bash scripts/check-apple.sh release VaporAppTests.ReaderDisplayPassTests
VAPOR_READER_WORK=1 bash scripts/check-apple.sh debug VaporAppTests.SessionScrollWorkTests/testOffscreenReaderWork
```

The two filtered Release probes build just the scroll tests and their fixtures. This keeps Debug-only helpers out of the optimized app. The offscreen check verifies the full selection and wheel sequence. Use the dedicated display run below for callback timing.

## Measure the optimized app in CI

Run **Release scroll timing** on the revision you want to measure. It uses a dedicated GitHub-hosted Mac. Pull requests run this extra job only when changing its workflow file.

```sh
gh workflow run scroll-performance.yml --ref main
gh run list --workflow scroll-performance.yml --event workflow_dispatch
```

Set `RUN_ID` to the run for your revision. Download its three traces and reproduce the summary without opening a window.

```sh
gh run download "$RUN_ID" --name release-scroll --dir "$RUN_ID"
python3 -IB scripts/scroll-report.py --isolated-release "$RUN_ID"/run-{1,2,3}.json
```

Each **Isolated** run starts a separate process with the same optimized test binary. Keep the first run. Check the source revision, runner and Xcode in `provenance.txt` before comparing results. The workflow requires complete visible grid, menu and reader traces. It has no speed cutoff. On a 60 Hz display the callback intervals remain useful and the 120 Hz estimate stays unscored. Only the Sessions window records Metal presentation times.

## Find where a move ran out of time

For newer runs the last table compares each move with the [display link’s target time](https://developer.apple.com/documentation/quartzcore/cadisplaylink/targettimestamp). The test takes the same clock sample it uses to start the interval. It records how much time is left until that target (`targetLeadMs`) and how long the synchronous work takes (`moveCostMs`). The final callback closes the last interval without adding a move.

- **No time at entry** counts moves whose target had already arrived. Inspect the previous interval and any main thread wait.
- **Crossed target** counts moves that started with time left and used it up before returning. Look for synchronous work in the view and its callers.
- **Returned early then late** counts moves with time left on return and a late next callback. Inspect deferred work, layout, the window server and scheduling. Overlap in time alone cannot identify the cause.
- **Least time left** is the smallest difference between the remaining time on entry and the cost of the move. Negative values show how far the move ran past its predicted target. **Move p95** uses the median of each pass’s 95th percentile.

Compare Debug and Release separately. Earlier artifacts lack these timings and must be read in their own group. The report rejects partial records and mixed configurations. The target clock cannot prove a frame appeared. Compare the [signposted intervals](https://developer.apple.com/documentation/os/ossignposter) named `Scroll move` under `town.vapor.mac` and `ScrollTests` with Animation Hitches and Time Profiler in Instruments. The signpost brackets the action. The recorded duration also includes the short bookkeeping between the initial clock sample and that action. Keep the trace and the summary for the same build, display and workload.

On a dedicated display runner only, set `VAPOR_SCROLL_RECEIPT` to a new absolute file name for each pass. This test brings windows forward. Run it alone first.

```sh
VAPOR_SCROLL_RECEIPT="$PWD/release-scroll.json" bash scripts/check-apple.sh release VaporAppTests.DisplayScrollTests/testVisibleSessionListAtDisplayRate
python3 -IB scripts/scroll-report.py release-scroll.json
```

A single invocation occupies the Suite row. It has no paired process. Confirm the requested display rate, check actual frame presentation in Instruments, and keep the older build as a same-machine control.
