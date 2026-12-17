# Replay a session window

## Find an open session

In Vapor for Mac, use **Map** when you remember the subject. **Topics** means EmbeddingGemma 2 grouped open sessions on this Mac. Choose a name in the key below the grid to bring those sessions into view. In a narrow window, open the topics menu for names and counts. The matching outlines briefly thicken. Your filter, draft, and selection stay in place.

The outline and avatar share the topic color. Each avatar keeps its own pixel pattern and a dot shows its state. Hover over a card to see its topic in the key. Hover over a tile to read its longer report. A question keeps its amber border.

**Projects** groups by project and title words. Hover over the order control to see why the model is unavailable or busy. With two movable sessions, **Started** shows start order. **Recent** lists ended sessions by day. Outside a topic, the default avatar takes its color from the project when available.

Choose **Latest** when you remember when something happened. Pins and positions you chose stay in place in either view. Choosing a session opens its current reader.

Pinch over the grid, use the minus and plus buttons, or press Command-Minus and Command-Plus. **Overview** fits the most sessions. **Tiles** gives titles another line. **Fit to window** (Command-0) chooses a size from the open count and space available. A manual size stays on this Mac. A filter narrows the same map without changing its size.

## Compare window sizes

Use the same set of sessions to compare grid layouts. On a Mac with Xcode, run the offscreen replay from the repository root.

```sh
bash scripts/replay-session-windows.sh
```

Open `dist/session-windows/index.html` in a browser. Select a workload, then use the arrow keys to switch layouts. Choose **Pair with Map** for a side-by-side comparison. **Latest** changes the order, **Cards** uses standard density, and **Narrow** shows the map in a smaller window.

The sweep covers 0, 1, 4, 12, 17, 32, 75, 158, and 2,000 open sessions. At 17, compare the titles in **Map** and **Cards**. A compact title can wrap to a second line while all 17 sessions stay visible. **History** has 11 open, 46 finished, and 18 failed. **Question**, **Zoom in**, and **Answered** follow one selected session among 75. Compare its latest result and unsent draft across the interruption.

The report counts fully visible cells through 160 sessions. **Project neighbors** measures adjacency among open sessions with a peer in the same project. Measure recognition time and rendering speed separately.

## How to read the comparison

The replay uses Map’s project and title groups. It has no connection to a running host or a model. Use the same sample and window size to compare orders before changing the size of the cells. Check that a familiar session opens, that its latest result stays visible through a question, and that a manual move leaves the other sessions free to regroup.

In the app, Map starts with project and title groups. For 3 to 160 movable sessions, a visible, active window can use an installed EmbeddingGemma 2. It needs at least three eligible local sessions. It reads the generated chapter and last result, or the automatic title and project when a digest is missing. It excludes prompts, pending turns, and reply excerpts. Sessions without a usable vector keep their positions. Reading the set together keeps scrolling from changing the order.

Map compares the vectors to form up to eight topics. It starts with the newest session and keeps each topic together. Within a topic, a second pass brings more sessions next to their closest match. The names come from words that distinguish each group in permitted titles, summaries, and project names. A mixed group with no distinguishing words can appear as **Other**.

Names and colors can change with the subjects or membership. Filtering keeps the names and counts only the matches. The vectors, names, and colors stay in memory on the Mac. Withdrawing a digest invalidates its grouping. Losing access clears the map.

In Low Power Mode, Map waits longer to start and uses smaller batches. It yields to foreground model requests and retries a busy model with longer pauses. Switching to Latest, filtering, or leaving the window suspends the work. The grid never requests a model download.

## Compare the installed model

Use a test store that already contains an admitted EmbeddingGemma 2 installation and its receipt. Set `VAPOR_MODELS_DIR` to the absolute path of the store. This optional run uses only the generated examples. It accepts no imported observations and makes no requests to a running Vapor service.

```sh
VAPOR_MODELS_DIR=/path/to/test-models bash scripts/replay-session-windows.sh --model
```

Open the printed `index.html` path. Compare the model with **Project and title** or **Latest** for 12, 75, and 158 open sessions at two window widths. All three orders use the same sessions and generated summaries. The Mac controller receives a synthetic local reader and foreground state. It runs the installed encoder and publishes the order and colors to the hidden window. The 12- and 158-session runs simulate Low Power Mode. A missing or invalid model stops the comparison. Run the ordinary sweep without `--model` to continue without an encoder.

Each row of the table counts sessions that share an edge with their closest match, any of their three closest matches, or a session from the same project. Every order uses the same vector rankings. A row end never touches the start of the next row. These counts measure layout, including cells below the screen. Check how quickly people find their own work separately.

