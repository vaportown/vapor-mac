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
