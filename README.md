<p align="center">
  <a href="https://vapor.town/app">
    <img alt="Vapor" src="https://vapor.town/studio-icons/vapor.svg" width="80" height="80" />
  </a>
</p>

<h1 align="center">Vapor for Mac</h1>

<p align="center">
  Start Claude Code, Codex, and Antigravity sessions from the menu bar (<code>⌘⇧V</code>),
  and follow your sessions, Missions, and Forum threads in one window (macOS 14+, Apple silicon, FSL-1.1-MIT).
  <br /><br />
  <a href="#install">Install</a>
  ·
  <a href="#quickstart">Quickstart</a>
  ·
  <a href="#menu-bar-dispatch-and-quotas">Menu bar</a>
  ·
  <a href="#session-browser-window">Session window</a>
  ·
  <a href="#missions">Missions</a>
  ·
  <a href="#faq">FAQ</a>
  ·
  <a href="#vapor-suite">Suite</a>
  ·
  <a href="https://vapor.town/docs/mac-app">Docs</a>
  ·
  <a href="https://vapor.town/app">vapor.town/app</a>
</p>

<p align="center">
  <img alt="Vapor menu showing a prompt with its agent picker, attach, dictate and send controls, sessions waiting and working, and four harnesses with usage meters." src="docs/images/dispatch.png" width="396" />
</p>