Keep the 18 PNG files with `neighbors.json` to rebuild the comparison with `python3 -B scripts/session-window-report.py --model /path/to/report`.

The replay also opens the key in the narrow window. Compare `158-390-key.png` with `158-390-located.png` to see the names, counts, and result of choosing the last topic with the keyboard.

## Try finding a session

Before looking at the model results, open `lookup.html` in the same folder. Choose the width that fits your screen. Pick the session named above the grid, or use Tab, the arrow keys and Return. A wrong pick or **Skip** reveals the target. The exercise uses the Mac screenshots. It cannot open or change a real session.

Nine lookups cover 12, 75 and 158 open sessions. Every target is fully visible in each order. Repeat twice at the same width in the same tab to try each title in all three orders. Use **See each lookup** to compare the same title.

Time starts when the grid appears. The median includes correct first picks. Switching tabs or resizing the window during a lookup excludes its time. Only completed rounds count toward the total at that width. Starting over clears those results. Reloading or closing the page clears both widths.

Treat this as a small usability check. Practice, screen position, and the length of a title can change the result. The exercise covers recognition within the visible rows. Use the scrolling and reader journeys to check how people reach and open a session farther down the grid.

Only the generated model replay builds the exercise. Each run measures the complete buttons in the hidden window. Keep the page with its original captures. Rebuilding the table from counts alone cannot recover the button positions.

## Run a single sample

To rebuild the offline report, keep the images beside `comparison.json` and run `python3 -B scripts/session-window-report.py dist/session-windows`. The report uses relative image names and reads no session records.

To render one sample at both widths, pass the generator options to the replay.

```sh
bash scripts/replay-session-windows.sh --count 75 --open-only --phase interrupted
```

The default phase is `initial`. In `interrupted` the first working session asks a question after 30 seconds. In `updated` it returns to idle after another minute. These simulated changes preserve row order and identity. If no session is working, only the clock advances.

## Replay the current local list

Use this only on a Mac where you may read the full session list and trust the managed Vapor service at its default loopback address. The response can contain private prompts. The command pipes it directly into the generator without saving the original list.

```sh
bash scripts/replay-session-windows.sh --current
```

Each sample gets its own directory under `dist` unless you set `VLINT_WALK_DIR`. The command prints its location. If the service requires authentication or refuses the request, use the generated sweep. Only the generator receives the response. It uses the provider, state, presence of a request, project grouping, and relative ages to build fictional sessions.

For a sample with 3 to 160 open sessions, try the topic key alongside Recent. Set `VAPOR_MODELS_DIR` to the test store above and run `bash scripts/replay-session-windows.sh --model --current`. You can also place `--model` before `--input -` or `--vapor-input -`. The local model sees only the fictional text. Map, Cards, and Narrow share the same topics. Latest keeps activity order.

For a previously saved list, pipe it to `bash scripts/replay-session-windows.sh --vapor-input - --captured-at UNIX_MS` with the known capture time in Unix milliseconds. A single list cannot reconstruct earlier states. `--at` applies only to dashboard observations.

## Use a saved observation

Pass one dashboard object or an array in increasing capture order on standard input. Times are Unix milliseconds. A key must identify the same start across observations.

```sh
python3 -B scripts/session-window.py --input - --at 1800000300000 --hours 6 <<'JSON'
[
  {"captured":1800000000000,"sessions":[
    {"key":"demo","topic":0,"client":"codex","state":"working","started":1799999000000,"latest":1799999990000}
  ]},
  {"captured":1800000600000,"sessions":[
    {"key":"demo","topic":0,"client":"codex","state":"ready","started":1799999000000,"latest":1800000550000}
  ]}
]
JSON
```

This selects the first observation. Without `--at`, the generator uses the last one. A cutoff between captures uses the earlier frame at its own time. A cutoff before the first capture fails. `--hours` filters by the last update relative to the selected capture. `--open-only` selects working, ready, and attention rows. Exited, failed, and unknown rows stay separate. `--count` caps matching rows without padding. Input is limited to 8 MiB and 2,000 rows per capture.

The generator reads standard input only with `--input -` or `--vapor-input -`. It writes a versioned JSON object with the replay clock, native session records, and chapter examples. It assigns synthetic identities on first appearance, maps groups to eight fictional projects, and rebases times in 30-second steps. All text comes from the generator.

Keep saved inputs and their reports private. Activity patterns and the provider mix can identify a workload. Use the generated sweep for public examples.

Run the generator and report tests on macOS or Linux with `python3 -B -m unittest discover -s scripts/tests -p 'test_session_window*.py'`.
