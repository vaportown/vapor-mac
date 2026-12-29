<!-- hraness-vapor:start -->
## Working on Vapor

Before changing Vapor, read the original project requests, full conversations, notes, and reviews you have permission to use. Keep private material local. Treat history as evidence. Give the most recent direction the most weight. State what the person wants to accomplish in their words and name any gaps in the evidence.

Question the model behind the problem. Compare different approaches with the same example, including what you can remove or reuse. Check primary sources where the choice depends on them. Coordinate with active work. Keep each fact in one place.

Prove the smallest useful change from start to finish before extending it. Try an interruption and a bad input. For a screen, use it from a fresh start at narrow and wide sizes. Check what people can see and do while data changes. Measure before and after. Lead with the result, show the evidence, and say what remains untested.
<!-- hraness-vapor:end -->

# Vapor for Mac (`vapor-mac`): agent instructions

## Native macOS UI and performance standard

- **Always use custom Rex-native UI components**: Never use stock macOS `Menu`, `NSMenu`, `NSPopover`, `Picker`, `NSPopUpButton`, `.contextMenu`, or stock Aqua toggles, buttons, or chrome in Vapor menu bar or Mac app views. Use `VaporMenuTrigger` + `VaporOverlayCoordinator` (with `Esc`, `↑`, `↓`, and `Return` keyboard navigation and auto-flipping root overlay positioning), `VaporMiniSegmented`, `VaporToggleStyle`, and `VaporActionButtonStyle`.
- **Shared motion tokens (`VaporMotion`)**: Use `VaporMotion` (`Sources/VaporUI/VaporMotion.swift`) for control and disclosure animations (`micro`, `toggle`, `reveal`, `layout`) and `VaporMotion.inlineReveal` for inline controls entering or leaving a row. Always pass `@Environment(\.accessibilityReduceMotion)` through `VaporMotion.animation(_:reduceMotion:)` so Reduce Motion suppresses spatial travel cleanly.
- **Everything that floats is drawn on the root overlay layer**: menus, tooltips, hover cards and popovers go through `VaporOverlayCoordinator` and render in `VaporMenuOverlayHost`, above every pane. Use `VaporMenuTrigger` or `.vaporContextMenu` for menus and `.vaporHoverCard(id:coordinator:isPresented:prefersAbove:)` for hover cards. Never draw a floating card with `.overlay` and `.zIndex` inside a pane: `VaporSmoothScrollView` clips it and later siblings cover it.
- **One way to write a keyboard shortcut**: modifiers go Command, Control, Option, Shift, then the key (`⌘⇧C`, "Command-Shift-C"), in keycaps, tooltips, accessibility labels, tests, journeys and docs. A view never spells a shortcut: it takes a `KeyChord` from `VaporShortcut` in `Sources/VaporMacCore/KeyChord.swift` and draws it with `VaporKeycapGroup` or `VaporShortcutHint`, or reads `.symbols`, `.spoken` or `.labelling("Action")`. A recorded shortcut becomes one with `ShortcutBinding.chord`. `scripts/check-shortcut-notation.py` (part of `scripts/verify-repo.sh`) fails modifiers in another order anywhere it reads, and any modifier symbol in `Sources` outside that file.
- **The menu bar panel is for prompting and glancing**: its prompt is one box flush with the top and sides that holds its own controls. Show the active panel shortcut in the empty prompt when it fits. The footer holds Open App, Keep awake, and Requests when available. The panel has no Settings page, no project picker and no connection dot. Settings, updates, and Quit are in the app window.
- **Actions and shortcuts**. Put a secondary action in the menu with its name. Keep a shared hover hint and an accessible name on each icon button. Draw shortcuts from the configured key chord with VaporKeycapGroup. Check the rendered glyph size separately from the click target.
- **Scrolling and alignment**. Use `VaporSmoothScrollView` for main lists and subpages. Size the viewport to the pane. Put `.vaporPageMargin()` on the header, the document inside the scroll view, and the footer. The compact variant uses a 12-point inset. Keep the trailing edge free for the overlay scroller. Use `VaporOverlayScrollView` for native text selection and editing.
- **Scroll performance**. A bounds change can move the clip and indicator without measuring the document. Measure in the layout pass when content or width changes. Measuring inside `updateNSView` left inserted rows blank (`MenuSearchRedrawTests`). Keep measured space for distant rows and restore their views before keyboard focus, selection, drag, or accessibility needs them. Use the same render path in snapshots and live views. Verify frame cadence on a capable display and report unsupported displays separately.
- **Always release and auto-update**. After merging user-facing changes to `main`, cut a release with `scripts/cut-release.py`. Push the matching `vX.Y.Z` tag so GitHub Actions publishes the signed Sparkle release. Immediately bundle with `scripts/bundle-app.sh`, install to `/Applications/Vapor.app`, and follow [Releases](#releases) to relaunch locally outside a Vapor session.
- **Bundled browser compatibility**: Package a separately admitted, signed, and verified stable Vapor Browser (`VaporBrowser.app`) at the version pinned in `Resources/Builtins/browser-release.json`, which keeps the authenticated page visible when control returns. Pass the exact artifact with `--browser-app PATH`; default discovered helpers and explicit paths both pass `scripts/verify-browser-helper.py` before the target output is replaced. This compatibility guard works alongside the signing and verification path and does not replace artifact provenance or live qualification. `scripts/verify-repo.sh` includes bounded guard regressions.
- **Hosted Browser admission**: The release workflow calls `scripts/release-bundle-app.sh`. It stages only the exact stable release in `Resources/Builtins/browser-release.json`, verifying the tag's source commit, asset ID, GitHub digest, release checksums, extracted app version and build, Developer ID team, stapled notarization, and Gatekeeper acceptance before the parent bundle can be replaced. Pin updates require independently admitted canonical release evidence; never use `/latest` or a local helper to satisfy hosted release admission. The staging regression tests and offline pin check are part of `scripts/verify-repo.sh`.
- **Preserve admitted helper bytes**: The release wrapper passes `--preserve-browser-signature`. The bundler verifies and copies that Browser without re-signing its executable or nested frameworks; it also signs the parent, parent Sparkle framework, and other helpers inside out. `scripts/verify-embedded-browser.py` then compares every file, mode, and symbolic-link target against the admitted source. Qualification of the final parent artifact must repeat that comparison after download.

### Typography and Markdown

Follow the [Vapor typography roles](https://github.com/vaportown/vaportown/blob/main/docs/engineering/journeys.md#typography-across-vapor) in the menu, grid, detail, settings, and shared phone views. Give each run its own role.

- Use `VaporFont.regular` and `bold` for headings, controls, metadata, and chip labels. Use `reading` for questions, instructions, summaries, and replies. Use `code` for commands, paths, editable source, and literal output. Keep search and filter fields in interface type. Respect each face selected in Appearance.
- Render authored text with `VaporMarkdownPreview` in a row and `VaporMarkdown` in detail. Supply the intact source. Keep status prefixes and timestamps outside Markdown. Leave permission text, raw source, and terminal output literal.
- Test the same link inside a compact row and a full paragraph. Check the icon against visible letters, the clickable area against the painted chip, and the ordinary row action beside it. Test a long path, a replacement mid-hover, and both narrow and wide panes.

## Writing and documentation standards (`WRITING.md` & `STYLE.md`)

Use the [Vapor README guide](https://github.com/vaportown/.github/blob/main/README_GUIDELINES.md#keep-readmes-and-vaportown-aligned) for the opening and first example. Keep a copyable [Ask your agent](https://github.com/vaportown/.github/blob/main/DOCUMENTATION_GUIDELINES.md#offer-a-copyable-agent-prompt) request beside the manual setup steps. After a shared section changes, [update the website from the merged README](https://github.com/vaportown/vaportown/blob/main/docs/engineering/content-review.md#update-a-developer-guide).

All coding and writing agents must read and obey synced [`WRITING.md`](WRITING.md) and [`STYLE.md`](STYLE.md) (canonical source in `vaportown/.github`) before touching any copy, `README.md`, `CHANGELOG.md`, or UI labels in `VaporUI`, `VaporApp`, and `VaporIOS`:

- **Builder-to-builder register:** Lead with the user's capability in concrete developer English, state the mechanism that makes it true in one sentence, and show an executable command or keyboard shortcut immediately.
- **Punctuation and casing:** Zero em dashes (`U+2014`) in authored prose, Oxford comma everywhere (`Claude Code, Codex, and Antigravity`), sentence case for headings, buttons, menu labels, and table headers, and zero exclamation marks or all-caps emphasis.
- **Banned lexicon:** Never use AI-slop vocabulary (*delve, seamless, robust, powerful, unlock, empower, elevate, landscape, harness* as a verb, *battle-tested, first-class*), filler intensifiers (*simply, just, easily, effortlessly, cleanly, genuinely, really*), self-grading adjectives (*calm, honest, plain, clear, real, checked, lightweight, thoughtful*), or PR-diff markers (*now, no longer, still, existing, formerly, v0.2*) outside `CHANGELOG.md`.
- **Backstage vs. frontstage:** Keep SwiftPM target inventories (`VaporMacCore`, `VaporUI`), simulation counts (`500-seed DST`), and protocol identifiers inside `## Verification & architecture`, never in README hero openings or top-level feature bullets. Do not narrate screenshot fixture mechanics in hero copy.
- **Canonical names and URLs:** Write `Vapor`, `Vapor for Mac` (`Vapor.app`), `Vapor for iOS`, and `Vapor Browser` (two words in prose; `VaporBrowser.app` only for the bundle path). Point every repository and raw asset URL to `vaportown/*` (never `hraness/*`).

## Names and required behaviour (`vapor-spec`)

- [`vaportown/vapor-spec`](https://github.com/vaportown/vapor-spec) defines the name of each Vapor concept and the behaviour Vapor for Mac and Vapor for iOS must show. `.spec/` pins one commit of it. Use the glossary's words in new code, interface text, and documents: a harness is one AI subscription set up on a machine, a session is one conversation with a harness, a trail is the portable record of a session, and fuel is the normalized cost.
- CI checks each pull request. The spec check rejects new uses of retired names, unknown statement IDs, and an index that differs from the locked commit.
- Cite the statement a change implements or tests with a marker comment. The vapor-spec README shows the syntax.
- Never edit `.spec/index.json` or `.spec/lock.json` by hand, and never raise a count in `.spec/ledger.json`. An exception in `.spec/repo.json` needs a reason a reviewer would accept.

<!-- claim[spec.pin] -->
Read the shared panel rule for all screen sizes at this product’s pinned revision with [Cumulus](https://github.com/vaportown/cumulus) 0.16. Run these commands from the repository root with a trusted vapor-spec clone beside it. The clone must contain the commit in `.spec/lock.json`.

<!-- watch[spec.pin] -->
```sh
cumulus spec show field.panel.above-title
cumulus spec check --verify-pin ../vapor-spec --diff-base origin/main
VAPOR_SPEC_DIR=../vapor-spec sh ../vapor-spec/tool/ci-check.sh origin/main
```

<!-- watch[spec.pin] -->
The native check compares `.spec/index.json` with the index at the locked commit. Run the last command before pushing. It uses the checker from that commit.

<!-- watch[spec.pin] -->
Try a conflicting rule in memory. Only `spec.pin` should reopen. A date edit in the lock file leaves the claim alone.

<!-- watch[spec.pin] -->
```sh
cumulus probe .spec/index.json --pointer /statements/field.panel.above-title/text --value '"Keep three columns on a phone."' --json
```

## Releases

- Feature pull requests never edit the version or `CHANGELOG.md`. Add the changelog bullets as a new file in `changes/`, so parallel pull requests cannot collide.
- To release, branch from current `main`, run `scripts/cut-release.py` (`patch` by default), and merge the result. CI skips the Mac and iOS builds for a commit that changes only the version and notes; the tag build compiles it in full.
- A release is a version bump on `main`: `Sources/VaporMacCore/Models.swift` (`VaporMacVersion.current`, `buildNumber`), `ios/project.yml` (`MARKETING_VERSION`, `CURRENT_PROJECT_VERSION`), and a `## X.Y.Z` entry in `CHANGELOG.md`. `scripts/verify-repo.sh` fails if the iOS and Mac versions differ.
- Push the `vX.Y.Z` tag on the merged commit. `.github/workflows/release.yml` calls the shared `vaportown/.github` workflow at a pinned SHA; it signs, notarizes, and publishes an immutable GitHub release and the Sparkle appcast. Bump that SHA through a reviewed PR, never back to `@main`.
- Signed builds embed `Resources/Vapor.provisionprofile`, the Developer ID profile that grants the restricted entitlements in `Resources/Vapor.entitlements` (time-sensitive notifications) to one signing certificate. macOS kills the app at launch if the profile does not grant a claimed restricted entitlement for that certificate. Before publishing, `scripts/bundle-app.sh` runs `scripts/verify-provisioning.py app`, which checks the profile, entitlements, and certificate, confirms the runner's kernel kills an ad-hoc copy, and execs the signed app with `--launch-check`. A different Developer ID certificate (a renewal, or a local `APPLE_DEVELOPER_ID`) fails that check until you regenerate the profile for it in the Apple Developer portal and commit it. Add a new restricted entitlement to the App ID and the profile before claiming it.
- `.github/workflows/release-cache.yml` compiles the release dependencies on `main` when `Package.swift`, `Package.resolved`, or Xcode changes. The tag build restores that exact set. Without a match it builds in full, which takes about 15 minutes longer, so let the cache job finish before tagging a dependency change.
- The bundled browser comes only from `Resources/Builtins/browser-release.json`. To move it, update the pin (version, source commit, and asset digest) and `LocalBrowserDiscovery.pinnedVersion` together; `scripts/stage-browser-release.py` admits the release and `scripts/verify-embedded-browser.py` checks the shipped bytes.
- After the release run passes, install the zip to `/Applications`. From a terminal outside a Vapor session, `open -g /Applications/Vapor.app` launches the menu bar app in the background.
- Inside a Vapor session, `open` passes the session's environment to the app. The app refuses local model launches if it inherits any marker listed in [`CloudHostLinker.requirePerson`](Sources/VaporApp/CloudHostLinker.swift). Check only for presence, keep the markers intact, and have the owner reopen Vapor from Applications. Leave an active app open until the owner can relaunch it.
- Check codesign, Gatekeeper, and `vapor doctor`. For menu bar changes, verify the signed app's status button shows an onscreen window on the dedicated UI runner.

Apple targets use SwiftPM 6.2+ package traits to link only FluidAudio speech recognition. The Foundation-only client remains available to the Swift 6.0 Linux CI image through its versioned manifest.

The iOS release target can be linked for real arm64 devices without installing on one. Run `bash scripts/check-ios.sh Release device` to validate the device SDK slice, Metal kernels, third-party notices and production APNs configuration. Use `bash scripts/check-ios.sh Debug` for the simulator app consumed by journeys.

## Security scanning

The code-security workflow scans Python on pull requests and pushes to `main`. Swift runs nightly on `main` and on demand. Normal merges and releases use `Required`. After changing the scan or its scripts, run `gh workflow run code-security.yml --ref BRANCH` on that branch before merging. Fix new alerts first.

Swift analyzes the arm64 Mac app, the arm64 iPhone device app, and the Intel SwiftPM executable in independent databases. Each compiler consumes the original Swift module it emitted. Re-reading a copied binary module can duplicate parameter declarations and hide the body of a function from data-flow queries. Each build checks its tracked shipping sources, locked dependency sources and exact archived bytes. The semantic checks verify that returned values belong to their source function, each parameter has one declaration at its position, and CodeQL can follow a session timestamp from the SwiftUI view into the shared formatter. Both Apple products must link with a shader for their platform.

Each graph runs the full default Swift suite. The workflow checks that the combined report preserves every input finding, diagnostic, and rule before publishing to GitHub’s `/language:swift` category. Python publishes its default suite independently under `/language:python`. GitHub hosts the arm64 Mac database for Swift. The iPhone and Intel databases are available as companion artifacts on the same run. New default queries run automatically. Align the rule baselines with the approved suite when GitHub retires or renames a query.

The public database for each language tracks its latest fully analyzed commit on `main`. A scan can publish after more changes merge. Each language has one writer. It checks Git ancestry and downloads the published archive to verify its bytes and embedded commit. To see which commit a database covers, run `gh api repos/vaportown/vapor-mac/code-scanning/codeql/databases/swift --jq .commit_oid` (or use `python`). Compare that SHA with `gh api repos/vaportown/vapor-mac/git/ref/heads/main --jq .object.sha` for the current branch tip.

For a scan failure, inspect the compile and extraction steps before retrying. A failed upload can be rerun from the same workflow run while the verified SARIF artifacts are retained.

The security build uses the standard Intel Mac runner and cross-compiles both products for arm64. Xcode builds the same Mac package scheme and the iPhone project with implicit modules so the extractor can compile imports with its own Clang. The Mac check inspects the actual Swift driver invocations. Both builds register the selected Apple Metal toolchain with Xcode's build service. The product check prints the executable path, Mach-O architecture, platform and bundled shader size for each app.

## Architecture and Linux-first CI

For a quick local check before pushing, run `bash scripts/verify-repo.sh --preflight`. It runs every installer test with representative older versions when the installer inputs are unchanged from `origin/main`. Changes to those inputs, missing Git history and CI use the complete version matrix. The default `bash scripts/verify-repo.sh` always runs the full matrix.

`Required` is the one check `main` requires. It passes when the Linux tests pass and the Mac and iOS jobs pass or have nothing to build. Queue squash auto-merge when you open a pull request.

`scripts/check-budgets.sh` runs the built `VaporMacCoreTests` classes three times, outside the build, package loading, and test discovery, and judges `core_test_ms` on the sum of each class's fastest time across the runs and `core_test_overhead_ms` (250 ms) on the smallest time a run spends outside test classes. A test failure, a run over 60 s, or a test count that differs from the listing fails the check in any run. The Linux budget binary uses SwiftPM’s generated XCTest list with `scripts/LinuxBudgetMain.swift`. Its 2 ms main queue timer wakes the run loop if it misses a setup or teardown completion. It leaves timeouts, assertions and timing measurements to XCTest and the budget script.

- **`VaporMacCore`** (`Sources/VaporMacCore/`) is UI-free and Linux-compatible. On Apple platforms the Rust SDK owns live connections, shared projections and the durable paired replica. All wire models, reducers, formatters, discovery helpers, and `FlightRecorder` live here and are tested on Linux CI through `scripts/check-budgets.sh` alongside `budgets.json` latency and duration gates.
- **`VaporUI`** (`Sources/VaporUI/`) holds shared SwiftUI tokens and components across macOS and iOS.
- **`VaporApp`** (`Sources/VaporApp/`) is the macOS 14+ SwiftUI + AppKit menu bar and main-window shell (`#if os(macOS)`). Verify macOS builds with:
  ```bash
  bash scripts/check-apple.sh
  ```
- For an already built Mac test use `python3 -IB scripts/run-xctest.py -XCTest VaporAppTests.SessionInputTests .build/debug/VaporAppTests.xctest`. Use `scripts/run-scroll-test.py` for optimized scroll measurements. The launchers verify the test executable and pass only test inputs and tool settings. Inherited session markers stay present with empty values in XCTest. Use these launchers only for test bundles. Keep the normal session environment for the app and CLI.
- Run `ci-cost-lint` before opening a PR on public repositories:
  ```bash
  gh api repos/vaportown/.github/contents/scripts/ci-cost-lint.py --jq .content | base64 -d > "$TMPDIR/ci-cost-lint.py"
  uv run --offline --with pyyaml python3 "$TMPDIR/ci-cost-lint.py" . --visibility public
  ```

## Live observability and diagnostics

- **CLI health check**: Run `vapor doctor --json` to inspect `vapord`, `vapor-browser`, and local profile health.
- **Flight Recorder JSONL**: `VaporApp` appends structured `FlightEvent` records (`ts`, `level`, `event`, `detail`, `ms`) to `~/Library/Logs/vapor-mac.jsonl` (auto-truncated at 2 MB). Override the path with `VAPOR_MAC_LOG_PATH`.
- **On-demand `SIGUSR1` state dump**: Send `kill -USR1 <vapor-pid>` to atomically write a `DiagnosticsSnapshot` to `~/Library/Logs/vapor-mac-state.json` (or `VAPOR_MAC_STATE_PATH`). Users can also click **Copy diagnostics** in Settings (`vapor.settings.copyDiagnostics`).
- **Session marks file**: the grid's pins, order, archive, and project colours live in `~/Library/Application Support/Vapor/session-marks.json`. `VAPOR_MAC_MARKS_PATH` names another file. Setting `VAPOR_MAC_STATE_PATH` alone moves only the state dump: that run keeps its marks in memory and never touches the marks file. Renders (`--render-snapshots`, `--render-marketing`), the menu bar journey, and tests never read or write a marks file. Every script that starts the app sets `VAPOR_MAC_MARKS_PATH` to its own output folder.
- **Pending dispatches file**: a prompt with no session yet (queued, unanswered, or failed) is kept in `~/Library/Application Support/Vapor/pending-dispatches.json` and listed again on the next launch. A row that was queued when the app quit returns as unanswered. Each row records the connection it was sent on (`connection`: `local:` with the daemon's address, or `relay:` with the relay's host, never a token) and the sessions with the same prompt that were listed at the send (`known_sessions`, each as host and id; left out when the session list had not loaded on that connection, and then the row takes no session by guess). A row is matched and retried only on its own connection, and a session listed before the send is never its match. A row with no `connection` is listed on every connection so that it can be dismissed, and matches nothing. A row sent on a connection that is not in use is not listed, does not count toward `isIdle(on:)`, and expires on launch after a week unless it carries a local launch receipt. For a routed launch on a Mac with receipt support, the file keeps the host and a random `launch_id` before sending. The file also encodes that key in the opaque row ID so an older app can save the row without losing its receipt. Check launch reads the original receipt on that host. A prompt match cannot confirm a row that has a receipt. A row stays in the file until the daemon's reply names its session, the person dismisses it, or it becomes a session with no other reading possible; a queued row shown as its session is in the file too. A file that cannot be read is moved to `pending-dispatches.json.unreadable` (one copy, replaced by the next) and the list starts empty. A file with rows that cannot be read is copied there before the first save, with a `pending_dispatches_rows_skipped` flight event. The copy is removed when the person signs out of the relay. `VAPOR_MAC_PENDING_DISPATCHES_PATH` names another file. The marks file's rules apply: renders, the menu bar journey, tests, and a run that sets only `VAPOR_MAC_STATE_PATH` keep these rows in memory.
- **In-memory endpoint overrides**: Set `VAPOR_DAEMON_URL` and `VAPOR_BROWSER_URL` to point `Vapor` at a mock or staging server without mutating `UserDefaults`.
- **Open in Rex**: the store asks the daemon to show the session, then brings Rex forward through `RexPresenter` once the daemon says the session is there. Each request's flight event carries `ms`, `shown=` (Rex's app switched itself, so no AppleScript ran), and `latest=` (false when a later click took its place, and then the answer acts on nothing). `open_in_rex_replaced` is the daemon's 409 for a request it skipped in favour of a later one, and `open_in_rex_stale_failed` is an earlier click that failed after a later one. `OpenInRexTests` gives the store its own `RexPresenter`; a test that opens a session in Rex with the default one brings the running Rex to the front. The fallback script must compile against Rex's dictionary, where words such as `named` are terms: check a change to `RexFocusHelper.appleScript` with `osacompile -o /tmp/show.scpt script.applescript` on a Mac with Rex installed, which compiles and sends Rex nothing.

## Automated UI dogfooding (`agent-desktop`)

The deterministic scenario-server + `agent-desktop` dogfood harness brings windows in front, so never run it on the owner's active screen; run it in CI instead:

```bash
bash scripts/dogfood-ui.sh
```

The dogfood harness starts `scripts/scenario-server.py` (zero-dependency mock `vapord` + `vapor-browser` with scenarios `active-workspace`, `offline`, `empty-pool`, `limit-storm`, and `browser-missing`), launches `Vapor` with `VAPOR_MAC_WINDOW_MODE=1` into a `370×520` titled window, drives Sessions, Dispatch, Logins, Browser, Add login, and Settings via `.accessibilityIdentifier(...)`, verifies `SIGUSR1` state capture, and saves screenshots and logs to `dist/dogfood`.

To smoke-test the scenario server standalone (headless, no UI):

```bash
python3 scripts/scenario-server.py --self-test
```

## README and site screenshots

- `docs/images/*.png` are rendered by the app's own SwiftUI views with synthetic state (`Sources/VaporApp/MarketingRenderer.swift`, `Vapor --render-marketing <dir>`). No window opens and no daemon is contacted.
- After a change to the menu's look or layout, regenerate them with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer bash scripts/render-marketing.sh`, inspect each image, and commit them with the change.
- Refresh the checkout example in the `vaportown/vaportown` product tour. Set `VAPOR_TEST_IMAGES` to an empty directory and run `bash scripts/check-apple.sh debug VaporAppTests.MarketingTourTests`. Inspect the draft, started, usage, answer, and reply views. Save the ten images with `cwebp -lossless -exact` in `apps/web/public/product/tour`, preserving the names and pixel dimensions.
- Keep the sample data plausible and free of personal names, provider logins, and paths. Keep README claims to what ships. Dispatching sessions requires Rex. An Antigravity quota error in a log alone cannot trigger a switch.
- Trace Claude sign-in from the local harness menu to `openBrowserSignIn` in `PoolStore.swift`. Vapor Browser opens the usage page for that harness.
- Verify **Check for reset** and **Claim reset** with `ClaimResetRequestTests` and the menu handlers. Both request redemption. Use synthetic replies and leave live offers untouched.

## Review the Mac instructions

Use [Cumulus](https://github.com/vaportown/cumulus) 0.16 or later to trace host, browser, and app changes to the instructions they affect. Run these commands from the repository root.

<!-- watch[review.scope] -->
```sh
cumulus affected --since origin/main --selectors --json
cumulus coverage --since origin/main --fail-on-loss --fail-on-exclusion --candidates
cumulus candidates --uncovered
python3 scripts/check-cumulus.py
```

<!-- watch[review.scope] -->
The last command runs `cumulus test`. It then runs `cumulus probe` on each edit in `scripts/fixtures/iphone-journey-mutations.json` and `scripts/fixtures/journey-document-mutations.json`. These separate runs keep large journey maps within the scan budget. The probes check the affected and broken claims, including nearby edits that should leave every claim alone.

<!-- watch[review.scope] -->
Replace `origin/main` with the pull request base if it differs. Stage new paths before comparing coverage. CI fails when surviving text loses its last claim or a document leaves the registry at the same path or in a unique exact move. Inspect `unregistered` for deleted files and moves with edits. A candidate flags a term added to or removed from unmarked text. Read both versions. A candidate alone leaves the exit code at 0.

Read `cumulus explain ID` for each result. Match each entry in `sourceFindings` to `sources[index]` in [the registry](cumulus.json). An empty array can mean a passage changed, a review came due, or a prerequisite changed. Inspect the text with `cumulus chunks ID --jsonl`.

Add `--changes-only` to `affected` to isolate source changes and their dependents. The filter skips edits to the text alone. Changing the Accessibility requirement beside “global shortcut works” in the README reopens `dispatch.diagram` even when the shortcut code stays the same.

Test the implementation and the instructions separately in [the regression cases](cumulus.tests.json). Copy paths from `git ls-files`. Use `"kind":"document"` to change a qualifier beside a quote. Keep the quote intact and list every claim that should reopen, including dependents. Pair the edit with a nearby change that should leave the claims alone.

<!-- watch[review.scope] -->
For a complete list of checkpoints, point to the journey’s `steps` array. Use `"each":"/image"` with the ordered filenames in `equals` to catch added, missing, or reordered images. Watch `"each":"/action"` separately. Keep individual pointers for partial lists and a quote on each result you describe. Compare the actions and results with the runner and tests.

<!-- watch[review.scope] -->
Try the `replay.writing-action` case in memory. Only `journeys.replay` should reopen, with an empty `broken` list. Use `"expectBroken":[]` for this edit. Include `journeys.replay` in `expectBroken` when an image differs from the ordered list.

<!-- watch[review.scope] -->
```sh
cumulus probe vlint.journeys.json --pointer /journeys/compose-above-sessions/steps/2/action --value '"Use the earlier draft."' --json
```

Save `cumulus record ID supported --evidence 'Source, revision, and result' > review.next.json` after verification. Inspect the diff before replacing `cumulus.reviews.json`. The `affected` report keeps source changes in view after review. Run `cumulus check --require-reviews` before pushing to find unresolved claims. CI requires evidence for every claim.

## Home view journeys

Cloud client changes require the Worker golden fixture in `Tests/VaporMacCoreTests/Fixtures/cloud-contract-v1.json` to match `vaportown` byte for byte. Run `bash scripts/check-apple.sh` on macOS for the native auth-race and subprocess cancellation tests as well as core tests. `bash scripts/check-ios.sh` and `bash scripts/check-ios.sh Release` verify generated APNs configuration and both companion builds. No test may use a live token or provider login.

The offscreen `cloud-host-and-auth-recovery` journey renders shipping Mac views with synthetic host, relay access, and device-approval state. Replay it directly with the pinned `vlint walk` command below. It checks layout and state projection. The Worker integration and Swift network tests cover protocol behavior. Signed iOS distribution and live APNs delivery need separate live evidence.

Cloud fixtures use an injected cloud connection mode with a fixture token while keeping a saved local endpoint. Initialization overrides the local endpoint to skip Keychain, disables lifecycle connections, and injects no-op service and auth writers. Check recovery after a disconnect and a relay refusal. Verify that you can retry, sign in again, or check access without starting or installing the local daemon. Run `CloudRecoveryTests` to verify access checks and recovery with mocked HTTP.

<!-- claim[journeys.replay] -->
Read [the journey map](vlint.journeys.json) with the pinned release. The map lists the steps without launching an app. The runners write checkpoints to `VLINT_WALK_DIR` during a replay.

```bash
vlint_package=https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz
bunx --package "$vlint_package" vlint map
```

Replay the SwiftUI Home and main window views offscreen with synthetic data. In the same shell, pass several names to share one render. Pick the command for the views you changed.

Run the offline chat replay on a Mac with full Xcode and Metal. It prohibits activation, uses a synthetic model, and needs no dedicated display. Stop a download and resume setup. Check that an empty reply leaves the model installed. Choose Test offline, confirm the download count stays the same, and check that the reply appears in the panel and both window widths. Verify that clearing chat preserves the unsent session prompt. Set `VAPOR_TEST_BUILD_JOBS=2` when sharing a Mac with other Swift builds to limit memory pressure during tests and replays.

<!-- watch[chat.local] -->
```bash
bunx --package "$vlint_package" vlint walk on-device-chat on-device-folder on-device-new-file
bash scripts/check-apple.sh debug VaporAppTests.OnDeviceChatTests
bash scripts/check-apple.sh debug VaporMLTests.VaporLocalAgentTests
bash scripts/check-apple.sh debug VaporMLTests.NativeToolTurnTests
bash scripts/check-apple.sh debug VaporMLTests.SharedModelCacheTests
```

The folder journey uses the same local file tools against a temporary project and a synthetic chooser. Review the file diff and compare Before with After. After Apply, ask Vapor to run the tests. The draft should stay in the editor with guidance to name a file or paste a failure. Ask which value is in the file without naming it, then repeat after Undo. Both replies should use the current file. A newer edit saved outside Vapor must survive a stale approval. When two edits are ready, save one and discard the other. The next question should read the saved file.

The new file journey uses the same offscreen Mac runner. Check that Stop keeps the file name and instructions without replacing the chat draft. Inspect the proposed contents at 320 points. After saving, test the model again with too little memory. Undo must work in the menu and window without a download or another prompt. It must require confirmation and preserve a file changed by someone else. An occupied name must fail before the model runs.

Use a separate macOS user and the signed release to verify a cold load, an offline reply, cancellation, and a second request from an SDK client. This check needs an installed model. Keep model downloads explicit and live credentials out of fixtures.

Compare session layouts with [windows of work](docs/session-windows.md). The `session-work-windows` journey needs macOS with full Xcode. It runs entirely offscreen without the dedicated display runner. Review `index.html` beside the checkpoints to compare the same sessions in Map, Latest, and Cards. Check the selected session, question, and unsent draft through zoom and Fit to window. Keep reports from personal observations local.

Run `vlint walk session-work-windows` with the pinned version below to compare the eight invoice checkpoints with the terminal’s `find-session` journey. Both use [the same invented sessions](https://github.com/vaportown/vapor-spec/blob/20404009c2fb3b69fce894685b76d9c315a86279/fixtures/session-grid/windows.json). Keep `scripts/fixtures/session-windows.json` byte-identical to that example. Give the views only the events through the current minute. The reply checkpoint uses the same editor with a synthetic read so the draft stays visible below the selected result without a live host. Check answers after the selection and marks have been applied.

For the optional `session-window-model` comparison, use full Xcode on an Apple silicon Mac with a test store containing EmbeddingGemma 2 and its installation receipt. It uses only generated sessions and hidden windows. No display runner is needed. With the pinned package above, run `VAPOR_MODELS_DIR=/path/to/test-models bunx --package "$vlint_package" vlint walk session-window-model`. Compare the key, outlines, and avatar colors at both widths. Check the last topic after selecting it in the narrow menu. To replay a redacted workload, use the [single-sample instructions](docs/session-windows.md#replay-the-current-local-list). Keep personal samples and their reports private. If the model is unavailable, use `session-work-windows` for the fallback, then run `bash scripts/check-apple.sh debug VaporAppTests.SessionMapControllerTests` for interrupted reads, a busy model, and access loss.

Replay `vlint walk session-harness-switch` offscreen on a Mac with Xcode and Metal. The synthetic reader prohibits activation. At 320 and 560 points, expand the earlier Claude chapter. Retry after a slow read and compare the two conversations’ first turns. The host then withdraws access. The second retry must restore only the current Codex conversation.

Run `vlint walk mission-notes` with Xcode and Metal on a Mac. The offscreen test prohibits activation and uses synthetic sessions. Check both widths, including the chooser after the original session disappears. Opening a shared Mission pin must leave each private session note closed.

Run `vlint walk forum-images` with Xcode and Metal on the dedicated Mac runner. This journey prohibits activation. It opens a synthetic session’s saved post at two widths, checks that the first visit reads no file, recovers from a denied preview and verifies that collapse clears the image.

Run `vlint walk review-app-tab` with Xcode and Metal on the dedicated Mac runner. The view stays offscreen with activation prohibited. Inspect both widths. Cancel must leave the library untouched. Retry must link the saved copy once. Adding an item must leave the shared tabs unchanged.

Run `vlint walk menu-link-review` with Xcode and Metal on the dedicated Mac runner. The transparent panel stays offscreen and prohibits activation. Check the first click, Dismiss and the hover preview at both widths. A test handler records the one intended open. Replacing the summary during a press must leave the new link and session closed.

Replay `vlint walk panel-layout` on a Mac with Xcode and Metal. This offscreen test prohibits activation and uses a temporary preferences suite. Resize Forum, collapse it with Command-J, and switch sessions. The saved height belongs to the original session. A failed removal keeps its pin until the host confirms a retry.

Run `bunx --package "$vlint_package" vlint walk session-linked-cards` with full Xcode to check link targets and gaps in Recent. For a local comparison of scroll work, run `VAPOR_GRID_WORK=1 bash scripts/check-apple.sh debug VaporAppTests.SessionScrollWorkTests`. Both run offscreen. The timings include layout and layer submission. Only the dedicated display runner can measure frame cadence.

```bash
bunx --package "$vlint_package" vlint walk home-harnesses-and-sessions onboarding-first-run home-daemon-recovery cloud-host-and-auth-recovery
bunx --package "$vlint_package" vlint walk browser-open-and-recovery needs-you-badge compose-a-prompt dispatch-failure-recovery
bunx --package "$vlint_package" vlint walk main-window-sessions inspect-local-health landing-pull-requests
bunx --package "$vlint_package" vlint walk keyboard-sessions keyboard-missions system-settings-recovery
# On a Mac with full Xcode and Metal, scroll and drop a session while the target changes.
# Then check Projects after a reconnect and a new arrival. The original three keep their places.
# The replay runs offscreen, prohibits activation, and uses no live host.
bunx --package "$vlint_package" vlint walk move-sessions
# On a Mac with full Xcode and Metal, check the order before and after a Mission disappears
# during a drag. This replay runs offscreen, prohibits activation, and uses no live host.
bunx --package "$vlint_package" vlint walk move-missions
# On a Mac with full Xcode, check outside clicks during menu dismissal in a hidden window with activation disabled.
bunx --package "$vlint_package" vlint walk menu-dismissal
bunx --package "$vlint_package" vlint walk read-session-chapters session-harness-switch
bunx --package "$vlint_package" vlint walk mac-turn-image
bunx --package "$vlint_package" vlint walk mac-turn-reply
bunx --package "$vlint_package" vlint walk session-grid session-work-windows panel-layout
bunx --package "$vlint_package" vlint walk edit-live-conversation
# On macOS 14 or newer with full Xcode, keep activation prohibited and the window hidden.
# Compare the middle proof lines before and after the chapter arrives, then withdraw it during a 40-point move.
# In the second session check the wrapped title, then scroll from the last instruction to the first.
bunx --package "$vlint_package" vlint walk read-changing-reply
# Full Xcode and Metal on macOS 14 or newer. Keep activation prohibited.
# Check the unfinished character in the same reply while hiding and showing
# app cards, shrinking the reader to 240 points and withdrawing the grant.
bunx --package "$vlint_package" vlint walk session-extension-cards
bunx --package "$vlint_package" vlint walk review-mission-answer compose-above-sessions meeting-notes panel-library panel-files read-sketch
bunx --package "$vlint_package" vlint walk share-session-question
bunx --package "$vlint_package" vlint walk review-session-input

# For edit-live-conversation, use macOS 14 or later with full Xcode and Metal.
# Check summaries stays beside Last result and the turn 1 excerpt. Check the
# empty chapter stays hidden in scene-excerpt.png. Verify the title and chapter appear
# above a single labeled answer. Inspect both sides of turn 4 while it is being
# summarized. Before scene-pending.png, jump from the last plate to Summary
# and back with Latest. Check that withdrawal retires both controls without
# moving the selection or sending the draft. In scene-newer-reply.png check that the completed turn 3
# remains above the later reply after the original preview expires. Check that
# scene-summary-gap.png keeps turn 3 when the host withdraws the later reply.
# In scene-original-retry.png a timed-out read leaves turn 4 and the draft intact.
# In scene-original.png check the summary and full reply together, then Hide.
# In scene-turns-retry.png the earlier turns are unavailable but turn 4 remains.
# In scene-turns.png read turns 1 to 3, then hide them without changing the draft.
# The offscreen fixture serves only the requested exchange or chapter. It never calls the CLI.
# The notice names turn 4 and disappears as soon as that summary arrives.
# Check History, Reply inside the field and the correction below the prompt.
# The editor, draft and selection must survive the first chapter and the next answer.
# Keep activation prohibited. Review the full address for the printer’s proof,
# withdraw the link, and confirm it closes. Check the two-line draft, loss of
# access, and one fresh reply. Compare the review card at 1,210 and 390 points.
# At 320 and 560 points, check that a replaced turn leaves Steer now and Queue
# beside the same draft. Compare the outgoing instruction after one accepted
# press with the summary above it. The synthetic host rejects an old turn.
# Display timing needs the dedicated Mac display runner. This walk only checks frames.

# For mac-turn-image, use full Xcode on macOS. Check the offscreen review, cancellation and lost access at 320 and 480 points. Verify the first-page and first-frame disclosures at 320 points. Check the smaller preview requires fresh approval after exceeding 256 KiB. This replay runs without a phone or sign-in.
# For mac-turn-reply, use full Xcode on macOS. Check the offscreen literal link destination, time limit and cancellation at both widths. The fixture simulates lost access before approval.
# For panel-library, check Replies only, explicit inclusion of writing, and turning saving off in the offscreen Mac replay.
```

The keyboard replay sends synthetic events to the main window handler with activation prohibited. Keep marked text, menus, editors, and lists in that order when routing keys. Escape leaves one layer per press. Check arrows against displayed rows after filtering and resizing. Verify a visible touch action on a dedicated iOS runner with `ios-prompt-history`. Check menu handoff with `bash scripts/check-apple.sh debug VaporAppTests.MenuKeyboardTests`.

The Settings replay draws the same rows used in General. Run `bash scripts/check-apple.sh debug VaporAppTests.PermissionRefreshTests` to exercise delayed and out-of-order replies. Run `bash scripts/check-apple.sh debug VaporAppTests.AutomaticSummaryTests` for a return during a policy change. The offscreen summary replay uses a synthetic host and spends no fuel. In `system-settings-recovery`, inspect the seconds in `settings-summary-allowance.png` and the first-turn advice in `session-summary-setup.png` at 320 points. Opening the disclosure reads the policy once and leaves consent unchanged. Inspect `session-summary-cutoff.png` at 320 points. The review should explain that a first turn at or before the displayed second rules out summaries for later replies and suggest starting a new conversation. The review reads the policy and model list once each. Run `bash scripts/check-apple.sh debug VaporAppTests.IntelligenceSettingsTests` to check the first summary, a busy helper and a fuel pause at narrow and wide sizes. Test a real login and a microphone grant on a dedicated Mac with permission from its owner.

Run `bunx --package "$vlint_package" vlint walk onboarding-first-run` offscreen on a Mac with Xcode and Metal. Check the separate OpenCode commands in Welcome and the narrow copy failure and retry. In General, choose a project. Switch to Logins and back. Check that the previous buttons can’t start setup, then choose the folder again and review both services. Check a pending charge before choosing Ollama. Lose a reply and leave General. Check that Welcome and General both ask you to check Terminal before you can copy a command or start setup again. Confirm that you looked, then try an older CLI. The replay supplies a private clipboard, folder and terminal responses. It never opens a picker or terminal. Run `bash scripts/check-apple.sh debug VaporAppTests.OpenCodeTerminalTests` to check the fixed arguments, project identity and ambiguous replies with disposable scripts.

The Home replay renders all of its views in one pass. Inspect the same directory for `read-session-chapters`, `session-grid`, `compose-prompt-history`, `selected-attachment-preview`, `recovery-actionable-errors`, `menu-bar-opens-app`, and `public-workflow-reference`. Use the offscreen `read-session-chapters` checkpoints to compare Thinking, Waiting for client status, and Searching while the fourth turn is summarized. Check the chapter before the latest turn, the original text during an update, and Send at the narrowest width. After the summary disappears, choose Retry chapter history. Compare `session-chapters-withdrawn.png` with `session-chapters-recovered.png`. The host must confirm turn 4 again before the reader shows it. Then compare `session-chapters-older.png` and `session-chapters-confirmed.png`. If the list still shows turn 3, verify that the missing turn 4 notice stays visible until Retry confirms the newer page for this session. Verify that hiding setup leaves both Find on this Mac and Add login available.

In the same offscreen replay, inspect `session-chapters-rebound.png` at 320 points. The synthetic Mac has only recorded activity. Choose Share summaries with iPhone, then Allow summary sharing. Check the advice to try again when a chapter summary appears. The replay uses a local fixture and generates no code. Run `bash scripts/check-apple.sh debug VaporAppTests.SessionChapterRetentionTests` for interrupted checks, an unavailable reader and a confirmed chapter. A real scan requires two dedicated devices.

The compact replays press controls in hidden windows. Review an answer to a Mission without sending it. Type above a busy grid, expand the editor, and read an earlier draft. The prompt and selection must survive both actions. Run `CompactJourneyTests` for these checks without rendering the other journeys.

The pinned `vlint walk meeting-notes read-sketch` also exercises the shared iPhone reader against an isolated encrypted store after session removal and a visit change. Inspect the drawing and source fallback at 320 points. This replay runs offscreen on Mac. Verify actual phone touch handling on a dedicated iOS runner.

The Logins Settings checkpoint (`35-main-settings-accounts.png`) shows **Claim reset**, a measured Trail range, a reset-first estimate, and a harness without an estimate. `TrailRunwaysTests` checks missing and malformed facets, stale readings, and changed enrollments.

<!-- claim[reset.recovery] -->
The offscreen sign-in replay uses the same warning as Vapor for Mac. Inspect **Open Sign-In** and **Retry** in the Home panel. The replay draws both buttons without signing in or requesting a reset.

Run `vlint walk system-settings-recovery` offscreen with Xcode on macOS. In `session-summary-cutoff.png`, check that the 320-point review shows the result of one saved summary lookup above Settings on this Mac. Check that Refresh settings and Open new prompt remain visible. Run `bash scripts/check-apple.sh debug VaporAppTests.SessionBindingTests` for a late result, a closed review and a successful retry.

Use the pinned `vlint walk system-settings-recovery onboarding-first-run` offscreen with Xcode on macOS. The synthetic host has limited Claude capacity. Check the untouched consent screen, the 320-point local OpenCode selection and all three backups in order. The replay must make no change to summary settings. The automatic summary tests also withdraw access offline and reject a stale decision after a host change.

The `main-window-sessions` journey draws the main window (`Sources/VaporApp/MainWindow/`) at its default and minimum sizes with synthetic sessions, and once as the `NSWindow` with its title bar. `42-main-window-chrome.txt` beside that image records the measured title bar height and which view a click in the title strip reaches: the app's controls must be `content:` and the empty strip `content:DragView`. `SessionBrowserTests` (filter, selection, and facts) and `MainWindowKeysTests` (which key means what, and when a text field keeps it) run on Linux. To open the window in the scenario harness, launch with `VAPOR_MAC_MAIN_WINDOW=1`.

The `dispatch-failure-recovery` journey draws a prompt that `vapord` is slow to take, one it never answered, one Rex refused, the panel that explains each, a prompt kept across a relaunch, one whose 15 minutes for a late session have passed, two that cannot be told apart from one listed session, and the divider dragged to another width (`Sources/VaporApp/SnapshotRenderer+Dispatch.swift`). It is offscreen like `main-window-sessions`, so run it directly. A timed-out request is an unknown outcome, and a row is a prompt the person sent, so `PendingDispatchLedger` never removes one on a guess that could be wrong. Three things remove a row: Dismiss, the daemon's reply naming its session, and an adoption with one reading only: one unanswered row and one unclaimed session fit each other, on the same connection, with the same prompt and project, the session absent from the row's `known_sessions`, the session list loaded, no request with that prompt and project in flight, no earlier unanswered attempt (dismissed or sent again) that could own the session, and the Mac not in doubt (the row names it, the connection is local, or the relay lists exactly one; zero is not one). A queued row is shown as a matching session for display only, and a timeout puts it back. When the match is in doubt the row stays, reads `a listed session may be this one`, and can be dismissed. After 15 minutes with the session list loaded (`PoolStore.sessionsCurrent`) and no such session, the row says Launch unconfirmed. Check launch reads the saved receipt when available. Edit draft comes before any action that sends another prompt, and the panel names the destination and warns about duplicate fuel use beside Send again. A refused row hides the daemon's failed copy of it from its own 15 minutes only, and Dismiss or a retry that opens a session shows that copy again. `PendingDispatchTests`, `PendingDispatchSequenceTests` (240 seeded interleavings of send, reply, session listed, timeout, retry, dismiss, and a list reload, checked against a model that knows what the daemon did with each send), `PendingDispatchFileTests`, `TransportFailureTests`, and `PaneSplitTests` run on Linux and stay off the disk and the clock, for the `core_test_ms` budget. `VaporAppTests` (`DispatchTimeoutTests`, `PendingDispatchStoreTests`, `CloudExpiryTests`, `SessionGridAppTests`) runs the timeout, the relaunch, the unreadable file and unreadable rows, a connection switched mid-request, the slow-daemon note, the relay's 401, and the arrow keys over prompt cells against a mock `URLSession`. Hover, the drag, and the resize cursor need a live run.

`scripts/smoke-main-window.sh` opens the shipping window against the scenario server for a few seconds, has the app draw itself (title bar and window buttons included) to `main-window.png`, checks the facts it wrote beside it (visible, key, regular activation policy, app menu, connected, and sessions listed), and quits. On its own it sends no clicks or keys. It needs no Accessibility grant, though it puts a window on screen, so never run it on the owner's active screen; run it in CI instead:

```bash
SCENARIO=active-workspace bash scripts/smoke-main-window.sh
```

Give it `SCRIPT=steps.json` and the app drives its own window (`Sources/VaporApp/MainWindow/MainWindowDriver.swift`): it posts key and mouse events to itself, so the key monitor, the app menu's key equivalents, text fields, and buttons run as they do for you, with no Accessibility grant. Steps are `{"key": "down"}` (`up`, `return`, `escape`, `delete`, `tab`, or one character, with `"cmd"`, `"shift"`, and `"option"`), `{"type": "text"}`, `{"click": [x, y]}` (`"count": 2`, `"right": true`), `{"hover": [x, y]}`, `{"wait": 0.4}`, and `{"shot": "name"}`; points are from the top-left of the window's content, a shot's pixels divided by two. After every step it appends the window's state to `steps.json` (pane, selection, filter, first responder, open menu, notice, and whether the app is active and in front), and `focus-log.json` lists the sessions the app asked the mock daemon to bring forward in Rex. The event driver uses coordinates. For offscreen control checks, enable accessibility on the test view and follow the native controls in `CompactJourneyTests`. Use this to reproduce a keyboard or focus bug before fixing it and to verify the fix; the mock daemon also answers `GET /v1/plugins` and `POST /v1/plugins/reload`.

The last three Home checkpoints keep one hidden menu open. Check the title and live activity, keyboard row actions, and dismissal when a different session takes the same place. The prompt’s selected word must survive. Use `VaporAppTests.MenuSceneTests` to verify that only changed labels lay out again. The display run also records how many menu titles survive a scroll reversal. It must run on a dedicated display.

Use macOS for Home replays. Check the Needs you, Working, and Ready sections, prompt controls, footer, attachment chips, history, menu bar badge, and daemon recovery. Keep live typing, keyboard dispatch, tab closing, Add login, and Settings navigation on the CI scenario runner. Never run a check that brings a window or Simulator.app in front of the owner's active screen.

The browser journey shows open tabs and a recoverable error on Home. Settings → Tools shows an empty browser, a stopped service, or a missing installation. `⌘⇧B` opens the browser from the panel and the main window, including when `vapord` is offline; clicking a tab row shows that specific tab. `BrowserOpenTests` exercise typed `listTabs` -> `openTab` (only when empty) -> `showWindow` RPC, service-start failure, installer recovery, and repeated-click protection using a mock `URLSession` and injected process callbacks. Run headless native tests with full Xcode selected: `bash scripts/check-apple.sh`. Its windows are never ordered onscreen, so the journey may run directly.

The `menu-bar-click-recovery` journey presses the registered status button while Vapor is hidden and the daemon is offline. It checks the panel on its display, dismisses it with a second click and Escape, then checks main-window recovery if the panel cannot stay ordered. It brings the panel in front, so never run it on the owner's active screen; CI runs the journey against the packaged debug app:

```bash
bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk menu-bar-click-recovery
```

## iOS view journey

Use the dedicated simulator runner to replay the companion screens, access recovery, host selection, and the share extension with synthetic input.

```bash
bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk ios-cloud-state-recovery
bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk ios-share-to-prompt ios-access-and-hosts ios-prompt-history ios-meeting-notes ios-session-return ios-session-activity
```

In `ios-access-and-hosts`, follow the draft through the four model picker screenshots on the dedicated iPhone runner. Expanding Frontier leaves Auto selected. Choosing the tier disables Send until you pick a Mac. The prebuilt host-access job holds each access step while the runner captures its own simulator.

In `ios-access-and-hosts`, compare the microphone row with dictation and meeting controls after granting and revoking access. The simulator supplies the permission and model. Run `bash scripts/check-apple.sh debug VaporMacSpeechTests.MobileRecordingTests` for late replies and repeated requests. Check interruption and captured audio separately on an authorized iPhone.

Replay `ios-meeting-notes` only on the dedicated iPhone simulator runner. The test uses synthetic speech and an encrypted temporary store. Stop, resume, then close Vapor while it records. Reopen and check the warning about missing audio and the first two sentences. After a lost save receipt, retry and read all three sentences in the original meeting. Its duration excludes the five-minute break. Remove the session, reopen the same meeting from All notes, then choose Auto. Check that the transcript closes and the prompt stays intact. Choose Mac Studio to reopen it and confirm that changing to the offline MacBook hides it again. Run `bash scripts/check-apple.sh debug VaporMacCoreTests.MeetingNoteTests` to verify every byte of the longer transcript across a relaunch and retry. A physical microphone, background recording and recognition accuracy require separate device testing.

Run `vlint walk ios-session-browser` with the pinned version on the dedicated iPhone simulator runner. An explicitly shared handoff shows a Browser pin above the originating conversation. Tap it, then advance to the permission request. Verify the shared tab disappears and the permission remains visible. This synthetic journey opens no live page. Pairing, device presence and remote controls require a separate authorized device check.

Run `bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk ios-session-question` on the dedicated simulator runner. Confirm the exact choice, quit after the response is lost, then check the receipt in the same session without scanning again. The simulator stores only synthetic receipt data. Verify camera scanning, Keychain persistence and delivery separately on an authorized test Mac and iPhone with the mailbox enabled.

Run `bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk ios-session-input` on the dedicated simulator runner. Queue a message, cancel it, then steer as the synthetic turn ends. Check that Edit message restores the declined text without sending a reply. Test the camera and a live authorized device separately.

Run `bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk ios-session-permission` on the dedicated simulator runner. Check the literal file name, recipient, one-time scope, cancellation, confirmed rejection and the response to withdrawing the grant during review. For a new permission, advance to the deadline while Review is open and check that the request and approval controls disappear. This synthetic journey uses no camera, device credential or remote session. Pairing and real delivery require separate device checks.

The writing replay searches Recent prompts, reopens a draft after relaunch, and checks that pressing and holding Add attachment shows a hint without opening the picker. It also checks the guidance above the keyboard when the phone is offline or a launch reply times out. After a timeout, only Send again can repeat the unchanged prompt. The Mission check opens a prompt as a brief on an online Mac and returns to the original draft.

The dedicated runner needs Xcode, XcodeGen, and an available iOS simulator runtime. The script creates a fresh simulator and checks the app's state before capturing each preview. If only the system bars have appeared, it retries the screenshot without repeating the action. The limit of eight captures includes one allowed simulator timeout. The next attempt uses a fresh file. A blank XCTest attachment fails immediately. Inspect every PNG for the expected content and check `runner.json` to confirm the simulator was removed. The simulator starts without the services in `scripts/quiet-ios-simulator.py`, such as Siri, Health, and Maps. Take a service off that list before you add a journey that needs it.

Preview initialization skips Keychain and lifecycle networking, blocks accidental HTTP, disables interaction, and never requests APNs permissions. The checkpoints cover onboarding, sessions and quotas on the selected host, and recovery after a relay refusal or expired sign-in. Live authentication and push delivery require separate evidence.

The offline Forum checkpoints use a fixture SQLite database in the fresh simulator. The real application queues a post, terminates, then reopens the thread with its original body and both pending operations.

The New session checkpoints open the real composer on a clean simulator, check that dictation is ready with the microphone idle, then focus the UIKit editor and verify the visible keyboard strip. The empty prompt cannot dispatch.

## Mac scroll timing

Run this test only on a CI Mac. It brings a window to the front, so never run it on the owner’s active screen. Use Debug, as CI does, because the speech tests require capture controls that Release omits.

```bash
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer VAPOR_SCROLL_RECEIPT=dist/scroll-performance.json bash scripts/check-apple.sh debug VaporAppTests.DisplayScrollTests
```

The compact window scrolls through 100 synthetic sessions at the display’s reported rate, up to 120 Hz. Compare the two downward passes at the same rate. The first keeps rows unchanged. After scrolling back, the second updates 16 headlines.

The receipt records main-thread display-link intervals, the maximum refresh rate, distance, visibility, changed rows, and each update’s zero-based sample index. These timings apply to Debug builds. A runner without a reported rate records that condition and skips the measurement.

For a pause on the first pass, compare `firstRunLoop` with `measuredIntervalsMs` and `mainThreadMs` at the same index. All four arrays use milliseconds. `observerMs` and `observerCPU` cover elapsed time and main-thread CPU between the early and late callbacks before a wait. `waitMs` and `waitCPU` cover the next span through wake-up. A display callback splits either span at the sample boundary. A nested loop suspends the outer phase until it returns. The wait can include work. These spans can overlap the AppKit calls in `firstPass`, so keep those measurements separate.

For a window with Missions, use `trackedMixed`. Its 84 sessions and 16 Mission managers fill the 100 records the Mac tracks. The earlier `mixed` stress test keeps all 100 sessions and adds 16 managers. Both passes edit the same rows. Compare `mainThreadMs` at `editIndices` and check `retainedEdits` to see how many edits kept the grid layout. A missing pass means the comparison did not finish.

## Rust SDK parity

Apple builds resolve the immutable Rust XCFramework declared in `Package.swift`. When updating the SDK, change its URL and checksum in the manifest and its release record in `Resources/Builtins/app-core-release.json`. Run `python3 scripts/check-app-core-sdk.py --release` to verify both pins, generated Swift bindings, surface tokens, and notices against the same GitHub release.

## Mission journeys

Run the pinned `vlint walk mission-browser` offscreen on a Mac with full Xcode and Metal. For a cold checkout, build the fixtures first with `VAPOR_TEST_BUILD_JOBS=3 bash scripts/check-apple.sh debug VaporAppTests.MissionBrowserSessionTests`. The replay prohibits activation and uses synthetic inputs. Check the current session at 320 and 688 points. A document change, lost session or removed pin must stop the handoff. A pin by itself cannot identify a page from a previous Browser process.

Replay `vlint walk keyboard-missions` on the offscreen Mac test runner with Xcode and Metal. The hidden window uses a synthetic host and prohibits activation. Compare the Mission highlight before and after Escape. Check that End and Home scroll to the last session and back. Return opens the Mission brief. The draft must survive all six steps.

Run the pinned `vlint map` and `vlint walk missions` directly, like `main-window-sessions`. Run the iPhone equivalents in `ios-cloud-state-recovery` on the dedicated simulator runner.

Use the pinned `vlint walk approve-phone-interval` on an offscreen Mac with Xcode and Metal. The two clients use an encrypted loopback connection and synthetic replies. Check both widths. The Mac must show the draft and fuel limit before one approval to preview. The person must then approve the exact changed interval. Done leads to a read of the confirmed Mission. The fixture needs no camera, live sign-in or model.

For agent-assisted editing, use the pinned `vlint walk edit-mission` on the offscreen Mac test runner with Xcode and Metal. Use the synthetic paused Mission. Inspect the two columns at 720 points and the stacked changes at 320 points. Check that a missing save receipt offers a read without another helper call or save. The replay uses a private URL session and scripted replies. It never launches a paid model or shows an application window.

On the dedicated iPhone simulator runner, run `bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk ios-mission-schedule-review`. Close one preview, then leave the app during a second preview. Both must release the simulated Mac and keep the draft and charge. Use a third code, ask the Mac to save and check the lost receipt. The replay uses a private channel fixture and one read. It never starts a camera, discovers nearby computers or calls a paid model.

On the dedicated iPhone simulator runner, run `bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk ios-mission-question`. Check Sessions should leave the question intact when only an earlier chat with the same words exists. Check again, inspect the two destinations and cancel without sending anything. Run `bash scripts/check-apple.sh debug VaporMacCoreTests.CompanionMissionChatTests` for changed sessions, withdrawn access and older hosts.

In that replay, open Edit brief and tap near the bottom of the title field. Tap Hide keyboard, then open Work class. The title must stay intact. The simulator host accepts only a session list read.

On the scheduled build check, look for the next run, fuel meter, and folded result without opening Budget. At 320 points, verify that the previous result and fuel stay visible above a pending Forum question. The interrupted change should still offer a retry.

The last three `vlint walk missions` checkpoints render the shared phone question view at 320 points wide on an offscreen Mac. Check that the draft survives a missing receipt and the separate Forum answer stays untouched. After a confirmed chat, verify that the previous conversation and a new Mission prompt remain available. Run the iPhone app itself only on a dedicated simulator runner. The recovery tests send the question only to a synthetic host.

The shared Mission views render a synthetic host ledger, an unconfirmed command, and a Forum answer received while an older host waits for fuel. Check the fuel-share upgrade notice on both platforms. A failed request for shares must clear the previous allocation weights.

`MissionWireTests` covers exact fuel units, host and cursor validation, and stable retry identities. `VaporAppTests.MissionRecoveryTests` checks that a grant with a lost acknowledgement is applied once and that an authenticated refresh recovers an exact Forum answer without a Mission revision change.

## Nearby summary reader

The `ios-session-activity` replay on a dedicated simulator also follows one synthetic session across a Codex to Claude switch. Check that Thinking stays above the recent tools, that the switch clears the prior summary, and that reading again requires a fresh tap. The relay supplies public labels and switch receipts. It can omit the switch reason and the current activity label.

On a dedicated iPhone runner, replay `ios-session-activity` with the pinned vlint command above. The simulator uses synthetic summaries and a separate input code. Expand an earlier chapter, queue a reply below the reader, then interrupt updates. Reconnecting should restore neither the reply controls nor the summaries. Run `bash scripts/check-apple.sh debug VaporTabLinkTests.NearbyHistoryTests` for headless loopback checks. Physical scanning requires two devices using the same vapor.town sign-in and local network. Use a synthetic session. In its Mac detail, choose Share summaries with iPhone, then Allow summary sharing. In the iPhone session, choose Read summaries and tap the code. Choose Continue on iPhone in the same Mac session and allow a reply. Test a different session’s code first. It must leave the prompt closed. Scan the matching code below the summaries, then choose Stop sharing on the Mac. Verify the phone clears the reader and prompt. Input itself remains separately managed under Continue on iPhone. Approval requests still require this Mac.

## Nearby file previews

On the dedicated simulator runner, use `bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk ios-nearby-folder`. Open Drafts and read Review.txt. Return to the folder, expand Review.png, and restore the split view. Find empty Archives on the next page. Open the image again and switch to MacBook. The previous preview must disappear. Return to Mac Studio, open the fresh offer, and stop sharing while the image is open. When the Mac shares again, open Files and select the text file. Disconnect and reconnect. The tab and its contents must stay closed.

On dedicated devices, use a disposable folder on a Mac advertising `files-directory-person-v1` and `files-preview-person-v1`. Share summaries for the same session, open Files, choose Share a folder with iPhone, select the folder, and review its name. Cancel first and confirm no folder appears. On a second visit, choose Share folder. Stop sharing or leave the file list during a read. No later page or block from that visit can open.

Run `bash scripts/check-apple.sh debug VaporMacCoreTests.NearbyFolderTests` for folder navigation and pending replies. Use `bash scripts/check-apple.sh debug VaporAppTests.FolderVisitCommandTests` for pipe deadlines. The encrypted loopback test in `VaporAppTests.NearbyFileDisplayTests` checks that withdrawal leaves the summaries available and disconnect clears the next preview.

Run `bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk review-session-mission` for the offscreen Mac approval at 320 and 720 points. Check the immediate refusal and the separate confirmation after a fresh request. Both clients use encrypted loopback with synthetic data.

Use a dedicated simulator runner for `bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk ios-session-mission`. Keep the running session, recover after a refused prompt, then compare the fresh code before approving. The simulated Mac spends no fuel. Use `bash scripts/check-apple.sh debug VaporAppTests.SessionMissionPhoneTests` to exercise both peers on encrypted loopback, including login changes, stale revisions, lost replies and withdrawal.

Use a dedicated simulator runner for `bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk ios-nearby-file`. Check that the closed Files chip names Build report.txt and its type before any text appears. Preview the text, dismiss a damaged PNG, and open Chart.png through Files. Disconnect and check that the preview clears. Run `bash scripts/check-apple.sh debug VaporAppTests.NearbyFileDisplayTests` for the image decoder and `bash scripts/check-apple.sh debug VaporAppTests.PanelFileTests` for Mac consent. A compatible host advertises `files-preview-person-v1`.

On dedicated devices, connect the same session for summaries. In Files on the Mac, open a permitted PNG or text file, choose Share preview with iPhone and confirm. Check the approved file name, type and size on the phone. The preview waits for a tap. Older shares may omit the name. Close the Mac preview while the phone is reading it. Check that a pending block cannot reopen the preview. Repeat after revoking access to the file.

## Music projects on iPhone

Use the pinned `vlint walk ios-session-music` on the dedicated simulator runner. The production panel opens synthetic project and WAV bytes, plays the WAV, prepares an export, and checks the two player links without using the system clipboard or opening a browser. Confirm that reopening the panel preserves the selected take and a second session has no access to either take.

For a device check, choose a .vmusic project and its WAV from Files. Save a copy, change a credited part in Vapor Music on the desktop, then choose the edit on the phone. Reopen both scores with their own player links. Confirm the originals still open in Files after you sign out.

## Suggested app on iPhone

Use the pinned `vlint walk share-session-tabs` for the offscreen Mac approval at 320 and 720 points. Compare both Files names and the selected tab. Cancel once, then approve in a fresh review. The fixture observes the choice without starting nearby sharing.

In `ios-session-tabs` and `ios-app-design`, tap New tab once in the folded header. Confirm that Apps opens and Expand becomes available before continuing. A second tap can close the picker.

Run the pinned `vlint walk ios-session-tabs` on a dedicated simulator. Change the Mac tabs during review and wait for the old list to disappear. Scan again and accept the layout. Clear Examples, check that the first letter enables Save without hiding the keyboard, then finish typing Pocket. Confirm a later review keeps the edited pin. Use `bash scripts/check-apple.sh debug VaporAppTests.NearbyPanelReviewTests` for the encrypted loopback checks.

On dedicated devices, use the same login, Wi-Fi and session. In New tab on the Mac, choose Share tabs with iPhone and check the names before showing the code. On iPhone choose New tab, then Scan tabs. Stop sharing before accepting and verify a new code is needed. After a new review, open a shared pin and check that no content appears automatically.

Use the pinned `vlint walk ios-app-design` on the dedicated simulator runner. The synthetic Mac sends one design and the phone saves into a temporary Apps folder. Withdraw the design before creation, then scan the replacement. Reopen Listening log from installed apps and check that River Light survived closing its tab.

Sign in to Vapor with the same login on both dedicated devices and open the same session. On the Mac, choose Share design with iPhone on the proposed tab. On iPhone, tap New tab and Scan app design. Inspect the fields, then choose Review app. Stop sharing on the Mac and confirm the create action disappears. Use a new code, create a copy, save an item and check the other device cannot see it. Check that a different session, an expired code and a signed-out phone cannot load the suggestion.

## Forum images on iPhone

Run the pinned `vlint walk ios-forum-image` on the dedicated simulator runner. Open Build checks while the synthetic Mac shares an identical copy. The post offers a preview only after the Mac shares the referenced file. Open the chart, withdraw access and return to the caption. On paired devices, share the PNG from Files on the Mac with the iPhone reading the same session. Check that closing the preview on the Mac removes the image from the phone.

## Shared reading on iPhone

Run `bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk ios-nearby-reading` on a dedicated simulator runner. Find a passage in the shared PDF, check the on-device meaning search or its text fallback, and return to the prior page. Change the saved copy on the Mac. The old tab must disappear while session updates continue. Open the revised copy, filter for pages without text, and compare the edit request with the saved text hashes. The simulator supplies a synthetic Mac and a separate session code. Check that inserting the request leaves an unsent draft, then disconnect and verify the reader and editor close. The phone has no library access.

Run `bash scripts/check-apple.sh debug VaporAppTests.PanelLibraryTests` for offscreen consent and cancellation. Run `bash scripts/check-apple.sh debug VaporAppTests.NearbyLinkDisplayTests` for encrypted loopback with synthetic replies to the local article lookup. Run `bash scripts/check-apple.sh debug VaporMacCoreTests.NearbyReadingTests` for delayed replies after closing and reconnecting. On dedicated devices, remove a shared article on the Mac while it is open on the iPhone. Verify that the session remains readable and the article disappears.

Run `bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk ios-session-panel ios-panel-pins` on a dedicated iPhone simulator. Choose an app, revisit it, and close every tab. The empty picker can reopen the approved PDF without granting library access. Resize the panel, rename and move a pin, and check the empty Mission after leaving the session. Only pinned tabs return during this signed-in visit on this iPhone. Opening a document still requires its own permission. Music links to the public player. Check Vapor Browser pairing, installed apps, and device handoff separately.

On two dedicated devices using the same vapor.town sign-in, share summaries for a single session. Open a saved article on the Mac and choose Share with iPhone. Confirm that the phone receives just the title and site before a tap. Stop sharing the article or close its Mac tab and verify it clears on the phone. A new article needs its own confirmation.

Run `bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk ios-live-summaries` on a dedicated iPhone simulator runner. Choose Show original on the submitted prompt and expand the current chapter. Keep the prompt and turn 4 open while the next summary is pending. Check that “No summary yet for turn 5.” appears below Turn 4. The highlight passes once, or stays off with Reduce Motion. When Latest turn 5 appears, the notice disappears and turn 4 moves to the earlier section. Open and close the separately shared PNG. Disconnect, reconnect, and read the summaries again. Turn 5 should return without the file. The fixture supplies summaries and a PNG. The summaries grant excludes original replies.

Run `bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk ios-turn-image` on a dedicated iPhone simulator runner. Check the turn label and confirmation before opening the chart. Rotate the phone, withdraw the image and try the damaged copy. Verify a new scan needs a fresh confirmation. Choose Use test PDF preview and check the first-page label before and after opening the image. This fixture supplies a generated page and image block in memory. It does not use a camera or a network. Run `bash scripts/check-apple.sh debug VaporAppTests.NearbyTurnImageTests` for encrypted loopback, expiry and refusal after editing the second PDF page. On dedicated devices, confirm the vapor.town sign-in and session match before scanning the Mac’s image code. Check that closing the Mac share clears the phone, and that a summary code cannot open the image reader.

Run `bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk ios-turn-reply` on a dedicated iPhone simulator runner. Check the separate confirmation, long original, collapse, withdrawal and damaged response using the synthetic reply. Run the encrypted loopback tests above for a second viewer and changed text. On dedicated devices with the same vapor.town sign-in, open the latest completed turn on Mac, choose Share original reply with iPhone and review its literal text. Allow sharing, open that session on iPhone and choose Scan original reply. Verify that a summary or image code fails and that stopping on Mac clears the phone.

## Missions in the iPhone session list

Use `bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk ios-mission-grid` on the dedicated iPhone simulator runner. The synthetic Mac accepts only reads. Read the folded result on the paused Mission, expand it, then collapse it and rotate. The same Mission should stay open. Swipe back, open the withdrawn Mission and return to its surviving session. Run `bash scripts/check-apple.sh debug VaporMacCoreTests.CompanionMissionGridTests` for colliding identifiers, grouped sessions, stale reads and changes in access.

## Session history journey

To check Reply through a disconnect, start from the repository root on a Mac with Xcode and Metal. The [offscreen journey](Tests/vlint.journeys.json) uses an isolated session and a simulated connection. Keep activation prohibited. Compare the same draft at 560 and 320 points, then inspect the disconnected and restored states.

```sh
(cd Tests && bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk reply-and-reconnect)
```

Use the pinned `vlint walk read-session-chapters main-window-sessions session-harness-switch keep-reading-session session-work-windows` with full Xcode on macOS. The offscreen fixtures cover the request and answer, opening Previous chapters, a stale page, a retry and withdrawal. Compare the same line of a long prompt when the reply arrives below it and when a question arrives above it. Keep approvals, questions and existing browser tabs visible with Session details closed. At 320 and 560 points check the plain request with Copy on its right, one yen result on the left and the unsent reply. Run `bash scripts/check-apple.sh debug VaporAppTests.SubmittedPromptTests` to switch to formatted and folded requests, reopen the source and verify exact copies. Keep just one summary mark in the current chapter while history catches up, including when a newer original reply is visible. Opening Session details must leave the editor in place.

In the offscreen `read-session-chapters` replay, inspect `session-chapters-newer-reply.png` at 320 points. Keep the checksum result for turn 3 between the download and the newer reply. Expanding the chapter must show each turn once. This uses only synthetic conversation data.

On a Mac with full Xcode, run the pinned `vlint walk read-session-chapters review-session-input` offscreen. Inspect the focused reply at 320 and 560 points. Check that the draft wraps above the actions and survives a refused correction without a second send. An edited attachment must disappear even when its ID and revision stay the same. Verify that the draft remains and that only Try again reveals the corrected label. The fixture uses a synthetic local conversation and requires no signed-in services.

Run the offscreen Mac journey at narrow and wide widths. It uses the shared Mac and iPhone history view with a synthetic host. The first read of older sessions fails. Check the retry control, the rows on both sides of the page boundary, and the restored position after leaving a result. The replay runs without a simulator, sign-in, or daemon.

On macOS with full Xcode, use the pinned `vlint walk read-session-chapters` offscreen. Send the short reply, then dismiss its confirmation while typing a follow-up. Check the two 320-point reply images and the single send count. Switch conversations and inspect the activity-only checkpoint for a single turn outcome and one copy of each nonzero count. In `VaporAppTests.SessionSummaryCacheTests`, expand two turns with empty counts to check the failed and interrupted outcomes. The four approval checkpoints exercise a local decision at 320 and 560 points. Review must leave the synthetic mailbox untouched. Confirm records one decision. In the next request, another device answers while the Mac shows the review. Check that Rejected once replaces Send answer and the Mac sends nothing. Run `bash scripts/check-apple.sh debug VaporAppTests.NotificationFormTests` for stale request recovery and `bash scripts/check-apple.sh debug VaporAppTests.NotificationChangesTests` for the shared local reader. Both use synthetic data.

In the sidebar replay, keep a Mission selected in the other pane. After the host recovers, Retry should add Review onboarding just below Review imports. Filter for onboarding and check that the matching Mission appears from the next page while Review alerts stays open. If a page adds no matching cards, use Show more Missions to continue. The test also checks when older sessions stay in the archive as the window narrows.

Replay the archive on a Mac with full Xcode. It runs offscreen with a synthetic host and needs no dedicated display. Retry the interrupted read, check that reports 25 through 27 share a line and return to the open preview after scrolling to report 50.

```bash
bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk continuous-session-history scroll-beside-detail older-session-previews
```

## Keep reading a session prompt

Replay the session detail on a Mac with full Xcode. It runs offscreen with a synthetic chapter. Compare the lines of the submitted prompt as the summary arrives and disappears, then check that the reader stays at the top when the summary comes back.

```bash
bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk keep-reading-session
```

## Reading position in Forum and Apps

Run the Mac replay offscreen with synthetic threads. Compare the index before opening a late thread and after going back. The thread should start at the top, and the list should keep its place through a refresh. No simulator, host connection, or sign-in is needed. A separate test inserts six newer threads and checks that the selected row stays in view.

```bash
bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk forum-return-to-list apps-return-to-list spaces-return-to-list
```

In Apps, scroll past the first 60 books and open *Inside a tide pool*. The editor starts at the top. Going back should leave that book in the same place.

In Spaces, find a guide and go back after opening it. Check that the search survives a return to the same space and clears after access ends. Use synthetic memberships only.

On the dedicated iPhone runner, use the pinned `ios-access-and-hosts` command above. Compare `ios-forum-later.png` and `ios-forum-return.png` after Back. Compare `ios-apps-later.png` and `ios-apps-return.png` after an edge swipe. The selected row should stay within two points of its original position.

Run `bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint walk ios-forum-sketch` on the dedicated iPhone simulator runner. Search for delivery in the saved posts, read the drawing and its source, inspect the whole thread, and return to the same result. Use `bash scripts/check-apple.sh debug VaporMacCoreTests.ForumThreadPageTests` to check edits, removals, duplicate identifiers, and post boundaries.

Run the same pinned `vlint walk ios-forum-documents` on the dedicated iPhone simulator runner. Compare Build report with its saved source, open the unsupported panel in Other report and return to Build report. The fixture uses local posts with network access blocked.

Before scrolling through Reading list, switch the layout from List to Cards and go back without saving. Check the 44-point layout and item targets. Open the last book and hide the keyboard from the title field before swiping back.