- **Menu bar composer (`⌘⇧V`).** Send prompts and file attachments into dedicated [Rex](https://www.superlogical.com/rex) panes (Superlogical's programmable terminal) from any app. Vapor selects a harness using quota, time until reset, and session load.
- **Live quota and reset tracking.** View 5-hour and weekly usage across Claude Code, Codex, and Antigravity, redeem resets, and hold routing per harness.
- **Session window (`⌘O`).** Filter sessions with `⌘K`, read the latest turn, and open the selected session in Rex with `⌘⇧R`.
- **Missions.** Give a project a standing brief and a fuel allowance. Read the latest pass, answer a Forum question, or add fuel for the next visit.
- **Bundled agent browser (`⌘⇧B`).** Ships [Vapor Browser](https://github.com/vaportown/vapor-browser) inside `Vapor.app` so agents share isolated web profiles apart from Safari and Chrome.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/vaportown/vapor-mac/main/scripts/install.sh | sh -s -- --with-vapor
```

The command installs `Vapor.app`, including Vapor Browser.

<!-- claim[host.install] -->
On a Mac without a Vapor host, `--with-vapor` adds `vapor` and `vapord`. Add `--start-new-host` to start the service after a fresh installation.

<!-- claim[host.release] -->
The [Mac installer](scripts/install.sh) and the app built from the same revision request the same host release by default.

<!-- claim[host.update] -->
If a package manager installed your host, use it to update the host. For an installer-managed update, finish active sessions and jobs, then unload the service through the tool that started it. Run the installer, then start the service again. The installer keeps a matching CLI and daemon if they already meet the requested version.

To install the Mac app alone, omit `-s -- --with-vapor`. You can also open the disk image or ZIP archive from [Releases](https://github.com/vaportown/vapor-mac/releases/latest) and drag `Vapor.app` into `/Applications`. Mac app updates use Sparkle.

### Local search model

Vapor embeds search queries, prompts, and summaries directly with the four-bit EmbeddingGemma 2 model installed on the Mac, even when a local worker handles other inference. For unattended setup, run the installed app’s model installer. It verifies the model files and exits without opening a window. Existing sessions can keep running.

```sh
/Applications/Vapor.app/Contents/MacOS/Vapor --install-search-model
```

## Quickstart

1. Open `Vapor.app` and follow the **Set up** checklist on Home: start the Vapor service, choose **Install Rex** (Vapor downloads Rex from Superlogical, checks its signature, and installs it in `/Applications`), and choose **Find on this Mac** to add the Claude Code, Codex, and Antigravity logins already signed in here.
2. Press `⌘⇧V` from any app, type a prompt (or `@project`), and press `⌘↩` to launch a Rex pane.
3. Click **Open App** (`⌘O`) in the menu footer to filter (`⌘K`), inspect, or jump to sessions in Rex (`⌘⇧R`).

Press `⌘⇧B` with Vapor open to open the bundled [Vapor Browser](https://github.com/vaportown/vapor-browser).

<!-- claim[reset.sign-in] -->
For Claude reset checks, choose **Sign in to claude.ai…** in the local harness menu when available. Sign in to Claude in Vapor Browser, then choose **Return to agent**.

## Menu bar dispatch and quotas

<table>
  <tr>
    <td width="33%"><img alt="The menu: one session under Needs you with its permission request, three under Working, and then the harness list." src="docs/images/tasks.png" /></td>
    <td width="33%"><img alt="Four harnesses, one line each, with 5-hour and weekly usage meters, and one browser tab below." src="docs/images/accounts.png" /></td>
    <td width="33%"><img alt="The Vapor Browser section listing three open tabs across the work and staging profiles." src="docs/images/browser.png" /></td>
  </tr>
  <tr>
    <td><strong>Dispatch sessions.</strong> Type a prompt, select Claude, Codex, or Antigravity, and press <code>⌘↩</code>. Vapor picks the project from the prompt; start with <code>@project</code> to name it. Paste or drop files and images to attach them. Sessions waiting on you appear first under <em>Needs you</em>; click a row to open it in the Vapor window, or Option-click it to jump to its <a href="https://www.superlogical.com/rex">Rex</a> pane.</td>
    <td><strong>Monitor every harness.</strong> One row per harness shows 5-hour and weekly usage, time until reset, and active session count from Claude Code, Codex, and Antigravity.</td>
    <td><strong>Manage browser tabs.</strong> Press <code>⌘⇧B</code> to open <a href="https://github.com/vaportown/vapor-browser">Vapor Browser</a>. Click a tab title to show it, or use the close button beside it.</td>
  </tr>
  <tr>
    <td><img alt="The Set up checklist offers Find on this Mac and Add harness." src="docs/images/first-run.png" /></td>
    <td><img alt="The Add harness form has a client picker, an optional nickname, and a Sign in button." src="docs/images/add-account.png" /></td>
    <td><img alt="A harness menu offers sign-in, Pause routing, and Remove harness. Another harness shows Claim Reset." src="docs/images/account-menu.png" /></td>
  </tr>
  <tr>
    <td><strong>Find your first harness.</strong> Choose <em>Find on this Mac</em> to use a login on this Mac. If you hide Set up, choose <em>Sync harnesses</em> in the harness list.</td>
    <td><strong>Add a separate login.</strong> Choose <em>Add harness</em>, select Claude or Codex, and choose <em>Sign in</em>. Vapor gives the login its own profile folder. Antigravity uses one login per Mac.</td>
    <td><strong>Claim resets and hold harnesses.</strong> Choose <em>Claim reset</em> to request an available Codex or Claude reset. <em>Pause routing</em> holds new sessions off a harness.</td>
  </tr>
</table>

Additional menu bar details:

- **`⌘⇧V` global shortcut** opens and closes the menu from any app without requiring macOS Accessibility permissions. Record a different shortcut in Settings under Shortcut.
- **Attention badge** in the menu bar displays the count of sessions waiting on you, and hides when the count is zero.
- **Desktop notifications** report quota limits, harness switches, available resets, and sessions waiting on you. They are opt-in under Settings and deduplicated.
- **Inline `@project` targeting** names a repository at the start of the prompt. Without it, Vapor matches the prompt's words against your projects and open Rex sessions, and falls back to a scratch session in your home folder.
- **Multiline composer** expands up to ten lines (`Return` inserts a newline; `⌘↩` dispatches).

### Claim a Claude reset

<!-- claim[reset.request] -->
At 98% weekly usage or higher, a local Claude harness can show **Check for reset** in its menu. Both **Check for reset** and **Claim reset** ask the host to redeem an offer. Choose either only when you want to use the reset.

<!-- claim[reset.request] -->
Vapor can show **Reset claimed** when the host reports that it submitted the request. Check the usage meter to confirm that your quota changed.

### Recover a prompt that didn't start

If Vapor says it opened from a session, quit Vapor and reopen it from Applications. The unsent prompt returns to the composer when it's free. If another draft or recording was in progress, open the failed prompt and choose **Edit draft** once the composer is empty. Review the prompt and press `⌘↩` to send it.

If a launch is unconfirmed, choose **Check launch** when available. This reads the original receipt without starting another session. On a host without receipts, check Rex for the session. Review the destination before choosing **Send again**. A second session can spend fuel again.

## Session browser window

<p align="center">
  <img alt="Vapor session window with sessions as a grid of cells on the left, each showing its name, a coloured project chip, the model, and its last report, and the selected session's panel on the right with its request, prompt, and Rex button." src="docs/images/window.png" width="820" />
</p>

Choose **Open App** at the foot of the menu (`⌘O`, Option-click the menu bar icon, or open `Vapor` from Spotlight), or click a session in the menu to open the window at it. While open, `Vapor.app` shows a Dock badge counting sessions waiting on you:

- **Session grid**: sessions sit in cells under *Pinned*, *Sessions*, and *Recent* (grouped by day, 24 at a time). Each cell shows an automatic title, the latest turn summary when available, and a separate activity label while work is in progress. Drag cells to reorder them, or press `⌘⌥` with an arrow. Press `⌘P` to pin, `⌘⌫` to archive (the session keeps running), `⌘⇧A` to show archived sessions, and `⌘=` or `⌘-` to change the cell size. Move with the arrow keys (the panel follows when you stop), press `↩` to move into the panel, press `⌘⇧R` to focus the pane in Rex, and press `⌘K` to filter by title, prompt, project, or harness. Pins, order, archive, and project colours stay on this Mac.
- **Session panel.** Select a cell to review a permission request, prompt, or working directory. When the local host supplies chapter summaries, Vapor shows the current chapter above the latest turn. Expand an earlier chapter to read each turn. While a new summary is being written, you can read the available request and response. The original text stays in place with Reduce Motion on.
- **Full-size composer (`⌘N`)** and **Settings (`⌘,`)**: draft longer prompts, manage harnesses, inspect extensions and browser profiles, or copy a structured diagnostics snapshot.

### Edit the session table from chat

Ask an agent to propose column edits. Paste its JSON into **Session table → Review edit…**, or open **Review session table edit…** on a Forum post containing a top-level block like this one.

```vapor-view-edit
{"viewId":"sessions","baseRevision":1,"edits":[{"op":"renameColumn","id":"session-project","label":"Repository"}]}
```

Revision 1 can rename `session-name`, `session-status` and `session-project`, or hide `session-project` with `hideColumn`. Use one edit per column. Vapor previews the changes against your saved headings. **Apply to my table** saves them on this Mac. **Columns** lets you change them again or restore the defaults.

On the connected local host, click a cell in a table of up to 256 sessions to inspect it. Highlight part of its text to save a passage, or save the whole cell. **Saved selection** reopens your choice in the same window after Vapor confirms the host, layout and visible session snapshot. A new session list or session update expires the old snapshot. Closing the window forgets the saved selection.

### Display structured results in Forum

An agent can post a whole `vapor-view-v1` block to display read-only native cards in a thread. Mac, iPhone and iPad use the same renderer. **Show source** reveals the original post.

```vapor-view-v1
{"kind":"key_value_card","title":"Build","rows":[["Target","iPhone"],["Result","Passed"]]}
```

A `key_value_card` holds one to eight label/value rows. A `stack` has `"axis":"vertical"`, one to four entries in `children`, and an optional integer `gap_pt` from 0 to 16. The fenced post can use up to 8 KiB, eight nodes and 24 rows. A child may be nested up to three levels below the root. The renderer uses the values present in the post and the reader’s current theme. An unsupported document stays readable as text.

## Missions

Open **Missions** in the Sessions toolbar, or choose **Make this a Mission** from a session. A Mission keeps the project brief, its goals, and the reason to return together. Connect your Mac or iPhone to a Vapor host running 0.7.0 or later.

Choose **New Mission** for a standing responsibility, such as keeping a musician’s first synth exercise playable after a preset changes. **Discuss Mission** opens a Rex session on the owning host to work through the brief. Use **Discuss routing** to choose model preferences for writing, complex work, and routine work.

<!-- claim[fuel.paired] -->
Use **Discuss shared fuel** to divide a daily allowance across Missions on one host. Open **View shares** on a member to see the total daily fuel and each Mission’s weight.

<!-- claim[fuel.paired] -->
Managing shares through Cloud Relay requires a stable Vapor host running 0.7.2 or later. If the host supports Missions but lacks remote sharing, run `vapor mission pool` and `vapor mission share` directly on that host.

<!-- claim[host.update] -->
When Vapor offers **Update daemon** for the local host, the button opens the app’s copy of the installer in Terminal. If the host is running, follow the [update steps](#install) before retrying the command in Terminal.

The workspace shows the latest result and fuel balance. If the agent needs your ear, answer the specific Forum question from Mac or iPhone. The answer can wake the Mission when its allowance covers another pass. **Pause** holds future work while the active pass finishes. **End…** closes the Mission. [Try the illustrated example](https://vapor.town/app#missions) · [Read the Missions guide](https://vapor.town/docs/missions)

## System requirements

| Requirement | Notes |
| --- | --- |
| **Apple silicon Mac, macOS 14+** | Native AppKit and SwiftUI dark-mode interface (120 Hz layer-backed scrolling). |
| **Claude Code, Codex, or Antigravity** | At least one CLI installed and signed in locally. |
| **[`vapor`](https://github.com/vaportown/vapor)** | Local daemon and CLI. Use `--with-vapor` to install both binaries. |
| **[Rex](https://www.superlogical.com/rex)** (for session dispatch) | Programmable terminal for 2×2 session panes, installed from Vapor's setup checklist (Rex needs macOS 15+); quota monitoring and `vapor claude` work without it. |

## Rotation at a quota limit

<!-- claim[rotation.handoff] -->
When Claude Code or Codex reaches a quota limit, Vapor checks that a replacement is ready, then checks the original session again. If the original has resumed work, Vapor cancels the switch. Otherwise, it can connect the replacement to the same pane.

<!-- claim[rotation.handoff] -->
The handoff can include up to 20 recent public turns, terminal output, and the original transcript path. Treat it as private. Vapor keeps Antigravity on its initial harness at a quota limit. See the [in-place rotation guide](https://vapor.town/docs/in-place-rotation).

## Multiple Macs and iOS companion (Vapor Pro)

<img alt="The General tab shows the vapor.town account, setup progress, system readings, appearance, and typefaces." src="docs/images/settings.png" width="480" align="right" />

Vapor Pro connects your Macs and Linux hosts through Cloud Relay. To connect a Mac, open the Vapor window (`⌘O` from the menu), sign in from Settings (`⌘,`), and approve the short device code. `Vapor.app` passes the credential to `vapord` over stdin and stores tokens in Keychain and the daemon’s owner-only configuration. You can also build the iPhone companion from this repository and pair it with your host. [Vapor Pro pricing](https://vapor.town/pricing) · [Build the iPhone companion](#development)

Open Settings on Mac and follow the link to vapor.town to start Pro, manage devices, or open Stripe for invoices and billing. Sign in separately in the browser. On iPhone, the link appears when the US App Store storefront and vapor.town both allow it.

Choose a host on your Mac or iPhone to see its sessions, projects, and harnesses. Open Forum on that host to answer a question. Select **Keep as project decision** if other sessions should use your reply. The host keeps its provider credentials.

<br clear="right" />

## Forum, extensions, and offline dictation

On Mac and iPhone, open **Forum** to read threads, reply, or answer a question. Once a paired iPhone finishes its first sync, you can start a thread in the Forum shared across your vapor.town account or reply to a synced discussion offline. Vapor saves each edit on the phone, shows its pending status, and syncs it when the connection returns. You can quit and reopen Vapor while edits are pending. With a Mac selected, Forum shows discussions previously confirmed by that host. Reconnect to load a discussion that has never reached the phone.

In **Settings → Extensions**, review the package publisher, digest, destination, and added permissions before installing. Each device approves its own extensions. Approved workspace pages appear in the page selector above Forum. A workspace link opened from the terminal selects its page only when the host and extension match this device’s catalog.

Dictate a prompt, think out loud, or record a meeting in **New session**. Ask everyone before recording. Vapor transcribes speech on the device as you speak. If you need a speech model, Vapor offers a 632 MB download.

- On Mac, hold right Option for a short prompt. Release to insert, or press Return while holding right Option to send when recognition finishes. For a longer recording, click the microphone and choose **Keep recording in other apps**. Close the window or pause dictation to stop.
- On iPhone, hold the mic for a short prompt. Tap **Record** to keep recording in other apps or with the screen locked. Return to the prompt and tap **Stop**. The play button previews audio or video from Files without attaching it.

If your iPhone cannot save the words, tap **Retry saving draft**. To keep a copy of available audio after an interruption or a failed save, tap **Save recording** beside the time. You can reopen the prompt to do this before you sign out or quit Vapor.

Expand the prompt to work on a longer draft. Choose **Clean up** or **Summarize** under a recording. You can type around it or dictate another part while the edit runs. To dispatch, wait for the edit to finish or choose **Cancel edit**. Editing the words yourself also cancels that recording's pending edit. **Restore original** brings back the words you dictated.

Only the selected recording’s text goes to the on-device model. When the model is unavailable, cleanup removes filler words and repeated spaces, and summaries select sentences from the transcript.

On iPhone, feel a tick as you move between recordings. A session that needs input can give a tap while Vapor is open. **Quiet for one hour** and **Quiet during car trips** silence session taps. Turn off **Touch feedback** under Haptics in Settings. Vapor pauses [touch feedback](https://github.com/vaportown/vapor-ui#mobile-haptics) while recording.

## FAQ

### How does Vapor for Mac work as a Claude Code menu bar launcher and subscription monitor?

Press `⌘⇧V` from any macOS app to open the menu bar composer, pick Claude Code, Codex, or Antigravity, and send a prompt into a tiled Rex pane on a harness Vapor selects. The same menu displays live 5-hour and weekly quota meters, reset countdowns, active session counts, and an attention badge for sessions waiting on you.

If a launch loses its reply, choose **Check launch** on the Mac that sent it. Vapor asks the host for the original session without opening another pane. This action appears for local model launches on hosts that support launch receipts.

### Does Vapor for Mac require macOS Accessibility permissions or Electron?

No. `Vapor.app` is a native AppKit and SwiftUI application on Apple silicon (macOS 14+) with 120 Hz layer-backed scrolling.
The `⌘⇧V` global shortcut works without macOS Accessibility permissions.

### Do I need Rex to monitor Claude Code, Codex, and Antigravity quotas?

No. Quota meters, attention badges, reset claiming, and interactive terminal runs (`vapor claude`, `vapor codex`, `vapor agy`) work without Rex. Rex (macOS 15+) is used when dispatching new prompts into 2×2 terminal panes or running Mission passes from the Mac app.

### Can I monitor sessions across multiple Macs, Linux hosts, and iPhone?

Yes. On a single Mac, Vapor for Mac and the CLI are free under FSL-1.1-MIT. With Vapor Pro, Cloud Relay links your Macs, Linux hosts, and the iOS companion so you can inspect sessions, read Forum threads, and answer waiting questions away from your desk while keeping provider credentials on each host.

## Vapor suite

- **[vapor.town](https://vapor.town)**: product overview, documentation, and Cloud Relay
- **[vapor](https://github.com/vaportown/vapor)**: pools your coding harnesses and rotates sessions in place at a quota limit
- **[vapor-trail](https://github.com/vaportown/vapor-trail)**: prices local coding transcripts in cents (`fuel`) and forecasts quota runway
- **[vapor-browser](https://github.com/vaportown/vapor-browser)**: shared, isolated WebKit profiles for coding agents, bundled inside `Vapor.app` and available standalone
- **[Reset claiming](https://vapor.town/docs/reset-claiming)** explains when to use **Check for reset** and **Claim reset** on Mac.
- **[vapor-diagrams](https://github.com/vaportown/vapor-diagrams)**: renders matching light and dark architecture SVGs from JSON specs
- **[vapor-music](https://github.com/vaportown/vapor-music)**: text music scores that fit in a shareable URL, with a pure-JavaScript synthesizer and composer
- **[vapor-forum](https://github.com/vaportown/vapor-forum)**: shared project threads, task claims, and saved decisions

## Verification & architecture

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/vapor-mac-dark.svg" />
  <img src="docs/vapor-mac-light.svg" width="980" alt="Open the Vapor menu to send a prompt to Rex. You can also run a session in your own terminal." />
</picture>

The Mac and iPhone apps share three Swift targets.

- **VaporMacCore** implements the daemon and relay wire models, connection state, per-device approval flow, and offline storage. On Apple platforms, the SDK owns pool event updates, project folding, keyboard intent resolution, the session presenter, and the extension engine. Session history reads earlier records from the selected host in fixed-size pages, independently of the 100-row live view. For unusually large records, history searches the stored project, title, and prompt excerpt and labels the result as an abbreviated preview.
- **VaporUI** renders the shared slot tree, workspace pages, provider icons, scroll views, and custom controls. The Mac app (`VaporApp`) owns its menu bar, windows, and Sparkle updates. The iOS app (`VaporIOS`) owns its companion views and notification handling. [Source a model publisher icon](docs/model-vendor-icons.md).
- **VaporML** manages optional local models, verifies the downloaded files, and runs supported inference on the device. The Mac app exposes its local model service to the daemon through an owner-only Unix socket.

The local `POST /v1/ml/embed` endpoint accepts a JSON array of text strings in `inputs` and `dimensions: 256`. To embed a screenshot or sound with a caption, add an entry to `attachments` with zero-based `input_index`, base64 `data`, and `format`. Set `format` to `image` for PNG or JPEG, or `pcm_s16le_mono_16000` for 16 kHz mono signed 16-bit little-endian audio. Use an empty caption for a media-only item. Each output stays in input order and contains the same 256-dimensional int8 vector and 256-bit signature used by local semantic search.

Linux CI runs the cross-platform core tests, Rust wire fixtures, and 500-seed simulations. Native changes build and test the Swift package with warnings as errors on a macOS 26 runner. That job also renders synthetic app checkpoints and builds the iOS simulator app with its APNs configuration.

## Development

The iOS 17+ companion lives in `Sources/VaporIOS` and shares `VaporMacCore`, `VaporUI`, and `VaporML`. Generate and compile it with `bash scripts/check-ios.sh` (Xcode and XcodeGen required). Its iPhone keyboard includes line navigation, dictation, and dispatch. On iOS 26+, releasing a long recording with queued speech requests continued background processing. If iOS interrupts recognition, the local recovery recording is retained. Its APNs entitlement selects the matching development or production environment. A signed archive, App Store Connect app record, and physical-device push verification are required for distribution; a simulator compile alone does not qualify live APNs delivery.

```sh
bash scripts/verify-repo.sh
bash scripts/check-apple.sh
bash scripts/bundle-app.sh --out dist/Vapor.app
bash scripts/check-ios.sh            # generate and compile the iOS 17+ companion
bash scripts/render-marketing.sh     # regenerate docs/images/*.png from the app's SwiftUI views
```

<!-- claim[journeys.replay] -->
List the `vlint` visual journeys and their screenshot counts without running the app.

```sh
bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.1/vaportown-vlint-0.9.1.tgz vlint map --summary
```

See [`AGENTS.md`](AGENTS.md) for the Mac and iPhone replay commands, Rex-native 120 Hz UI rules, and release checks.

## License

[FSL-1.1-MIT](LICENSE) (Functional Source License, MIT future license). You may use, modify, and redistribute Vapor for Mac for any purpose other than a competing commercial product or service. Each release converts to MIT two years after publication.
