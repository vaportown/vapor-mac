# Read a Mac scroll timing report

The Mac CI summary records the same session list and menu twice on the runner’s display. **Suite** keeps any windows and views left by earlier tests. **Fresh** runs the measurement alone in a new process. Compare each group with its own history. Use the display rate printed in the report.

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

## Find where a move ran out of time

For newer runs the second table compares each move with the [display link’s target time](https://developer.apple.com/documentation/quartzcore/cadisplaylink/targettimestamp). The test takes the same clock sample it uses to start the interval. It records how much time is left until that target (`targetLeadMs`) and how long it takes to move the clip or deliver the wheel event and change the headline (`moveCostMs`). The final callback closes the last interval without adding a move.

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
