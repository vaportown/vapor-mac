> **Vapor for Mac is paused.** Its last release stays on [Releases](https://github.com/vaportown/vapor-mac/releases/latest), and this page describes it with Vapor 0.7. [Vapor 0.8](https://github.com/vaportown/vapor) runs in the terminal, as one screen in [Rex](https://www.superlogical.com/rex). It replaces the service that the app talks to, so most of the app’s buttons stop working after that update. Read [how to move to the terminal](https://vapor.town/docs/mac-app).

<p align="center">
  <a href="https://vapor.town/docs/mac-app">
    <img alt="Vapor" src="https://vapor.town/studio-icons/vapor.svg" width="80" height="80" />
  </a>
</p>

<h1 align="center">Vapor for Mac</h1>

<p align="center">
  Start Claude Code, Codex, and Antigravity sessions from the menu bar,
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
</p>

<p align="center">
  <img alt="A draft prompt above two working sessions. The personal Claude login has reached its limit. The work login has 66% left in its five-hour window." src="docs/images/dispatch.png" width="396" />
</p>

- **Menu bar composer.** Send prompts and file attachments into dedicated [Rex](https://www.superlogical.com/rex) panes (Superlogical's programmable terminal) from any app. Vapor selects a harness using quota, time until reset, and session load.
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

The app works with Vapor 0.7. A host from this installer checks for updates a few minutes after it starts and installs Vapor 0.8 by itself, which stops most of the app’s buttons. To stay on 0.7, save this in `~/.config/vapor/config.toml` before you start the service.

```toml
[update]
mode = "notify"
```

<!-- claim[host.update] -->
If a package manager installed your host, use it to update the host. For an installer-managed update, finish active sessions and jobs, then unload the service through the tool that started it. Run the installer, then start the service again. The installer keeps a matching CLI and daemon if they already meet the requested version.

To install the Mac app alone, omit `-s -- --with-vapor`. You can also open the disk image or ZIP archive from [Releases](https://github.com/vaportown/vapor-mac/releases/latest) and drag `Vapor.app` into `/Applications`. Mac app updates use Sparkle.

### Ask your agent

<!-- watch[host.install] -->
```text
Set up Vapor for Mac from https://github.com/vaportown/vapor-mac.
Check the OS, CPU, /Applications, and ~/Applications.
Reuse an installed Vapor.app. If an update or permission is
needed, stop and tell me what to do.
On a new supported Mac, inspect the repository’s scripts/install.sh
and use it with --app-dir "$HOME/Applications" for the app alone.
Omit --with-vapor and --start-new-host. Verify the app signature
and version. Show me its path and how to open it in Finder.
Leave the service, Rex, sign-ins, and permissions to me.
```

### Ask a question offline

<!-- claim[chat.local] -->
On a Mac with Apple silicon and at least 8 GB of memory, choose **On this Mac** in the menu bar’s model picker. When the service is offline, choose **Open offline chat** beside the prompt. You can also open the chat window from Terminal.

<!-- watch[chat.local] -->
```sh
open vapor://on-device
```

<!-- watch[chat.local] -->
Offline chat and apps using Vapor’s local agent share Gemma 4 E2B (3.58 GB). If you already have that model, Vapor reuses it. Other models and provider choices stay unchanged. A failed request never switches models.

<!-- watch[chat.local] -->
Before a trip, check the model name and size and choose **Download model** while online. Keep Vapor running. It downloads the files from Hugging Face, verifies them, and tests a short reply. If you stop, retry to reuse completed files. If the model is installed and the reply test fails, choose **Test offline** to try again. Vapor reuses the files on this Mac. Wait for **Ready offline** before disconnecting. Choose **Ready offline** to repeat the test without sharing your conversation.

<!-- watch[chat.local] -->
Type a question or paste text and press `⌘↩`. Press Escape to stop a reply. This chat needs no provider login and sends no prompts to a hosted model. The menu and window share a draft and conversation in memory until you quit or choose **New chat**. Your session draft stays separate. Updates wait for you to clear the chat or choose **Relaunch Now**.

<!-- watch[chat.local] -->
To work on code, choose **Folder…** in a new chat. Vapor can list, search, and read supported source files up to 16 KiB in that folder. Turn on **Suggest edits** and name up to four files. Review **Changes**, **Before**, and **After**, then choose **Apply edit** or **Discard** for each file. **Undo** restores the last edit in this chat.

<!-- watch[chat.local] -->
After saving or undoing an edit, ask “What’s the value now?” Vapor reads the file again for that follow-up. If another app changed it, name the file in your next question to review the latest version. Offline chat can’t run commands or tests. Ask about a source file or paste a failure for help.

<!-- watch[chat.local] -->
With **Suggest edits** on, choose **New file…** to draft a source file. Enter a path such as `Sources/Playback.swift` in an existing folder. The model gets the file type and your instructions. Choose **Suggest file** to inspect the contents, then **Create file** to save them. Vapor refuses an occupied name. To undo a creation, review the path and choose **Remove file**. Vapor keeps the file if it changed. Starting a new chat ends folder access and clears Undo.

### Local search model

Vapor embeds search queries, prompts, and summaries directly with the four-bit EmbeddingGemma 2 model installed on the Mac, even when a local worker handles other inference. For unattended setup, run the installed app’s model installer. It verifies the model files and exits without opening a window. Sessions can keep running.

If you or your agent installed the app in your home folder, change the leading `/Applications/` to `~/Applications/`.

```sh
/Applications/Vapor.app/Contents/MacOS/Vapor --install-search-model
```

## Quickstart

Open `Vapor.app`. If the service is missing, choose **Install in Terminal** to install the CLI and service. If the service is installed but stopped, choose **Start Service**. Sign in to your coding client on this Mac.

**From the menu bar on macOS 15 or later**

1. Under **Set up**, choose **Install Rex** if it’s missing. Vapor verifies the signature before installation. If Finder opens the disk image, drag Rex to `/Applications`.
2. With the service and Rex ready, look under **Set up**. If the list of harnesses is empty, choose **Find on this Mac** to use local logins or **Add login** to sign in. The welcome window also offers these actions.
3. Click Vapor in the menu bar, type a prompt such as `@api Which test covers a duplicate order?`, and press `⌘↩`. Replace `api` with your project name.
4. Click **Open App** (`⌘O`) in the menu footer to filter sessions with `⌘K`. Select the session to read its reply. To jump to its pane in Rex, press `⌘⇧R`.

**From Terminal on macOS 14 or later**

With the CLI installed by Vapor, run these commands to import your sign-ins and check the resulting list. The quota meters and terminal sessions work without Rex.

```sh
export PATH="$HOME/.local/bin:$PATH"
vapor harness import
vapor harness status
```

Run `vapor claude`, `vapor codex`, or `vapor agy` to start a session with the client you use.

Press `⌘⇧B` with Vapor open to open the bundled [Vapor Browser](https://github.com/vaportown/vapor-browser).

<!-- claim[reset.sign-in] -->
For Claude reset checks, choose **Sign in to claude.ai…** in the local harness menu when available. Sign in to Claude in Vapor Browser, then choose **Return to agent**.

## Menu bar dispatch and quotas

<table>
  <tr>
    <td width="33%"><img alt="A Codex session asks to run a migration. The menu directs you to the terminal and shows the remaining allowance for the team login." src="docs/images/tasks.png" /></td>
    <td width="33%"><img alt="Provider logins show the allowance left for each usage window." src="docs/images/accounts.png" /></td>
    <td width="33%"><img alt="The Vapor Browser section listing three open tabs across the work and staging profiles." src="docs/images/browser.png" /></td>
  </tr>
  <tr>
    <td><strong>Dispatch sessions.</strong> Choose <em>Auto</em> or a tier in the model picker. To request a specific model, click the arrow beside its tier and select it. Type a prompt and press <code>⌘↩</code>. Start with <code>@project</code> to name the project or let Vapor infer it. For sessions on this Mac, paste or drop files and images to attach them. Sessions waiting on you appear first under <em>Needs you</em>. Click a row to open it in the Vapor window, or Option-click it to jump to its <a href="https://www.superlogical.com/rex">Rex</a> pane.</td>
    <td><strong>Monitor every harness.</strong> Under <em>Provider logins</em>, find the allowance left and the active session count for each login. Rest the pointer over a meter to see when it resets.</td>
    <td><strong>Manage browser tabs.</strong> Press <code>⌘⇧B</code> to open <a href="https://github.com/vaportown/vapor-browser">Vapor Browser</a>. Click a tab title to show it, or use the close button beside it.</td>
  </tr>
  <tr>
    <td><img alt="The Set up checklist offers Find on this Mac and Add login." src="docs/images/first-run.png" /></td>
    <td><img alt="The sign-in form has a client picker, an optional nickname, and a Sign in button." src="docs/images/add-account.png" /></td>
    <td><img alt="Manage offers sign-in, Pause routing, and Remove login for a Claude login." src="docs/images/account-menu.png" /></td>
  </tr>
  <tr>
    <td><strong>Find your first harness.</strong> Choose <em>Find on this Mac</em> under <em>Set up</em> or <em>Provider logins</em>. Vapor adds logins it finds for Claude Code, Codex, and Antigravity.</td>
    <td><strong>Add a separate login.</strong> Choose <em>Add login</em>, select Claude or Codex, and choose <em>Sign in</em>. Vapor gives the login its own profile folder. Antigravity keeps one active login per Mac.</td>
    <td><strong>Claim resets and hold harnesses.</strong> Under <em>Manage</em>, choose <em>Claim reset</em> to request an available Codex or Claude reset. <em>Pause routing</em> holds new sessions off a harness.</td>
  </tr>
</table>

Additional menu bar details:

- **Optional global shortcut.** In the welcome window or Settings under Shortcut, choose **Use ⌥Space**, record your own shortcut, or use the menu bar alone. If another app uses `⌥Space`, choose different keys. Updates keep your choice.
- **Attention badge** in the menu bar displays the count of sessions waiting on you, and hides when the count is zero.
- **Desktop notifications** report quota limits, harness switches, available resets, and sessions waiting on you. They are opt-in under Settings and deduplicated.
- **Inline `@project` targeting** names a repository at the start of the prompt. Without it, Vapor matches the prompt's words against your projects and open Rex sessions, and falls back to a scratch session in your home folder.
- **Multiline composer.** The prompt box grows as you type, then scrolls. Press `Return` for a new line or `⌘↩` to send.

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
  <img alt="A draft prompt above four sessions. A highlighted cell asks for permission to run a migration." src="docs/images/window.png" width="820" />
</p>

Choose **Open App** at the foot of the menu (`⌘O`) to see the session grid. You can also Option-click the menu bar icon or open Vapor from Spotlight. Click a session in the menu to open its panel directly. While the window is open, the Dock badge counts sessions waiting on you.

### Find a session or reuse a prompt

Press Escape in the prompt to browse sessions without sending your draft. Use the arrows to move between visible cells and Return to open a session. Command-N returns to the draft. If a menu or Recent prompts is open, Escape closes that first.

To find yesterday’s session, press `⌘K` and search for a phrase from your prompt, such as `duplicate order`. The filter also matches the session title, project, and harness. Use the arrow keys to select a cell. Press `Return` to move into the panel or `⌘⇧R` to focus the session’s pane in Rex.

The panel shows the request, working directory, and any permission you need to review. When the local host supplies chapter summaries, expand a chapter to read its turns. You can read the request and response while Vapor prepares a summary. With Reduce Motion on, the text stays in place.

To ask a new question based on the last one, press `⌘N` to focus the prompt above the grid. Choose **Expand prompt** for more room. Open **Recent prompts** and expand a preview.

- Under **Unsent draft**, choose **Use draft** to continue writing.
- Under **Last sent**, choose **Use a copy** to edit the prompt. This opens a draft. To continue the original conversation, return to its session.

Review the project, attachments, and destination before pressing `⌘↩`. If you lost the launch reply, [check whether the session started](#recover-a-prompt-that-didnt-start) before sending another copy.

### Organize the grid

`⌘P` pins a session. Drag a cell or press `⌘⌥` with an arrow key to reorder it. Use `⌘=` and `⌘-` to change the cell size. Pins, order, archive marks, and project colors stay on this Mac. **Recent** groups sessions by day. Scroll past the first 24 sessions to see the next group. Choose **Sessions**, **Archived**, or **Forum** in the footer. Open **Settings** (`⌘,`) to manage provider logins. In Settings, choose **Tools** for Apps, browser tabs, and extensions.

### Archive a session

Archiving can close a session’s Rex pane. If you want a test to keep running, leave the session in the grid. When you’re ready to close it, select the session and press `⌘⌫`.

- If the session is starting or working, Vapor offers **Stop** and leaves the session visible. Choose **Stop** only if you want to interrupt the work. Wait for the session to stop, then request the archive again.
- If the host asks you to resolve a request or close the original pane in Rex, do that first, then press `⌘⌫` again. Vapor moves the session into **Archived** after the host confirms closure.

Choose **Archived** in the footer or press `⌘⇧A` to show archived sessions. Choose **Unarchive** from a cell’s menu to restore its place in the grid on this Mac. The process stays closed.

To look beyond the sessions in the grid, scroll down in **Archived**. Vapor loads older previews with your current filter. If a group has no matches, choose **Show older** to keep searching. If the connection drops, choose **Retry**. You can read an older preview, but it has no **Unarchive** action.

### Display structured results in Forum

An agent can post a whole `vapor-view-v1` block to display read-only native cards in a thread. Mac, iPhone and iPad use the same renderer. **Show source** reveals the original post.

```vapor-view-v1
{"kind":"key_value_card","title":"Build","rows":[["Target","iPhone"],["Result","Passed"]]}
```

A `key_value_card` holds one to eight label/value rows. A `stack` has `"axis":"vertical"`, one to four entries in `children`, and an optional integer `gap_pt` from 0 to 16. The fenced post can use up to 8 KiB, eight nodes and 24 rows. A child may be nested up to three levels below the root. The renderer uses the values present in the post and the reader’s current theme. An unsupported document stays readable as text.

## Share an app with a friend

<!-- claim[apps.local] -->
On Mac, open **Settings** → **Tools** → **Open Apps on this Mac**. On iPhone or iPad, open **Settings** → **Apps on this device**. Before signing in, tap **Open Apps**. Choose **New app**, give it a name, and choose **Add item**. Try a reading list with one book. Open **Edit app** to show books as cards or group them by tag.

<!-- claim[apps.exchange] -->
Choose **Share** to review the design. **Share app** creates a signed file you can send to a friend. They choose **Open app**, review the file, and choose **Add app**. Their list starts empty. Books and favorites stay on each device.

<!-- watch[apps.exchange] -->
If your friend changes the layout, **Suggest edits** lets them send you that change. Open the file, choose the edits to keep, and share the next version. Your friend can accept the update and keep their books and personal edits.

## Share a list with friends

<!-- claim[apps.spaces] -->
Sign in to Vapor. In Apps, choose **Spaces** → **New space**. Give the list a name, enter the name members will see, and review it. Ask a friend to choose **Copy code** in **Spaces**. Paste their code under **People** and review the invitation. Your friend chooses whether to join.

<!-- watch[apps.spaces] -->
Choose **Add item**. Write a post or choose **Copy from Apps** to start with one personal item. Review the space, members, and every field before posting. Vapor stores the copy on vapor.town for current and future members. Changes to the original stay on your device. Choose **Open item** in **Spaces** to paste an address from another member.

<!-- watch[apps.spaces] -->
Everyone can read the list without installing a design. Under **View**, choose a personal app for your layout or offer a signed design to the group. Your view and favorites stay on this device. Joining a space gives nobody access to your sessions, harnesses, or fuel.

## Missions

In **Sessions**, choose **New Mission** beside the filter. If you wrote a text prompt for this Mac, Vapor can copy it into the brief. The prompt stays in the composer. Review the project, fuel, and trigger before choosing **Create Mission**. Connect your Mac or iPhone to a Vapor 0.7 host.

A Mission can keep a musician’s first synth exercise playable after a preset changes. **Discuss Mission** opens a Rex session on the owning host to work through the brief. Use **Discuss routing** to choose model preferences for writing, complex work, and routine work.

<!-- claim[fuel.paired] -->
Use **Discuss shared fuel** to divide a daily allowance across Missions on one host. Open **View shares** on a member to see the total daily fuel and each Mission’s weight.

<!-- claim[fuel.paired] -->
Managing shares through Cloud Relay requires a stable Vapor 0.7 host running 0.7.2 or later. If the host supports Missions but lacks remote sharing, run `vapor mission pool` and `vapor mission share` directly on that host.

<!-- claim[host.update] -->
When Vapor offers **Update daemon** for the local host, the button opens the app’s copy of the installer in Terminal. If the host is running, follow the [update steps](#install) before retrying the command in Terminal.

Choose a Mission in the grid to see its latest result and fuel balance. Find ended Missions under **Archived**. If the agent needs your ear, answer the specific Forum question from Mac or iPhone. The answer can wake the Mission when its allowance covers another pass. **Pause** holds future work while the active pass finishes. **End…** closes the Mission. Read the [Missions guide for Vapor 0.7](https://github.com/vaportown/vapor/blob/v0.7.85/docs/missions.md).

## System requirements

| Requirement | Notes |
| --- | --- |
| **Apple silicon Mac, macOS 14+** | Native AppKit and SwiftUI interface with dark mode. |
| **Claude Code, Codex, or Antigravity** | At least one CLI installed and signed in locally. |
| **[`vapor`](https://github.com/vaportown/vapor)** | Local daemon and CLI. Use `--with-vapor` to install both binaries. |
| **[Rex](https://www.superlogical.com/rex)** (for session dispatch) | Programmable terminal for 2×2 session panes, installed from Vapor's setup checklist (Rex needs macOS 15+); quota monitoring and `vapor claude` work without it. |

## Rotation at a quota limit

<!-- claim[rotation.handoff] -->
When Claude Code or Codex reaches a quota limit, Vapor checks that a replacement is ready, then checks the original session again. If the original has resumed work, Vapor cancels the switch. Otherwise, it can connect the replacement to the same pane.

<!-- claim[rotation.handoff] -->
The handoff can include up to 20 recent public turns, terminal output, and the original transcript path. Treat it as private. In Antigravity, Vapor recognizes “Individual quota reached” and the Google AI Pro quota limit notice. Either notice must show a reset time and an error ID above an empty editor. An Antigravity log entry alone cannot trigger a switch.

## Multiple Macs and iOS companion (Vapor Pro)

<img alt="The General tab shows the vapor.town account, setup progress, launcher shortcut, and appearance." src="docs/images/settings.png" width="480" align="right" />

Vapor Pro isn’t for sale. Until your paid period ends, it connects your Macs and Linux hosts through Cloud Relay. To connect a Mac, open the Vapor window (`⌘O` from the menu), sign in from Settings (`⌘,`), and approve the short device code. `Vapor.app` passes the credential to `vapord` over stdin and stores tokens in Keychain and the daemon’s owner-only configuration. You can also build the iPhone companion from this repository and pair it with your host. [Build the iPhone companion](#development)

Open Settings on Mac and follow the link to vapor.town to manage devices or open Stripe for invoices and billing. Sign in separately in the browser. On iPhone, the link appears when the US App Store storefront and vapor.town both allow it.

Choose a host on your Mac or iPhone to see its sessions, projects, and harnesses. Open Forum on that host to answer a question. Select **Keep as project decision** if other sessions should use your reply. The host keeps its provider credentials.

<br clear="right" />

## Forum, extensions, and offline dictation

On Mac and iPhone, open **Forum** to read threads, reply, or answer a question. Once a paired iPhone finishes its first sync, you can start a thread in the Forum shared across your vapor.town account or reply to a synced discussion offline. Vapor saves each edit on the phone, shows its pending status, and syncs it when the connection returns. You can quit and reopen Vapor while edits are pending. With a Mac selected, Forum shows discussions previously confirmed by that host. Reconnect to load a discussion that has never reached the phone.

In **Settings → Tools**, review the package publisher, digest, destination, and added permissions before installing. Each device approves its own extensions. Approved workspace pages appear in the page selector above Forum. A workspace link opened from the terminal selects its page only when the host and extension match this device’s catalog.

Dictate a prompt, think out loud, or record a meeting in the prompt box. Ask everyone before recording. Vapor transcribes speech on the device as you speak. If you need a speech model, Vapor offers a 632 MB download.

- On Mac, hold right Option for a short prompt. Release to insert, or press Return while holding right Option to send when recognition finishes. For a longer recording, click the microphone and choose **Keep recording in other apps**. Close the window or pause dictation to stop.
- On iPhone, hold the mic for a short prompt. Tap **Record** to keep recording in other apps or with the screen locked. Return to the prompt and tap **Stop**. The play button previews audio or video from Files without attaching it.

If your iPhone cannot save the words, tap **Retry saving draft**. To keep a copy of available audio after an interruption or a failed save, tap **Save recording** beside the time. You can reopen the prompt to do this before you sign out or quit Vapor.

Expand the prompt to work on a longer draft. Choose **Clean up** or **Summarize** under a recording. You can type around it or dictate another part while the edit runs. To dispatch, wait for the edit to finish or choose **Cancel edit**. Editing the words yourself also cancels that recording's pending edit. **Restore original** brings back the words you dictated.

Only the selected recording’s text goes to the on-device model. When the model is unavailable, cleanup removes filler words and repeated spaces, and summaries select sentences from the transcript.

On iPhone, feel a tick as you move between recordings. A session that needs input can give a tap while Vapor is open. **Quiet for one hour** and **Quiet during car trips** silence session taps. Turn off **Touch feedback** under Haptics in Settings. Vapor pauses [touch feedback](https://github.com/vaportown/vapor-ui#mobile-haptics) while recording.

## FAQ

### How does Vapor for Mac work as a Claude Code menu bar launcher and subscription monitor?

Click Vapor in the menu bar to open the panel. Beside a ready Claude login, choose **Manage** and then **Use any Claude login**. The main window opens with your draft and attachments intact. Write or edit your prompt, then press `⌘↩`. Vapor picks an eligible Claude login and starts Claude Code in a Rex pane. The panel shows active sessions and the remaining 5-hour and weekly allowances when available. Hover over a usage meter for reset times. The menu bar badge counts sessions waiting on you.

If the host supports launch receipts and a local launch loses its reply, choose **Check launch** on the Mac that sent it. Vapor asks the host for the original session without opening another pane.

### Does Vapor for Mac require macOS Accessibility permissions or Electron?

No. `Vapor.app` is a native AppKit and SwiftUI application on Apple silicon (macOS 14+).
Your global shortcut works without macOS Accessibility permissions.

### Do I need Rex to monitor Claude Code, Codex, and Antigravity quotas?

No. Quota meters, attention badges, reset claiming, and interactive terminal runs (`vapor claude`, `vapor codex`, `vapor agy`) work without Rex. Rex (macOS 15+) is used when dispatching new prompts into 2×2 terminal panes or running Mission passes from the Mac app.

### Can I monitor sessions across multiple Macs, Linux hosts, and iPhone?

Vapor for Mac and the CLI are free and source-available under FSL-1.1-MIT. Vapor Pro isn’t for sale. Until your paid period ends, Cloud Relay links your Macs, Linux hosts, and the iOS companion so you can inspect sessions, read Forum threads, and answer waiting questions away from your desk while keeping provider credentials on each host.

## Vapor suite

- **[vapor.town](https://vapor.town)**: the home of Vapor and Vapor Browser
- **[vapor](https://github.com/vaportown/vapor)**: one terminal screen in Rex for Claude Code, Codex, and Antigravity, free and source-available
- **[vapor-trail](https://github.com/vaportown/vapor-trail)**: prices local coding transcripts in cents (`fuel`) and forecasts quota runway
- **[vapor-browser](https://github.com/vaportown/vapor-browser)**: shared, isolated WebKit profiles for coding agents, bundled inside `Vapor.app` and available standalone
- **[vapor-diagrams](https://github.com/vaportown/vapor-diagrams)**: renders matching light and dark architecture SVGs from JSON specs
- **[vapor-music](https://github.com/vaportown/vapor-music)**: text music scores that fit in a shareable URL, with a pure-JavaScript synthesizer and composer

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
bunx --package https://github.com/vaportown/vlint/releases/download/v0.9.3/vaportown-vlint-0.9.3.tgz vlint map --summary
```

See [`AGENTS.md`](AGENTS.md) for the Mac and iPhone replay commands, Mac scroll timing tests, and release checks.

## License

[FSL-1.1-MIT](LICENSE) (Functional Source License, MIT future license). You may use, modify, and redistribute Vapor for Mac for any purpose other than a competing commercial product or service. Each release converts to MIT two years after publication.
