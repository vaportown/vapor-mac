# Changelog

These notes cover Vapor for iPhone and iPad. Releases through 0.14.121 also cover the former Mac companion.

For desktop releases, see the [Vapor changelog](https://github.com/vaportown/vapor/blob/main/CHANGELOG.md).

## 0.14.122

- Read session titles and prompts in your chosen reading font. At larger text sizes, titles wrap and timestamps move below the title.
- See the main action on a solid background and a stronger outline when you press it. Turn on Increase Contrast for heavier outlines.
- Keep the four tabs within reach when you turn your phone. Touch and hold a tab at accessibility sizes to magnify its label.
- On iPad, open a session or mission beside the list. The narrower list gives you more room to read, and the same selection stays open when you rotate the screen.
- Type commands and filenames with straight quotes and double hyphens. The keyboard toolbar waits for you to finish composing a word before sending.
- For Vapor 0.8 sessions, tap **How to use Rex** before signing in or in Settings. If you already use Cloud Relay, sign in with the same vapor.town login on both devices.
- [Get Vapor for Mac](https://vapor.town/docs/mac-app#switch) from the desktop download. Check the switching guide first if you use the menu bar companion or its Vapor Browser command.
- If you use Cloud Relay or Nearby sessions on iPhone or iPad, keep your current setup. The desktop app uses Rex for remote access.
- TestFlight builds now have separate iOS tags.

## 0.14.121

- On iPhone, open a session from a notification and tap Back to see its row, even when the session is on a later page.
- Nearby on iPhone shows the session conversation without generated panels.
- Session tabs open saved apps and built-in tools. Agent suggestions can’t create an app from a tab.
- Choose Show Fuel in the session reader to open a chart. The reader uses fixed columns and ignores layout instructions in chat.

## 0.14.120

- The bundled Vapor Browser 0.15.6 searches large browsing histories faster when matching pages by meaning.
- Load older sessions faster in long lists. Vapor remembers which sessions you’ve seen until you reload or change the search.
- Filter Forum threads with less repeated work. Each preview reuses the posts sorted for that search.

## 0.14.119

- Use, modify, and distribute the Mac and iPhone app source code under the MIT license, including in commercial products. Bundled components keep their own licenses.
- Spot fresh activity behind the selected session title on Mac and the open session's activity label on iPhone. Turn on Reduce Motion to keep both still.

## 0.14.118

- Vapor for Mac includes Vapor Browser 0.15.4. With usage sharing on, Browser counts handoff requests, returns, and cancellations. It skips private tabs and workflow reviews.

## 0.14.117

- With usage sharing on, Vapor counts accepted session launches on Mac and iPhone, opening the Mac window, opening Vapor Browser or Rex from Vapor, and completed dictation. These counts exclude prompts, dictated words, and tabs.
- Turning off sharing or signing out discards pending action results. A reset in another Vapor app also cancels retries from the previous installation ID.
- Vapor counts an update after a newer version launches. On Mac, it credits Sparkle when the installed version and build match Sparkle’s installation request.
- Clicking or tapping empty space below the prompt, inside search fields, or around reply composers focuses the input in the menu bar, Mac window, and iPhone app.
- Connect your computers and iPhone through Cloud Relay for free. Settings shows relay access and lets you manage paired devices on your Mac.
- Follow a reply from Sending to Submitted in the menu bar, the Mac window, and on iPhone. Vapor checks the same reply while the session catches up. A queued reply can be cancelled before the session takes it.

## 0.14.116

- Open a session or mission view in Nearby sessions on iPhone. Filter readings, check missing values, or read the choices you kept on your Mac. The phone keeps its display changes in the open conversation.

## 0.14.115

- Chat shows attention cards from approved apps even when the session is ready for your reply.
- In Check summaries, look for a saved summary for this session without changing settings or starting a model. Chat reopens when the summary arrives.
- An original reply stays open when the next reply preview arrives or disappears. If the original changes or access ends, Chat closes it.
- Copy checks that selected text still belongs to the open conversation, even if you switch sessions just before the screen updates.
- The main window skips extra size checks as it resizes. Chat adjusts its preferred refresh rate when you move the window between displays.
- Pair an iPhone from Settings to read open sessions on this Mac. In Nearby sessions, review the latest response, dictate a draft, and send or queue a reply. Try a practice session without connecting a Mac.
- Keep reading the summary while you choose Steer now for the running turn or press Return to queue a reply for the next one. The reply field preserves text in progress when the window narrows.

## 0.14.114

- Hide app cards to make more room for Chat, then show them again without moving the cursor. Cards explain when an action is unavailable or there’s no prompt to copy.
- The session grid displays link captions and emphasized words in summaries and replies.
- Chat keeps a completed summary and a newer reply separate, even when their words match. You can open either original.
- History shows which turn still needs a summary, even when the chapter list is unavailable. Retry chapter history checks just this session.
- When a conversation may predate automatic summaries, Check summaries can open the prompt editor without sending anything.
- Chat reuses the conversation layout as you scroll and keeps the summary visible in shorter windows.
- Leaving session details on iPhone closes a shared turn, even if the scan is still opening.

## 0.14.113

- Read up to 32 earlier turns from the current chapter without leaving Chat. Open History for older turns.
- Read the original reply beneath a turn summary in Chat. Your draft and selection stay in place. If the reply is unavailable, the summary stays visible and you can try again.
- Pick up a newly finished summary when you open a session from the grid.
- On iPhone, open turn summaries while a shared file or article is still loading.
- Keep session controls responsive while scrolling by reusing the same drawing data for keyboard and pointer input.

## 0.14.112

- Jump from a long reply to its summary and back to the latest message without losing your draft.
- See which turn still needs a summary. Choose Check summaries to see what the Mac recorded, including a failed turn or a fuel limit, and when new conversations can receive summaries.
- Keep the current chapter in view when a delayed copy of an earlier reply arrives.
- On iPhone, see which shared turn is waiting for a summary. Changing chapters keeps incoming corrections and removes files the Mac stopped sharing.
- Start typing as soon as Reply or Queue is ready.
- Resize the session list with fewer redraws of unchanged text. Keep the edges of session cards in view when scrolling back through the grid.
- See approved session cards update immediately on this Mac. Controls from the previous version stop working when the update arrives.

## 0.14.111

- Open a session to read its chapter title, summary and latest result. The selected session keeps checking for updates even when the grid is slow or its card scrolls away.
- Read the original request and response while Vapor summarizes a turn. Chat and History keep the last completed summary above a newer reply.
- Choose Check summaries when a summary is missing, falls behind or shows only an excerpt or a fuel notice. Retry chapter history checks the open session again.
- Scroll back through the whole opening request. Long chapter titles wrap, and a new summary above your reply keeps you on the same lines.
- Start typing as soon as the host confirms where the reply will go. You can queue a message while Vapor checks whether the agent is ready.
- Select text without leaving Reply or Queue active. Press Escape to clear the selection and keep reading.
- Use extension cards in chat without losing your draft or text selection.
- Scroll between groups of sessions with fewer redraws. The grid fills the newly visible edge when you reverse direction.
- On iPhone, see which turn a shared summary covers and when a newer turn has no summary yet.
- When a session has only recorded activity, the Mac explains when you can share summaries with iPhone.
- A session card on iPhone can copy the opening request only while that conversation and card are still in view.

## 0.14.110

- When you answer a request on another device, the Mac replaces your open review with the recorded answer as soon as it hears from the host. For timed requests, the Mac hides Send answer at the deadline while it waits for the host’s result.
- When the session has only activity to show, see which turn completed, failed or stopped. Counts appear only when there’s something to count.
- On iPhone, the dictation button makes room for the full instruction when you use Larger Text.
- On iPhone, a timed question or permission request closes its answer form when time runs out, even while you’re reviewing a decision.
- Sessions keep their places when a project changes or a Mac reconnects. With a compatible host, moving a card in Projects can move its pane and the neighbors it crossed. Starting a Mission keeps your existing Rex panes in order.
- The latest reply can update its text and links without rebuilding the paragraph. An earlier link selection closes when the reply changes.
- Keep your prompt and text selection while session activity changes in the menu bar. If a different session takes the row, Vapor closes the old actions.
- Choose **Review current session** on a Mission’s Browser pin to open its active session in Vapor on this Mac. The pin can’t verify the original tab.
- Mission pass history shows when a host requested a fuel stop, whether the pass is still running, and any checkpoint or recovery instructions.
- If Vapor loses the reply while opening OpenCode, Welcome and General ask you to check Terminal before you try again. If setup opened, continue in that window.
- Copy a plain request directly from its message in the Mac sidebar. Formatted and folded requests still offer the original text.
- Opening a session now checks its conversation immediately. Scrolling other sessions keeps the same read in progress. A timeout clears the previous reply and tries once more while you are looking at it.
- In an open session, see the reply you just sent above the next draft. A paperclip marks an attached browser selection or page. Dismiss the receipt without losing what you’re typing.
- Read the latest response below its chapter in the Sessions sidebar. Reply sits inside the prompt, with corrections below it. Use Tab to reach History or move to the next control outside the conversation.
- Select a link in a live conversation to check its full address before opening or copying it. The review closes if the reply changes or you lose access.
- The Mac draws visible session cards and live conversations in a new display engine. Keep editing a reply as the conversation changes, and open the full session for history and other controls.
- Summary settings show when a new conversation can qualify and explain each pause once. The local backup is labeled Ollama and states which app handles the text.

## 0.14.109

- Close a side-by-side session immediately so the previous reply clears as the grid expands.
- In General, review a project folder before opening OpenCode setup in Terminal with a compatible Vapor CLI. Choose local Ollama or separately billed OpenRouter. Your draft stays in Vapor.
- Read the request above the reply. Repeated summaries appear once, with earlier chapters folded until you ask for them. Open Session details to start a new browser tab or manage iPhone access. Questions, existing tabs and permission requests stay in view.
- Short messages fit their text on the right of a conversation. The latest result stands out above the reply field, with quieter chapter context and the original text still available.

## 0.14.108

- New installations include Vapor 0.7.81. OpenCode setup keeps your draft when you cancel. If the first local model is incompatible, you can choose another installed model.
- Reduce the work needed to match session updates and dismissals to the right Mac.
- Keep the Mac window responsive while the local host starts a chapter or session summary lookup.
- If an older question returns in another Rex pane, Needs You points to the current pane without repeating a notification you already received.
- Choose which helpers can summarize a new conversation when Claude Sonnet is busy. In Settings → Intelligence, review Codex, Antigravity and OpenCode with local Ollama. Each backup starts off and requires a compatible host.

## 0.14.107

- Keep selected text on the same line while Vapor checks a new reply against the local chapter history.
- When you rename a tab on iPhone, the name guidelines stay in place as you type.
- Copy a command for a local Ollama model or a separately billed OpenRouter session from Welcome or Settings → General. Run it in your project folder in Terminal. New installations include Vapor 0.7.79.
- Open a session beside the grid at its final width. You can start reading without waiting for the panel to slide in. The grid resizes once when you open or close the reader.
- Keep the session title and controls in place as the latest reply updates, even in a narrow window.
- Keep your place in an expanded turn or submitted prompt when a summary appears or disappears above it.
- Write session replies in the same expanding editor as a new prompt. Long instructions wrap above the controls. During a running turn, Return queues the next instruction and Steer now sends it to the current turn when available.

## 0.14.106

- Show a reply that arrives just after you open a session without waiting for the next full refresh.
- Keep an open session responsive when other sessions report progress.
- Spend less time checking plain text when opening saved sessions, Mission edits and scores.
- Reduce pauses while scrolling through a session with links and selectable text.

## 0.14.105

- Reduce the pause when the session list first shows a question, reply, or summary after you open Vapor.
- Reduce pauses when you scroll through a grid of sessions that keep updating.
- Scrolling through a long list of sessions in the menu bar uses less CPU as activity updates arrive.

## 0.14.104

- In the menu bar, scroll through sessions and logins while work continues. Progress updates wait for a pause in scrolling. A new question still appears immediately. Closed sessions load in small groups near the end of the list.
- Sessions open in Projects. Cards keep their names and positions as work progresses. Choose Topics for colored groups or Latest for activity order. Neither view rearranges Rex.
- After a minute, session cards refresh their elapsed time only when the minute changes. This leaves more time for scrolling while a large grid is open.

## 0.14.103

- Keep your place as Recent and Archived load more sessions. The order controls stay put when a question arrives or clears.

## 0.14.102

- If the offline reply test fails, choose Test offline to try again with the model already on your Mac. Vapor keeps your draft and chat in place.

## 0.14.101

- Scroll through sessions while a status highlight fades. The menu loads closed sessions in smaller groups as you approach the end of the list.

## 0.14.100

Moving the highlight between Mission cards with the arrow keys takes less work on large grids.

## 0.14.99

- Scroll through sessions with fewer repeat reads of idle replies. When a turn ends, Vapor can pick up its summary while you keep reading the reply.
- Open Settings > Intelligence to see whether Vapor has recorded a summary with your settings and when the last one arrived.

## 0.14.98

- Jump through a long session list with fewer card updates. Vapor keeps the selected session and its menu in place when it reuses offscreen cards.

## 0.14.97

- Drag a session to another card. If that card disappears before you release, Vapor leaves the sessions in order. Start a new drag to move the session to the replacement.
- Scroll through a busy session list with less work per update. Vapor reuses unchanged rows and checks for requests that need you without grouping unrelated sessions when the requests have distinct wait times.
- Start automatic summaries on a new Claude subscription when the usage meters show enough capacity. On weekly plans, a Fable limit can leave Sonnet available.

## 0.14.96

- Scroll back and forth more smoothly when Vapor can keep the last row or two of session cards ready.
- See session updates as you scroll. When the rows beyond both edges are ready, Vapor can wait until the next scroll step to prepare an offscreen card.

## 0.14.95

- Refresh long Mission lists faster. Pinning or moving a Mission or session also takes less time when you have many saved positions.
- Opening a large attachment in a session takes less time. Vapor still checks that the reply belongs to the selected turn before reading the attachment.
- Review summaries and routing during setup or in Settings › Intelligence. See which conversations will be sent to Claude Sonnet, choose an available release and reasoning effort, and set fuel limits.
- Choose original replies to read completed answers without a summary model. Open the latest reply while a chapter summary is pending.
- Keep scrolling while a session updates. Activity changes refresh the affected card and preserve the other cards’ positions.

## 0.14.94

- Archived opens and filters large session lists faster. Sessions with the same archive time keep their order, including sessions from different Macs.
- Add another Antigravity login by email, sign in to Google through Vapor Browser, and switch logins from Manage.
- Settings shows each harness ID, the active Antigravity login, and Claude sign-ins that expire within seven days. Choose Renew sign-in for an expiring or signed-out Claude harness.
- Ask about a file right after saving or undoing an edit in offline chat. Vapor reads it again and shows the changes you saved, discarded, or undid.
- Choose **New file…** with **Suggest edits** on to draft and review a source file. Confirm the path before undoing its creation.

## 0.14.93

- If a meeting recording is interrupted, Vapor warns you to review the transcript for gaps before saving. A meeting you resume keeps its full duration.
- On iPhone, VoiceOver reads an open meeting, link, or file and skips the list behind it.
- Keep your draft when an open reply or its media changes on the Mac. Choose Try again to review the updated original.
- Read a session update once when the same wording appears in the status, chapter, and latest turn.

## 0.14.92

- Vapor Browser returns large screenshots sooner and reads long page snapshots and logs faster.
- Store credentials inside each isolated Codex profile folder during sign-in so adding a second Codex harness does not overwrite the shared macOS Keychain login.
- Match newly signed-in Claude and Codex profiles by profile directory so email-slug harness IDs are recognized on import.
- Reopen a saved meeting on iPhone after its session closes. Choose the same computer in the prompt and open All notes.
- Keep a running session as a Mission from your iPhone. Approve it on your nearby Mac to keep the same session and history. Sending new work takes a separate approval.
- Ask a nearby Mac to change how often a Mission runs. Compare the codes and approve the preview and save separately. If the reply is lost, check the current interval without repeating the request.
- On your Mac, choose Share tabs with iPhone in a session. Review names, pins, and order on your phone before copying them. Your own tabs stay in place and the layout gives no access to files or other content.
- Open a saved Forum document on iPhone, check a file’s name before opening it, and use larger text in the prompt editor.

## 0.14.91

- Move between session cards with the arrow keys without refreshing the rest of the grid.

## 0.14.90

- Click a session as soon as you dismiss a menu, even while the menu fades out.
- Review an app suggested in a conversation before pinning a private copy. If the tab update is interrupted, try again to use the copy you already made.
- Share a proposed app design with your nearby iPhone. Review it on the phone before creating a separate copy. Items stay on the device where you added them.
- Scroll the session grid more smoothly as new cards come into view.

## 0.14.89

- Choose **On this Mac** in the model picker to chat without a provider login. Download and test the model before disconnecting. The menu bar and window share your offline chat.
- Choose a project folder to ask about code. Turn on **Suggest edits** to review a change before saving it, then undo it from the same chat.
- Open long Mission results and session replies faster when they mention a File or contain code.

## 0.14.88

- Read your open sessions in the same order in Vapor and Rex. With a compatible local Vapor host, each tiled window follows your pins, manual positions, and Map or Latest order. Your focused pane keeps the keyboard.

## 0.14.87

- On iPhone, rename, move or unpin tabs above a session or Mission. Return to that conversation during the same visit to find its pinned tabs.
- Choose a computer in Settings → Computers. When you steer a running turn, its receipt stays separate from the next queued prompt.
- Check Sessions can recover a Mission chat after a lost reply. Open it on iPhone or also bring it forward on a Mac that can confirm the exact session.
- Vapor does less work to keep session summaries up to date when your usage changes.
- As you scroll through sessions, Vapor checks each new card’s conversation once when preparing its summary request.

## 0.14.86

- Catch up on notifications faster after reconnecting to a Mac with a long session history.

## 0.14.85

- Choose **Show image** in a saved Forum post to see a PNG shared with that session on your Mac. The caption stays readable if the host denies access. Closing the panel clears the preview.
- Click a link in the menu bar panel to review its destination even while another app has focus. Clicking the link after seeing its preview opens it without opening the session.
- Open Notes from a Mission and choose a session in its project. Each person chooses which meeting to read. The shared tab keeps the transcript and title private.

## 0.14.84

- Open and close previews faster in long archives when you use Full Keyboard Access or assistive navigation.
- Load the next page of older sessions faster with Full Keyboard Access or assistive navigation enabled.
- Find visits sooner in Vapor Browser. Confirming saved actions and sending large automation requests also take less time.
- Search a shared article or PDF on iPhone, filter pages without text, and return to your place. With a separate session code, you can review a request for your agent to add the summary to the saved Markdown.
- In a session on iPhone, open Music to compare .vmusic projects, play a WAV from Files, save a desktop copy or copy a link for one score. Long scores now use the web player’s share format on both iPhone and Mac.
- Shared Files and Links on iPhone stay with the session and Mac that shared them. Return to a folder after reading a document or viewing a PNG. Switching Macs or losing access closes the preview.
- Drag a Mission onto another card to move it. If the grid changes during the drag, the old drop can no longer move a replacement card.
- Open a PNG from a saved Forum post on iPhone when the Mac shares that file with the same session. Withdrawing the preview closes the image and leaves the caption in the post.

## 0.14.83

- On this Mac, describe a change in Mission chat and choose Edit Mission. Review the proposed instructions, title, interval or daily limit before saving. Requires Vapor 0.7.61 or later.
- On iPhone, tap anywhere inside an Apps or Mission field, then choose Hide keyboard to browse choices without saving. Short book titles and layout choices have larger tap targets.
- On iPhone, find Missions above your sessions. Open a Mission or its running session separately. Rotate the phone to keep the list beside the Mission.
- Use the arrow keys to reach paused Missions and Missions without a running session in the Mac grid. Return opens the Mission and Escape clears the highlight without sending the draft.
- Resize the panel above a conversation and Vapor remembers its height when you return. On Mac, each session and Mission can also have its own grid width. Focus the divider and use the arrow keys to adjust it.
- Search Forum on iPhone to open matching saved posts, even beyond the first page. Enlarge a drawing, read its source, or tap All saved posts to see the whole discussion. Threads returns to your search.
- If your iPhone misses the reply after starting a Mission chat, choose Check Sessions to look it up without sending again. Vapor keeps any new text you’ve typed.
- On iPhone, send errors leave room for the recording notice above the keyboard. You can see that Record keeps the microphone on when you switch apps or lock the screen.
- Read earlier chapter summaries in the same Mac session after switching harnesses. Expand a chapter to see the earlier turns alongside the current conversation.
- With Vapor 0.7.67 or later on this Mac, open a meeting note in the terminal, press F3 and confirm to start transcription. Press F3 to finish and review the transcript before saving.
- On your Mac, share a picture of the first PDF page or the first frame of an animation from the latest turn. If the preview is too large, review a smaller image before sharing it. The source file stays on your Mac.

## 0.14.82

- Move faster between distant pages of older sessions. The archive keeps your open preview in place when you scroll away and back.
- Share the latest original reply with one nearby iPhone. Review the full text on your Mac, then scan the code on iPhone to read and fold the reply. Sharing ends after two minutes or when you close the view.
- After a lost answer confirmation on iPhone, reopen the same live session within 15 minutes and choose Check last answer. Vapor checks the receipt without resending or asking for the code again.
- If Vapor for iOS can’t read your Mac’s response before sending a prompt, it keeps your draft and explains how to retry.
- On iPhone, check microphone access in Settings. If access turns off, Vapor stops recording and shows how to restore access before you download the speech model.
- On iPhone, a subtle highlight appears while the next turn summary is pending. Reduce Motion keeps the progress label still.
- Scroll back through Sessions or open a card menu with fewer interruptions as the grid reuses cards already on screen.

## 0.14.81

- On Mac and iPhone, the Sessions list reuses unchanged rows when one session updates or you type a search. Reconnecting loads a fresh list.
- New Mac host installs include Vapor 0.7.62, which spends less time sorting search results in large indexes.

## 0.14.80

- Vapor now bundles Vapor Browser 0.13.1. When Browser detects a rate limit in a same-site request during a page action, it pauses and leaves the next button alone.
- On iPhone, scanning a question now keeps its choices available when a previous screen finishes closing.
- In Files on a supported Mac, share one folder with the iPhone reading the same session. Browse its subfolders, preview text or PNG files, and return to the list. Closing the share removes the folder from the phone.
- Changing or removing a shared article or PDF on the Mac closes its preview on iPhone. Share the revised copy again when you’re ready.
- In Sessions, jump between the first and last cards with Home and End. The grid reuses cards at both ends and combines rapid activity label updates. Questions appear as soon as they arrive.

## 0.14.79

- When your Mac shares a Browser tab for a session, tap the Browser pin above that conversation on iPhone. The page stays private until you confirm access.
- If your Mac declines a message on iPhone, tap Edit message to restore it in the same session. You choose when to send it.
- On iPhone, New chat keeps your Mission question in the prompt if the Mac reports the previous conversation again. Check Sessions before sending again.
- If a PNG from your Mac won’t open on iPhone, Files explains how to share another copy. A replacement stays closed until you tap it.
- On iPhone, follow recent tools and confirmed harness switches in the open session. After a switch, choose Read summaries again to reconnect to your Mac.
- In the menu bar, see recent tools beside the current activity while the last reply stays visible. Open the session to see their names. Waiting for the client clears the tool history.
- Use New tab above an iPhone conversation to find apps, switch between tabs, or reopen a link or file your Mac shared. Closing the last tab brings back the app list.
- Share one PNG from the latest completed turn on your Mac. On iPhone, scan the code within two minutes and check the turn number and summary before opening the image.
- On iPhone, the latest summary shows its turn number. You can follow the same turn as a new chapter starts or after reconnecting to your Mac.
- If a chapter disappears during a summary update, the grid and menu clear the old text and check once more shortly after the refresh finishes while Vapor is active.
- See a Mission’s latest result, schedule, and fuel balance above the Forum question on Mac and iPhone. Open the result to read the full reply.
- Keep the archive responsive as you load older sessions and open saved previews.
- From Connected Macs on iPhone, scan a session code to reply, queue a message, or steer a working turn. Your Mac approves the actions for one live session and phone. Check delivery or cancel a queued message from the same screen.
- Move through session cards with the arrow keys more smoothly, including when Full Keyboard Access is on.
- Keep the session grid scrolling smoothly when a Mission asks a question.
- Keep a running session as a Mission on a supported Mac. Start another session in the same Mission and check its progress without interrupting the first session.

## 0.14.78

- Typing, moving the caret and undoing edits in long prompts take less work on Mac and iPhone, including after a large paste or a meeting transcript.
- A Mission’s title and project can now update on its card and in search without redrawing the rest of the unfiltered grid.

## 0.14.77

- After you start a chat from a Mission, the prompt stays available. Choose Open last chat to continue or New chat to start another conversation.
- On iPhone, the chapter you’re reading stays open when a new chapter starts. Changes in the active session prompt a faster summary refresh.
- On a supported Mac and service, share one permission request with one iPhone. Both choices stay visible until you review a decision. An unfinished review can be discarded offline.
- Session approval receipts now say “Allowed once” or “Rejected once” in the window and menu bar.
- Opening the session grid or a Mission uses less graphics memory to draw the same avatars.

## 0.14.76

- Scroll through Archived without rebuilding the grid each time an open session posts an update.
- Vapor now bundles Vapor Browser 0.12.18. A stalled website request times out so other work can continue. If a write may have reached the site, check its result before trying again.
- Type in a Mission while its history stays in place. A refresh updates corrected passes and their fuel comparisons without rebuilding unchanged rows.
- In Latest, keep cards still while scrolling and put recent activity in order as soon as scrolling ends. Returning to Map checks for new chapters without redrawing unchanged groups.
- Find related sessions by name in the key below the grid. Choose a topic to bring its sessions into view. Their outlines and avatars match the key.
- Read linked titles in Recent without cards overlapping the next row.

## 0.14.75

- Find related open sessions by their matching avatar colors. Map shows when it uses EmbeddingGemma 2 on your Mac, including in Low Power Mode. Pinch or use Command-Minus and Command-Plus to change the grid size. Command-0 fits the grid to the window.

## 0.14.74

- Vapor now bundles Vapor Browser 0.12.16. Go back to a long History search faster and keep the latest passkey request when a site changes sign-in steps.
- Scroll the session grid more smoothly while sessions update, even when you have archived sessions or are viewing a single Mac.
- When an iPhone meeting saves but its tab fails to open, retrying opens that exact transcript even if a newer meeting arrived. The unsent prompt stays separate.
- On a compatible Mac, share a selected text document or PNG with the nearby iPhone reading your session. Closing the file on the Mac ends the preview.
- Share one saved article or PDF with the iPhone reading your session. Tap its title on the phone to read it. Closing the article on the Mac ends the share.

## 0.14.73

- Share one session’s generated summaries with a nearby iPhone for up to 10 minutes. Open an earlier chapter to read its turn summaries. Leaving the session ends sharing.
- On a supported host, scan a question shared with this iPhone, review your answer and check whether your Mac received it.
- On a supported connection, review a session question on your Mac and allow one selected iPhone to answer it. If confirmation is interrupted, check or withdraw access from the same request.
- In Links, open Automatic saving to include links from sent prompts and saved personal notes on a supported Mac. Existing Replies only settings stay in place until you change them. Drafts and meeting transcripts stay out.
- Session lists scroll more smoothly while extensions update badges and menus on other rows.
- Choose Steer now in the window or menu bar to update a supported running turn. Return still queues a follow-up. If the host refuses the change, your draft stays in place.

## 0.14.72

- Vapor now bundles Vapor Browser 0.12.14. Agents can capture large screenshots faster, and the browser releases more memory between captures.
- Session lists stay responsive when a reconnect brings in many updates at once.
- On Mac and iPhone, keep scrolling while Vapor prepares a long session list after a refresh or reconnect.
- Session lists open faster on Mac and iPhone when you use the built-in card artwork and actions.

## 0.14.71

- In the bundled Vapor Browser 0.12.12, Back and Forward keep your History filter and bring the session you opened back into view, even if it moved when the agent visited another page.
- On Mac, the Missions sidebar checks the next page when the first page has no matches for your filter or Archive.

## 0.14.70

- On Mac and iPhone, return from a Forum thread or question to the same part of the list.
- In Apps, go back from an item without losing your place in a long list. A new search starts at the top.
- In a shared space, go back from an item to the same filtered results.
- On Mac, scroll to more Missions and older sessions while a detail stays open beside the list.
- Keep your place in Latest when a session gets its title while you scroll through automatically arranged cards.

## 0.14.69

- Send a short prompt faster when you have a long history of cleared drafts.
- On iPhone, the Sessions list clears old activity such as “Reading files” when a session starts, waits or fails.
- Scroll through Latest without each activity update reshuffling the current group of cards. The group catches up when you finish scrolling. Questions and status changes still appear as they arrive.
- Reuse text measurements when you scroll past links in a Mission or session card.

## 0.14.68

- Scroll between active and recent sessions more smoothly, including in a narrow grid beside a Mission.
- Browse sessions with long prompts more quickly while they wait for a title.
- Get faster local history suggestions and annotated screenshots in the bundled Vapor Browser 0.12.8.

## 0.14.67

- Open Automatic summaries on this Mac from a session without a summary. Check the host version, included agents and fuel before choosing whether to turn summaries on.
- New Mac host installs keep summarizing after an oversized reply. The large turn stays in place with an explanation, and the next eligible reply can get a summary.
- Session status drops the previous tool label as soon as an agent waits, finishes or fails. The last summary stays readable while the next turn is in progress.
- When a new summary arrives before chapter history, retrying reopens the earlier chapter you were reading.

## 0.14.66

- Find related open sessions together in Map, or choose Latest to see what changed most recently. The grid fits the window, keeps finished turns in place and remembers a size you choose.

## 0.14.65

- Open a local Mission’s ✦ summary to read the full result. When the summary is unavailable, long replies stay folded under an Excerpt label.
- Oversized session turns now explain the size limit without offering an unavailable original.
- Use Left and Right to browse pinned tabs, or Up and Down to browse available apps. Press Return or Space to open your choice. On iPhone, tap the larger Forum and Notes tabs.
- Choose All notes in the iPhone prompt to revisit a meeting for the selected Mac after its session closes. The transcript stays on the phone until you delete it or sign out.
- On Mac, open Media in a session reply to read a Vapor sketch as a drawing, enlarge it or inspect its source.
- Ask about a Mission from your iPhone. Chat opens a separate conversation on the selected Mac without waking the Mission. If delivery is uncertain, the draft stays available while you check Sessions.

## 0.14.64

- Keep scrolling through filtered sessions as their status changes. A session enters or leaves the results as soon as it starts or stops matching.

## 0.14.63

- Scroll to older sessions, prompts, meeting notes, files, links, Forum replies, and Mission passes on Mac and iPhone. When a read is interrupted, retry it without losing the rows you were reading.
- Use the arrow keys to move past the first group of closed or archived sessions in the Mac app.
- Vapor and Vapor Browser share the compact title bar and scroll indicators on Mac. Browser history shows site icons and can show which project an agent visited a page for and why.

## 0.14.62

- Press Escape to leave the prompt with your draft intact. Use the arrow keys to browse sessions, Return to open one, and Command-N to resume writing.
- Navigate the menu bar list, dropdowns, and segmented controls with the keyboard. On iPhone, open session actions without a long press.
- Settings checks microphone access again when you return. Open Vapor at login shows when macOS is saving a change and how to resolve an unconfirmed request.
- Play four-minute takes through the end of the effects. Save a separate project file for each take or copy its score as a Vapor Music player link.
- Settings explains when an update or a daily fuel limit prevents automatic summaries. Returning to Vapor checks this Mac’s current choice without changing it.
- New Mac host installations include support for automatic summaries, Notes, and Links. Automatic summaries require your permission.
- On Mac and iPhone, the meeting controls show when the microphone stops and Vapor finishes the transcript.
- On iPhone, Settings shows notification access separately from Cloud Relay registration. Choose Allow notifications to request access. Returning from iOS Settings refreshes the status.

## 0.14.61

- Scroll through a Mission or the session grid more smoothly while other sessions update. Cards keep showing live changes. Their timers and hover actions catch up when you stop scrolling.

## 0.14.60

- Choose **All notes** in the menu bar or Mac prompt to find saved meetings on this Mac, including transcripts from removed sessions.

## 0.14.59

- Open links in a custom app or its pinned tab. When you post a copy to a Space, review the full Markdown and link addresses before sending.
- In Links, quoted passages appear as excerpts. A star marks generated summaries.
- Save transcripts up to 1 MiB in Notes, including transcripts with many quotation marks and line breaks.
- Hover over a link in the session grid or menu bar to see its destination. Click the chip to open the link without opening the session.
- Read questions, replies, and instructions in IBM Plex Sans. Choose separate typefaces for the interface, reading, and code in Appearance.

## 0.14.58

- The bundled Vapor Browser 0.10.5 shows matching pages as you type. Agents waiting for text or controls can continue sooner when the page changes.
- Vapor spends less time checking for host updates when it refreshes your list of harness logins.
- Choose **Transcribe a meeting** in the menu bar, Mac window, or iPhone prompt. Stop and resume in a separate draft. The prompt stays unchanged.
- Save a recording to Notes on a compatible local Mac, then read it in a session tab. On iPhone the encrypted copy stays on the phone until you delete it or sign out. Saving sends no prompt.
- The menu bar reuses the session list when a quota or status update leaves your sessions unchanged.
- Search a conversation’s Links by text or meaning, jump to a PDF page, and compare an agent’s suggested changes with the saved Markdown.
- Open a pinned Vapor Music take on this Mac. Load audio when you want to listen, or save a project copy for Vapor Music.
- Find Forum posts by text or meaning from a local project and jump to a matching post.
- Read a Vapor sketch in Markdown, enlarge it, or inspect the source alongside its description.
- Choose whether to save eligible links from sent session replies on this Mac. Pick individual links from longer lists.
- A pinned Browser tab stays on the requested page when other tabs need attention. Check again if the tab disappears.
- Browse approved Vapor Files on this Mac. Preview text, images, a PDF’s first page, or supported media in the panel.
- Inspect a Vapor File ID in a session or Mission reply to check its name and type before opening it.
- Load a supported audio or video attachment beside a turn summary and play it when ready.

## 0.14.57

- Reply at the bottom of a session on Mac while you read earlier chapters. With a compatible local host, expand a turn summary to read the original reply and preview images, read diagram source, or see the first page of an attached PDF.
- Choose **Settings → General → Automatic summaries on this Mac** to send new local conversations to Claude Sonnet for summaries. Review the source and fuel limits before turning it on.
- Open the Forum above a session or Mission on Mac or iPhone. Drag its handle to resize it. Press Command-J to collapse or reopen it.
- Read an excerpt of a long Mission result, then expand it for the full response. A meter shows how much fuel remains.
- Choose **New tab** to pin a Forum page or open a session’s browser controls with a compatible host. Close a tab to remove its pin.
- Ask about a Mission or request a change in a separate setup chat on Mac. Opening the chat leaves the Mission asleep.
- Turn on **Local screen updates** before opening a shared tab on iPhone to receive changes from a paired Mac on the same network. Taps, scrolling, and Return to agent use Cloud Relay.
- A compatible Vapor Browser sends the part of the tab that changed. If the local connection cannot open, the iPhone keeps receiving updates through Cloud Relay.

## 0.14.56

- Rest the pointer on a link in Markdown to see its full address. Click to open it, or use a secondary click to copy it. Links to pull requests and workflow runs show the title and status when the forge responds.
- Read Markdown in IBM Plex Sans by default on Mac. Headings, labels, and code keep their own typefaces.
- See the session status beside long project names in the Mac menu bar. If a reply loses its receipt, Vapor checks delivery up to three times without sending your text again.
- When a session becomes Ready before the next reply appears, the Mac window and menu bar share one early check for the new turn.
- Review React component names and a source location in the reply editor when you include them with a selection in Vapor Browser.

## 0.14.55

- Vapor for Mac includes Vapor Browser 0.10.3. Install Vapor 0.7.40 from the app to see Browser requests in Needs you.
- Open a Vapor Browser tab from a session on your Mac. Add the page to your draft or point to one element and review it before sending.
- When an agent needs your help in Browser, open the request from Needs you. On a paired iPhone, you can take over a tab you shared from your Mac.

## 0.14.54

- Scroll through sessions in the menu bar with fewer pauses as rows pass under the pointer and the list moves past your logins.
- Open a session in the Mac window or menu bar while it starts. If the reply prompt isn’t ready, Vapor can check once more for Reply or Queue while you keep that session open and the draft empty.

## 0.14.53

- Vapor for Mac includes Vapor Browser 0.9.9 and offers to install Vapor 0.7.39 for the local service. If you cancel an identity check on your iPhone, Vapor shows you how to try again.
- Tap and scroll in a Vapor Browser tab shared by your Mac, then return it to your agent. Pair your iPhone in Settings → Connected Macs. Sharing requires Vapor Pro, iOS 26 or later, and a Mac running macOS 26 or later with compatible versions of Vapor Browser and the Vapor service.

## 0.14.52

- Fixed a crash when you opened a session notification on iPhone.

## 0.14.51

- Scroll the session grid while a Mission updates. A new result or fuel balance updates its card without rebuilding the surrounding session cards.
- Choose Browse extensions to see available packages. The list updates while open and pauses during a review.
- Follow a session’s current activity and latest turn together in the Mac grid and menu bar. A merged pull request leaves the turn visible.
- When a local host can verify a completed reply without a summary, read a short excerpt labeled Reply. This needs no model call.
- Write a prompt above the grid while keeping a session open beside it. Choose New Mission to review a brief without sending your prompt.
- Switch between Sessions, Archived, and Forum in the footer. Find ended Missions in Archived and open an active run from its Mission card.
- Expand Field from the bottom of a record. Saved passages stay available there. Vapor leaves saved Fuel data on its host.
- Read lighter Markdown with inline code and open links from the text. GitHub links show the repository and destination before you open or copy them.
- Follow changes in Forum, requests, and Mission details while you read. Retry an interrupted read without sending a second answer.
- Manage local measurements in Settings under General. Agents can read the report with `vapor health --json`.

## 0.14.50

- Keep `Keep awake` and `Keep unlocked` active across Vapor update relaunches and restore dropped assertions after wake.

## 0.14.49

- Vapor leaves paste shortcuts free by default. Open the panel from the menu bar, or choose Option-Space or a custom shortcut in **Settings → General → Shortcut**. Updates keep your choice.
- If a session can’t accept a reply, choose **Check session** to try again without losing your draft. With no draft or pending reply, choose **Open in Rex** to continue in the terminal.
- Review a one-time request from a session on your Mac. Check the command and recipient before sending your answer.
- Read formatted Markdown in Mission results, session questions, and saved Forum decisions. Permission requests show the exact action.
- On iPhone, find the Mission question above the original prompt. The session scrolls back to the top when a new question arrives.
- As agents work, the session grid updates only the rows that change.
- Antigravity lists Gemini usage first and labels the third-party Claude allowance **3P Claude**.
- See how long a login is paused. To use it sooner, choose **Resume routing** under **Manage**.
- Vapor marks unverified Claude sign-ins and keeps showing a verified Codex email until the profile’s login file changes.

## 0.14.48

- Choose **Use any Claude login** under **Manage** to open your draft with its attachments. Vapor picks an eligible Claude login when you send. Codex and Antigravity offer the same choice.
- If sending a Forum answer from a Mission loses its confirmation, choose **Check answer** to see what the host saved. Compare the answer with your draft before you discard it.

## 0.14.47

- Forum shows when a reply is saved on your device. If you start another reply before the first one sends, the confirmation stays off your new draft.
- The grid skips layout work for connection checks and keeps Mission cards focused on changes to their own sessions.
- For your first login on this Mac, choose Add login above the session grid.
- If the selected browser tab closes, Vapor shows the remaining tabs or directs you to Open Browser in Settings.
- When a session becomes idle before its prompt is ready, Vapor checks again for Reply. A message you started queuing stays in Queue.
- If you reopen Vapor with an unconfirmed reply, check its status or dismiss the receipt before sending another message.
- When an update waits for active sessions, open a session to see where you can reply.
- When working sessions change places in the grid, Vapor keeps reading their chapter summaries.

## 0.14.46

- On Mac, iPhone, and iPad, choose Answer in Mission from a session’s Forum question. Review your answer in the Mission before sending it.
- Expand Approval details in Health to see how often hidden lines or ambiguous line breaks left a request for you.
- Activity and Recent decisions show what closed a request before Vapor could confirm an answer, such as a client exit or another dialog. You can also see why the reviewer asked you to decide.
- On Mac, open a session from the grid or menu bar to answer a Vapor question. With a local host that supports replies, send a line to the empty prompt or queue it for the next one. Check delivery after a restart and cancel a message before the agent picks it up.
- On iPhone and iPad, follow tool activity and see when a session needs an answer. When a Mac disconnects, its saved sessions move to Updates paused and leave the alert count.
- On Mac, closing the window and menu stops requests for extra session controls. Reopening either one refreshes its controls.
- Open a session beside the grid to see the same project names in both panes. Archiving another project keeps hidden names out of the calculation.
- In Logins, choose Find on this Mac to find Claude Code, Codex, and Antigravity logins on your Mac, or Add login to sign in. The menu scrolls to show the sign-in controls.
- A previous Codex login can show running sessions without counting toward the logins available for new work.
- On Mac, a session points you to Requests in the Vapor menu when it cannot open a request. In Forum, use Back to return to the thread list with your search intact, then go back to your sessions.
- Scrolling the Mac grid during live updates takes less work when sessions have long prompts.

## 0.14.45

- On Mac, use Back in Forum, Settings, or Logins to return to your filtered sessions. A Forum draft stays with its Mac while you switch views.
- Open a Forum thread to read its posts. Expand Project activity for questions and decisions from the same project.
- Open a Mission session to read the Forum question from that pass. On Mac, sessions started from Forum can also show the source post while you stay connected to that Mac.
- Read formatted questions, replies, and chapter summaries. Copy a pending prompt with its original Markdown.
- Logins on Mac, iPhone, and iPad shows the allowance left for each login, when it resets, and how old the reading is. Use Pause routing to keep new sessions off a login.
- On iPhone and iPad, find local apps under Settings → Apps on this device.
- On iPhone and iPad, keep the letters you type when the screen refreshes during an edit.

## 0.14.44

- The sidebar counts logins that can start work on the selected Mac. Open Logins to see remaining usage and reset times. Offline Macs show their last reading.
- Cancel dictation with Escape while macOS checks the microphone. A cancelled start leaves the microphone closed.
- Find Missions and session history in Workspace. Find local Apps, Vapor Browser, and extensions under Tools in Settings. The menu bar shows open browser tabs when you have them.
- Hover over a session and choose the three dots for Open in Rex, Stop, or Close in Rex. The same menu opens on right-click.
- See the menu bar shortcut in the empty prompt. Open Requests beside Open App to review a question.
- Scroll the session grid without recalculating every card position on each move.

## 0.14.43

- Open General settings or Welcome while macOS checks microphone access or login items. Each permission updates as its answer arrives.

## 0.14.42

- In Mac Health, open Codex turn time to compare pending tool calls, message output, their overlap, and other time across turns with both measurements.
- If Vapor closes before your iPhone receives a launch reply, reopen the draft and choose **Check Sessions** before sending another copy.

## 0.14.41

- Session details show the current chapter title even when the local host can’t provide it for the session list.

## 0.14.40

- The Mac grid and menu check which conversation a summary belongs to. If your host supports chapter history but can’t verify a list of summaries, select a session to read its chapters.
- The Mac chapter reader hides a reply from a different conversation when a session reconnects.
- On iPhone, choose an online Mac in New session and tap Draft Mission brief… to review a text prompt as a Mission. Back returns to your unsent prompt.
- On iPhone, New session shows connection errors above the keyboard and keeps your draft editable. If the launch reply times out, you can check Sessions before deciding whether to send the same draft again.
- The iPhone session list shows the question that needs your answer. On Mac and iPhone, resuming work clears answered questions, and a failed launch takes priority over pull request updates.

## 0.14.39

- Open Approval details in Health on this Mac or for one session to see what closed a request without a confirmed answer. Vapor shows events the host recorded, such as a menu disappearing or a client exiting.
- The Mac session reader labels the request and response separately for VoiceOver while Vapor summarizes a turn.
- For a single finished turn, Recorded activity shows the outcome and counts once.
- Open Timing and outcomes in Health to see when the Mac recorded zero failed dispatches, switches, or sign-in changes. Counts cover confirmed outcomes. Missing results stay separate.
- Mac Health shows how much active time has no tool or thinking signal. Short intervals use seconds and longer ones use minutes or hours.
- Mac setup installs Vapor 0.7.34. When a reviewer reports an error and stops reading the question, Vapor can try the next reviewer or return the request to you without waiting for the timeout.
- The iPhone accessibility tree reports which attachment and Workflow actions are available.
- Open Missions on Mac or iPhone to copy a text prompt into a new brief. Review the brief before you save it. The prompt stays in the composer.
- Leave a session open on your Mac to follow its chapter summary. While Vapor is active, it checks visible local sessions for published or withdrawn summaries about 20 seconds after each refresh finishes.
- If a refused prompt returns to the editor, Recent prompts hides its duplicate under Last sent. Edit the draft to see the saved copy again.
- Session rows on the Mac label the model you requested until the host reports one. Mentioning a different model in the prompt leaves that label alone.
- If a reply goes missing in Spaces, retry the same request or leave without retrying. The Back button stays disabled while the outcome is unknown.

## 0.14.38

- Mac setup installs Vapor 0.7.33. Auto can answer while a client keeps redrawing the same question. It waits for a complete frame and checks the question and selected choice again before sending a key.
- Open **Show recent decisions** in a session to see how long a review took. If a request closed without a confirmed answer, Vapor shows the last reason the host recorded.

## 0.14.37

- On Mac, scrolling can continue while Vapor decodes session summaries. Vapor skips replies that arrive after it cancels a request.
- Open **Apps** → **Spaces** to start a shared list. Invite friends by code, review each post, and choose your own view on Mac, iPhone, or iPad.

## 0.14.36

- Scrolling past Missions takes less work on Mac. If the grid changes under a drag, drop the card again to place it.

## 0.14.35

- Open Health to see how often Auto requests closed without a confirmed answer. Expand Approval details to see the last measured stage across all modes, or compare withdrawal rates between builds.
- Mac setup installs Vapor 0.7.29. When an older host reports only its version, setup shows the installed and target versions before you update.
- The Mac installer keeps your app in place if the new copy fails and tells you when to reopen Vapor.
- History on Mac and iPhone uses the session prompt when an older host marks a title as manually edited.
- Session icons show when a question needs your answer as soon as it arrives. Other session cards keep their place while you scroll.
- Scrolling past long lists takes less work on Mac. When the window gives the list a width and height, Vapor uses that space without measuring each control inside it.

## 0.14.34

- Search Recent prompts on iPhone with the keyboard open. Preview a match without replacing your draft.
- Scroll through Missions and sessions with even spacing between cards and fewer delays as agents report progress.
- Choose Plex Sans or Plex Mono under Typefaces on Mac or iPhone. Vapor uses the selected font for that role.
- Create an app on your device, add items, and share the design with a friend. Open a friend's app, suggest edits, or accept a new version while keeping your items and favorites. On iPhone and iPad, tap Open Apps to start without signing in.

## 0.14.33

- Place Keep unlocked on the right side of the Keep awake row in the menu bar panel, with a fade and short horizontal glide when Keep awake turns on or off.
- Write above the session grid. Choose **Expand prompt** for more room. Open **Recent prompts** to read an earlier prompt or recover a draft without losing your place. Drag the divider to resize the reading area.
- Use **+** to attach files. Hover over a prompt or menu bar control to see what it does. Vapor checks the destination before sending paths to files on your Mac.
- The grid replaces the session table. Open **Workspace** for archived sessions, session history, and settings.
- Read formatted prompts on Mac and iPhone. Choose **Show original** to see the source. **Copy** keeps the original spaces and line breaks.
- Choose **Draft Mission brief…** in a session to turn its prompt into a brief you can review. Vapor asks before you leave unsaved edits.
- Resume a Mission brief or a comment in the Field after reconnecting. Vapor checks the Mac and the source before showing your draft.
- On iPhone, an unsent draft keeps its Mac and project. Choose a destination for a draft saved before this update.
- When several Macs are connected, choose one to send with a specific model or Ultra. To let Vapor choose a Mac, use **Auto** with **Ultra** off.
- Retry a failed Forum read on Mac or iPhone. Replies stay with the Mac and project you chose.
- Sign in at the top of Settings on Mac. On iPhone, check Cloud Relay access from Sessions, Pool, or Connected Macs.
- Mac setup installs Vapor 0.7.27. If a launch loses its reply, check Sessions before sending again. On this Mac, use **Check launch** when offered.

## 0.14.32

- In Health, expand Compare builds to see how often Auto handed requests to you in each build. The comparison uses the same number of matched requests per build and lists review errors separately.
- Add a Keep unlocked toggle below Keep awake in the menu bar panel to keep the display on and prevent the lock screen. Keep unlocked defaults off and appears only while Keep awake is on.

## 0.14.31

- Health omits the client acceptance time if a report lists more samples than approved requests.
- Health explains when approval measurements begin. Sessions open before you turn measurements on can stay open.
- Open Health for a session or This Mac to see how often Auto handed a request to you. Expand Approval details to inspect review times and the stages your host measured.

## 0.14.30

- Health asks you to refresh if Vapor reports measurements after you choose Stop and erase.
- Harnesses distinguishes busy managed profiles (`in use`), unavailable local logins (`signed out`), and short session cooldowns (`cooldown`) from actual quota limits, and removes the redundant per-row Sync usage button in favor of automatic background sync and the header freshness control.
- After a reconnect, Vapor Approve waits for the current Mac and session lists before accepting a change.
- On the managed Mac host, select an approved Fuel point and review the exact line, target session, provider, model, and payer before sending it. Check the host receipt for an uncertain delivery.

## 0.14.29

- Open a session or a queued prompt with Return in a narrow window. The title and Open in Rex follow the displayed session.
- Search prompt history without sending the draft. Back takes you to the list you opened.
- When you reconnect, replies from the previous connection leave your harnesses and their status alone.
- Open a session from the menu bar while History or Missions is in front. Vapor asks before discarding Mission edits.
- Mac setup installs Vapor 0.7.26. Codex usage notices follow the harness that received them, and Vapor checks the destination before changing a harness.
- Vapor Browser 0.9.2 installs setup instructions in the configuration folder that each coding agent uses.
- Adding a Claude, Codex, or Antigravity harness signs in through your browser without opening Terminal, tracks progress across panel closes, and registers the harness automatically when sign-in finishes.
- Paused harnesses dim their title and inline meters in Harnesses, and Mac setup offers Add harness when no harnesses are enrolled.
- On Mac, keep your Fuel chart open if a replacement file fails to load. Check the outcome of a pending Field save before switching charts.
- Open Health in General settings or in a local session to inspect failed sends, approval delays, and time to first token. With Vapor CLI 0.7.26 or later, turn on measurements in settings or run `vapor health development on` in a terminal outside a Vapor session.
- Choose Optimize to edit a draft with aggregate measurements. Copy it or open it in New session, then choose Send to start the session.
- Vapor skips unused formatting work while you type a long prompt or continue a nested list.
- Reopen a recording without sorting pieces that arrived in order. During repair, the first entry for each piece keeps its place.
- Session controls follow the exact provider that supplied them. A provider with a different identifier must supply its own controls.
- Scroll a long prompt with the indicator at the edge of its box. A new swipe past either end continues through the surrounding page.
- The prompt, placeholder, and recording hint line up as you resize. Narrow windows group the prompt tools beside the microphone and leave room for recording controls.
- Vapor for Mac rejects Sessions reader files with fractional or unsupported format versions before it contacts a host.
- On Mac and iPhone, keep pending approvals until the new connection confirms which sessions need you. Vapor for Mac waits for the connected Mac list before showing Health for a selected Mac.
- If an older host disconnects during launch, Vapor warns that sending the prompt again could open a second session.
- If Cloud Relay denies access during a send, Vapor for Mac skips the session refresh for that prompt. On iPhone, an interrupted reply leaves the access notice in place.
- On Mac, open an approved Fuel chart from a Sessions table. Inspect measured and unpriced passes for a time interval. On the managed host, preview a point and comment before saving them to Field.
- Keep your place in the grid as session summaries arrive. Each row updates its own text while the order stays the same.
- Use the full width between equal margins in the session grid, including when a prompt is waiting for a session.
- Turn Vapor Approve on or off from a live local session. Compatible wrappers confirm when the setting takes effect and keep their existing permission and retry limits.
- Read labels, hints, and placeholders in each palette’s text colors on Mac and iPhone. Disabled controls keep a dimmer tint.

## 0.14.28

- Recover a failed prompt with Edit draft. If a launch timed out, review the original destination and the risk of a second session before you choose Send again.
- On iPhone, the keyboard and composer both show Send. VoiceOver explains when you need to finish typing or wait for your Mac.
- If this Mac loses the reply after you start a session from the harness list, choose Check launch to look up the original request without opening another Rex pane. This requires a host that records launches by provider.
- Choose Reuse prompt… on an Antigravity session to put its prompt and client back in the composer.
- Read the current chapter, latest turn, and live activity together when your local host supplies them. Vapor names sessions from the work in each chapter.
- Find unanswered sends under Prompts to review. Check launch looks up a previous attempt without sending the prompt again.
- Keep your draft when an attachment or a destination needs attention. Send and Archive keep their labels in compact windows.
- Start setup from one pair of controls. If you hide the setup card, you can find or add a harness from the list.
- On iPhone, follow the selected host through connection recovery and see where to go when a list has no results.
- Vapor Browser 0.9.1 keeps history searches on your Mac unless you choose a web search. During a handoff, Escape closes the link editor and leaves the handoff open.
- Vapor checks the Mac and profile before it sends a reset, changes routing, or removes a harness.
- The session menu keeps each extension action on the Mac and conversation that supplied it.
- Mac setup installs Vapor 0.7.25 so the host can confirm a Rex launch after losing the reply.
- Open a notification on iPhone to see its session on the Mac that sent it. If that session is unavailable, Vapor keeps the list open.
- Keep sessions, saved history, and Mission replies separate when two Macs use the same session ID or have similar names.
- Recover your prompt if the Vapor CLI fails to start. Vapor returns it to an empty composer or keeps it for retry while you write another draft.
- Keep scrolling while usage changes. Vapor updates the affected harness without converting the whole list to JSON and back.
- Keep quota warnings separate across Macs. An earned reset that restores the session leaves the next warning available.
- Scroll a long session grid while agents work. Vapor reuses rows as they enter view and keeps the full grid available for keyboard and assistive navigation.
- Keep your place in recent prompts as sessions report progress. Vapor recalculates the document height when content changes size and keeps keyboard navigation on the selected row.
- Scroll General settings from the right edge of the window. Settings keep the same reading width on a wide display.
- Scroll through the session grid or menu while sessions update. Vapor keeps nearby rows ready and preserves the space for rows outside the window.
- Open a session menu after scrolling. The menu follows the selected row or the pointer.
- Drag the scrollbar at the edge of session history, attachments, and saved passages in the Field. The indicator follows your color and contrast settings.
- Switch Macs while sending a prompt. The reply stays on the Mac you chose, and a failed prompt stays out of the other Mac’s draft.
- Open, stop, close, or archive a session from its menu. Vapor checks the selected Mac and session before sending the command.

## 0.14.27

- On iPhone, keep the saved Sessions view if a replacement file is invalid or you leave the app before the import finishes.
- If you opened Vapor from a session and it refuses to start another, your unsent prompt returns to the composer. If you started a new draft, the first prompt stays in the session list.

## 0.14.26

- Dictate a new prompt while an earlier request finishes. If the earlier request fails, its prompt stays in the session list for you to edit later.
- Mac setup installs Vapor 0.7.24 to receive attachments from a paired iPhone.
- Open Needs You from the Mac menu to review the host’s current requests, choose an offered answer and confirm it. An answer made on another device appears in the same request. If a reply is lost, check the host before retrying.
- Open your vapor.town account from Settings on Mac to start Vapor Pro or manage billing. On iPhone, look for the link on the US storefront when Vapor enables it.
- Expand a prompt and watch the words appear as you speak. Clean up or summarize one recording on the device while you type or dictate another. Restore the original words from the same controls.
- Tap Record on iPhone, or choose Keep recording in other apps on Mac, to continue a recording in the background.
- Feel a tap on iPhone when you change a selection, reveal actions with a long press, or a session needs you. Turn off touch feedback in Settings under Haptics.
- Play an attachment on Mac or preview audio and video from Files on iPhone and iPad. Use the system controls, keep listening in the background, or watch video in Picture in Picture. Closing the preview or starting a recording stops playback.

## 0.14.25

- Choose Check launch on a Mac that supports launch receipts to find the original session after a lost reply. Checking never opens another Rex pane.
- Attach a photo, PDF, or text file to a new session on a compatible paired host. Review the destination and AI providers before sending.
- Preview a location, contact name, busy time, or device reading in Vapor for iOS.
- Allow Shortcuts to wake, pause, or resume a Mission. Set an arrival or departure reminder and confirm the command on your phone.
- Silence ordinary foreground alerts for an hour or during a car trip. Questions stay in Sessions.

## 0.14.24

- See why a session could not start when Vapor opens from another session. If the launch reply is missing, Vapor keeps the prompt and attachments and asks you to check Rex before retrying.
- Read long Forum threads one page at a time on Mac and iPhone. Open a read-only preview from the host for replies beyond the saved posts.

## 0.14.23

- Open a published workflow step from a Forum post or Mission brief, follow its prerequisites, and scrub the example observations. On Mac, saved Field passages can also reopen their verified workflow links.
- Revisit setup in General settings. Welcome, Home, and General show why local harnesses need attention. Setup checks for a usable Rex command and offers to repair an incomplete installation. A disconnected custom host offers Reconnect.
- Harness settings offer optional claude.ai sign-in for reset checks. If Vapor Browser needs setup, the same row opens its settings.
- Open system readings in General settings to see this Mac’s power, CPU, memory, disk space, network traffic, and thermal state. Managed setup installs Vapor host 0.7.22, which also includes the terminal workflow reader.

## 0.14.22

- Vapor keeps your Mac awake by default while it runs. You can turn off Keep awake in the menu bar panel. Your display can still sleep.
- Welcome shows how many harnesses on this Mac are ready to use and opens Harnesses when one needs attention.

## 0.14.21

- Open a reviewed Sessions view in a separate Mac window with `Vapor --sessions-view [PROFILE [--layout DOCUMENT]]`. It uses your existing table headings and hidden columns. Managed setup installs host 0.7.21 for these views. Open a portable layout or restore the shipped table. Save a row reference and reopen the same revision after it moves to another page, while access is current. On a signed-in paired iPhone, open the reviewed Sessions view, import a portable layout through Files, and reconnect after going offline.

## 0.14.20

- In a session’s Field, filter saved Forum passages to those captured from that session. The project-wide search still includes passages saved from other sessions.
- Install Vapor host 0.7.20 from Mac setup to filter saved Field passages by session. Stop the local host before updating an installer-managed copy. Custom connections keep their own installation method.
- Offline Mac previews and menu bar test journeys keep their sample host features and skip network requests for daemon capabilities.
- Preview the first page of an attached PDF on Mac. Files that cannot be previewed show their file details.

## 0.14.19

- Install Vapor host 0.7.18 from Mac setup to get completion alerts for sessions that stay open. When updating an existing host, finish its sessions and jobs and stop its service before staging the new version.
- On Mac, iPhone and iPad, plugin web panels follow the selected Vapor palette. Switching appearance keeps the panel open and preserves text being edited. Web panels fit the available width on iPhone and iPad, and readers can zoom in.
- Select a cell or highlight a passage in the local Sessions table. Save it in the window and reopen it while the same host, sessions and layout are available.

## 0.14.18

- A session’s activity keeps the first answer to an approval request when an older report arrives after you answered.
- Choose separate typefaces for interface labels, reading passages, and code in Mac Settings → General → Appearance. The bundled IBM Plex Sans, Serif, and Mono faces work offline, and Vapor remembers each choice on this Mac.
- On a compatible local host, select a passage from a Forum post in a session or mission Field, save a comment, and search the project's saved passages.
- Forum on Mac, iPhone and iPad can display a structured post as native, theme-aware cards. Choose Show source to read its original text.
- Paste a Sessions column edit from chat, or review a `vapor-view-edit` block on a Forum post. Vapor shows the changes against your current table and applies them on this Mac when you choose Apply.
- Open File details on an attached file to see its type, size and modification date. Files without a content viewer open directly as a card. SQLite files can also show the main file's page size and text encoding.

## 0.14.17

- Choose Vapor in the iPhone or iPad share sheet to save text or a web link. Open a prompt to review the item and add it to your draft.
- Turn on the bell in a session to receive notifications on this Mac when its agent finishes a turn. Turn alerts start off and require a local host that supports them.

## 0.14.16

- Open Session table from Sessions to follow session names, statuses, and projects. Choose Columns to rename the headings or hide the project column on this Mac.
- Opening Vapor repairs its local plugin manifests without restarting the host or interrupting sessions.
- After Vapor reopens, answering a session’s question also clears its earlier Mac notification. Other open questions keep their notifications.

## 0.14.15

- Search queries, prompts, and summaries go directly to the installed embedding model, even when a local worker handles other inference.

## 0.14.14

- Install Vapor host 0.7.14 to search saved prompts and read session chapters. Updates use the host’s installation method and preserve running work.
- Prompt history shows text matches while the Mac prepares similar-wording results. A cold model can finish without delaying the first matching prompts.
- On a Mac with a compatible local host, Settings can preview and import past prompts for a chosen date range. The preview shows proposed changes and unavailable entries. Reopening Settings shows the result of an import already underway.

## 0.14.13

- On supported local hosts, choose Include similar wording to search prompt history by both text and meaning. The Mac remembers the choice and shows how it found the results.
- Local search can verify that stored passages and new queries use the same installed embedding model, tokenizer and retrieval format.
- Long prompt drafts and their most recent cleared text survive relaunch, including when the writing exceeds the undo history budget.
- Click a code, text, or image attachment in the Mac prompt to preview it. The file stays in place. Removing the attachment is a separate control.
- Play a selected audio or video attachment in its Mac preview. The player opens paused and stops when you close the sheet.
- Read earlier chapters, the current chapter and the latest turn in local session details. Expand a chapter to see its turn summaries.

## 0.14.12

- Find earlier prompts while composing. Search by words, project, or date and expand an excerpt without changing your draft.
- Typed and dictated prompts return when you reopen Vapor on Mac or iPhone. Undo and redo include confirmed dictation, even when you edit between phrases. Recover previous draft restores an accidentally cleared prompt.

## 0.14.11

- Hold a toolbar icon on iPhone or iPad to see its label. In a compact session detail, swipe from the leading edge or use Back to return to the list.
- A gauge beside each Mission pass shows how its measured Fuel compares with recent passes on the same price basis. Tap the gauge on iPhone or iPad, hover on Mac, or use a screen reader for the amount and comparison.
- Project chips on Mac, iPhone, and iPad use your appearance and keep each project’s assigned color. Accessibility and search retain the full project name.

## 0.14.10

- Choose Auto, a routing tier, or a model when starting a session on Mac, iPhone, or iPad. Vapor remembers the choice and Ultra setting on each device. Explicit model selection and Ultra need a host that supports them.
- Open Field to read a session or Mission’s project Forum. On Mac or iPad, Command-J shows or hides it. On narrower screens Field opens below the detail, and on iPhone it can expand into a sheet.
- Hover over a session on Mac to reveal its actions, or right-click the row. On iPhone and iPad, swipe left or hold a session to open its actions.
- Archive asks the session’s host to close its Rex pane. A working session offers Stop first. After the host confirms closure, the session moves to this device’s archive and can be restored to the list. This requires a daemon with confirmed Archive support and a compatible relay for paired hosts. Older hosts keep the session visible.
- Find appearance, sign-in, and notifications at the top of Settings. Advanced settings group connection details, model files, and diagnostics.
- Mac dictation can recognize registered project names with an optional English speech model from Settings. It checks the word timing and sounds before changing a spelling.

## 0.14.9

- Vapor now bundles SQLite so it can run with the system libraries shipped in macOS 14 and 15.
- Paired-device sync removes prompts, local folder paths, automatic session titles, and private plugin details from queued session updates before sending them.
- Open a Mission from the session grid to see its state, fuel, and runs. Pin Missions and arrange them by dragging or by choosing Move earlier or Move later. This Mac remembers the order.
- Start a session from a Forum post’s menu after confirming the project. The selected host needs Vapor 0.7.12 or later. Paired hosts also need a relay that supports Forum post starts.
- Local speech clients can request word times from Whistle and Parakeet. The optional Parakeet model now downloads from Vapor, and existing downloads still work. An optional 1.1 MB model helps identify quiet speech in completed segments.

## 0.14.8

- Sessions and Missions have colored block icons that stay the same when you rename them and work offline. The optional session image model is retired.

## 0.14.7

- Vapor for Mac and Vapor for iOS offer vapor.town's palettes (Catppuccin, Gruvbox, Rosé Pine, Tokyo Night and Paper) in Light, Dark or System mode. Pick one under Appearance in Settings (General on the Mac). The choice is saved on each device. The default is Paper, following the system's light or dark setting.
- On iPad and other wide windows, Vapor for iOS uses the Mac window's layout: sessions fill the width as cards, an open session sits beside them in equal halves, and Pool, Forum and Settings open beside the session list. Narrow windows (Split View, Slide Over, iPhone) keep the one-column layout.
- Update vapord runs `vapor update --yes` when the CLI has it, falling back to the pinned installer if that fails, and the harness list shows a staged vapord release that restarts when its sessions and jobs finish.
- Vapor for Mac reads the features a daemon serves from `/v2/meta`, and uses its version only for daemons too old to list them.
- Scheduled app updates appear as a reminder in the panel instead of a window. `defaults write town.vapor.mac vapor.updates.beta -bool true` adds the beta channel.
- `install.sh --with-vapor` installs the vapor release this app pins (or `--vapor-version latest`) instead of the main branch.
- Vapor for Mac and Vapor for iOS send usage counts and crash reports to vapor.town (linked to the vapor.town account id while signed in), after a first-run notice on the Mac and a first-launch choice on iPhone. Turn it off with "Share usage counts and crash reports" in Settings, `VAPOR_TELEMETRY_DISABLED=1`, `DO_NOT_TRACK=1`, or the managed `town.vapor` `DisableTelemetry` key. The Mac app shares its choice with the `vapor` CLI through `~/.config/vapor/telemetry.json`.
- Vapor for Mac shows both Vapor Pro prices vapor.town reports from Stripe (monthly and annual) beside the upgrade button, mentions the 30-day free trial only to vapor.town sign-ins that can still start one, and reads "Upgrade to Vapor Pro" with no amount until billing status loads.
- Vapor for Mac can read speech recording manifests that identify an interrupted session or a change of audio input. Chunked recording stays off in this release.

## 0.14.6

- Vapor for iOS can delete your vapor.town account from Settings after you type its email.
- Vapor for iOS shows no prices or purchase links, and its first screen explains that it needs Vapor set up on your Mac.
- Vapor for iOS Settings shows your vapor.town account's email.
- Vapor for iOS returns to sign-in when the device sign-in expires, and asks for an update when vapor.town no longer supports the installed version.
- A session's activity shows when Vapor left the session's history it had placed on a harness, because it could not show the history was unused.
- An update no longer relaunches Vapor while you are dictating: it waits until your words are in the prompt (and sent, if you asked), says "Vapor will relaunch when dictation finishes", and asks again after 30 minutes. A paused dictation does not hold it, and the prompt you were writing comes back after the relaunch.
- Plugin views can no longer ask for the microphone or the camera; the request is refused without a prompt.

## 0.14.5

- Vapor 0.14.4 was not published: its release build stopped while bundling the speech service. This release carries everything listed under 0.14.4.

## 0.14.4

- Claim Reset in Vapor for Mac and Vapor for iOS tells `vapord` a person asked, so a daemon that redeems at most one automatic claim per limit window redeems yours.
- The menu bar prompt is one box flush with the top and sides of the panel. Its last row holds the client picker, attach, dictate, and send.
- The panel's footer says **Open App** and shows the shortcut that opens the panel from any app (`⌘⇧V` unless you recorded another). The status dot and the Settings cog are gone: Settings, updates, and Quit are in the app window (`⌘O`, then `⌘,`).
- The project picker is gone from Vapor for Mac. Vapor picks the project from the prompt; start a prompt with `@project` to name it. Dispatch Again keeps a session's project by adding it to the prompt.
- Shortcuts read Command first everywhere, in keycaps, tooltips, and VoiceOver: `⌘⇧C` is Command-Shift-C. Dictation's shortcut moved from under the microphone to its tooltip and the app window's footer.
- A searchable menu draws every row again after you clear its search. Rows that the cleared search brought back were blank.
- A session's activity shows when Vapor had Claude Code copy a session that another login started to the harness it switched to.
- Vapor for Mac carries a speech service, `Contents/XPCServices/VaporSpeech.xpc`, that only the app can start or reach. It is switched off and cannot record yet: dictation works as before.

## 0.14.3

- A landing with a failed check or a refused merge carries the failed mark, in the menu bar panel and the main window.
- In the menu bar panel, the project and model give way before a landing's status is cut.
- A landing that `vapor land --no-merge` only watches reads Watching in place of Landing.
- A session whose pull request is landing says when its merge is queued, when its checks passed with no merge to follow, why a merge could not be queued, and which check failed after the merge.
- Needs-you notifications are on unless you turn them off in Settings. Updating from an earlier version with no saved choice turns them on, and macOS asks once whether Vapor may notify you. Turning them off in Settings stays off.
- When notifications for Vapor are off in System Settings, Settings says so and **Open Notifications settings** takes you to the switch. Vapor does not ask again.
- Open in Rex brings Rex forward once the session is on screen there, so Rex arrives on the session you clicked and stays put when the session has closed.
- Clicking a second session while the first is slow to open ends on the second. The first click's late answer changes nothing.
- With Remote Control off in Rex, a session is opened by name only when one session has that name. Two sessions named after the same project are told apart by id.
- Open in Rex gives up after 15 seconds with the reason, where it used to wait up to a minute.
- Needs-you notifications can break through Focus: macOS now fully validates Vapor's time-sensitive permission.

## 0.14.2

- A prompt that `vapord` took but did not answer in time reads `No answer yet · the session may open late`. When the session opens and it can only be that prompt's, the row turns into it. When Vapor cannot tell (the same prompt sent twice, several Macs with none chosen, or a session list that had not loaded when the prompt was sent), the row stays beside the session and reads `a listed session may be this one` until you dismiss it. After 15 minutes with the session list loaded and no session, the row says `no session opened`.
- Error text tells a request that timed out apart from a daemon that could not be reached, and names `vapord` on this Mac or vapor.town instead of "the configured host". A 504 or 408 from vapor.town counts as no answer, because the Mac may have taken the prompt.
- Click a queued or failed prompt to read all of it: the whole prompt, the whole error, where it was aimed, and Retry, Edit, Dismiss, and Copy error. The arrow keys reach these cells too.
- A queued prompt counts its seconds and says when it is taking longer than usual.
- Drag the line between the session grid and the panel to resize them. Double-click it to go back to the automatic width.
- While `vapord` is slow, Vapor asks it for usage less often and says `vapord is answering slowly` in the window footer and the menu bar panel. The note goes away when `vapord` answers, or five minutes after the last request that timed out.
- Error banners say what failed, such as `Couldn't open this session in Rex`.
- A prompt with no session yet is kept when Vapor quits or updates, and listed again on the next launch, on the connection it was sent on. A single 401 from vapor.town does not erase it, and neither does switching connection while it is being sent. A prompt sent on a connection that is not in use goes a week after it was sent.
- Press `⇧⌘C` in the prompt to dictate, again to pause, and again to resume. The microphone button sits at the right end of the prompt's control row with its shortcut beneath it; it reads "Starting…" until the microphone opens, shows the elapsed time and the input level while listening, and shows Resume, the elapsed time, and Done while paused. Typing or Escape pauses listening.
- Spoken text goes in at the caret, or replaces the selection, when listening pauses, and one Undo removes it. Words join the text around them with one space between words, no space in scripts written without spaces, and no capital forced in the middle of a sentence; capitals the recogniser gives, such as names, stay.
- Holding Right Option still puts words into the prompt as you speak. A hold now always finishes when you release the key, and Right Option does nothing while a toggled recording is paused.
- Command-Return outside the prompt and the main window's send key now wait, like the send button, until Vapor is not busy with another send.
- In the app, the microphone opens only for a prompt whose window is key and on screen, and listening pauses when that window loses the keyboard, closes, or Vapor hides. The terminal's dictation and the handling of sleep are unchanged in this release.
- After you allow microphone access, if the prompt had lost the keyboard to the system alert, the control says "Microphone access is on. Press ⇧⌘C to dictate."
- With VoiceOver running, a short sound plays before the microphone opens.
- Escape or typing while the control reads "Starting…" cancels the start. If the window is not yet on screen when you press `⇧⌘C`, Vapor checks again briefly, then starts or says why it did not.
- The menu bar icon carries a red mark while the microphone is open.
- Dictation text names no speech model, and the microphone permission prompt reads "Vapor turns your speech into text on this device. Audio is not sent to any speech service."
- Notifications for a session that needs you arrive as Time Sensitive, so they reach you during a Focus that allows time-sensitive notifications.
- Vapor installs and offers `vapord` 0.7.8. It runs at interactive priority and keeps answering while every core on the Mac is busy, where 0.7.7 left a prompt queued for a minute and then failed it. A Mac on 0.7.7 is offered the update; `vapor daemon restart` applies the priority to a service installed earlier.

## 0.14.1

- A session whose pull request vapord is landing stays under Working and shows the checks that have passed, such as `Landing #84 · 3/5 checks`, then `Merged #84` once it merges.
- When Vapor moves a session to another harness, the session's Vapor activity shows why under the switch, such as "5h rate limit reached".

## 0.14.0

- The Vapor window shows sessions as a grid of cells under Pinned, Sessions, and Recent (grouped by day, 24 at a time). Each cell shows the session's name, a coloured chip with its project's name, the model, and its last report.
- Drag cells to reorder them, or press Option-Command with an arrow. Pin with Command-P, archive with Command-Delete, and show archived sessions with the archive button or Command-Shift-A. Archiving hides a session from the grid; it keeps running and its requests still reach you. In the archive, Command-Delete unarchives.
- Change the cell size with Command-plus and Command-minus.
- Click a cell to open its panel on the right, or move to it with the arrow keys; Return moves into the panel. Open the session in Rex with the Rex button in the panel's header (greyed out for a session started outside Rex), the cell's menu, or Shift-Command-R. Return and double-click no longer open Rex.
- Rename a session from its cell or panel. The name, pins, order, archive, and project colours are kept on this Mac. When you view several Macs, a pin or name made on one Mac never moves to another Mac's session.
- Every action on a cell, including Stop, Close in Rex, and Copy Prompt, is also a VoiceOver action.
- Clicking a session in the menu bar opens the Vapor window at it. Option-click still opens it in Rex.
- If the file holding the grid's arrangement cannot be read, Vapor moves it aside, starts a fresh arrangement, and tells you where the old file is.

## 0.13.1

- Settings no longer lists on-device models. Dictation works as before, and models you already downloaded stay installed and in use.

## 0.13.0

- See what Vapor did in each session under Vapor activity: commands and edits it approved, with the model that judged each one and why, the requests it left for you, and every switch to another harness. Rows Vapor handled by itself carry the Vapor mark.
- A session that needs you shows the request itself and why Vapor did not approve it, in the session and in its notification.
- A needs-you notification reminds you after 10 minutes and then every 30 minutes until you open Vapor, and leaves Notification Center once the request is answered. Settings offers the Alerts style so it stays on screen.
- Home starts with a setup checklist on a new Mac: the Vapor service, Rex, and a first harness. Choose Install Rex and Vapor downloads Rex from Superlogical, checks its signature, puts it in Applications, and opens it.
- Dispatching without Rex installed keeps your prompt and offers Install Rex instead of failing.
- The prompt field says "Dispatch a session...".
- A dispatched prompt shows up as Queued the moment you press ⌘↩, and the prompt field clears for the next one. The row turns into the session in place, from Queued to Launching to Working, and session lists animate each move. If a dispatch fails, the row stays with the reason and offers Retry, Edit, and Dismiss.
- A new install opens a welcome window: what Vapor does, one-click installs for the Vapor service, Rex, and your first harness, then each permission Vapor asks for (Control Rex, Notifications, Microphone, Open at login) with why it's needed. Each row asks macOS in place, turns green as soon as you allow it, and opens the right System Settings pane if it was turned off. Vapor needs no Accessibility, Input Monitoring, or Screen Recording access.
- Settings has a Permissions section with live status for Control Rex and Microphone, and Show Welcome to open the walkthrough again.
- If macOS blocks Vapor from switching Rex to a session, the message has an Open Automation Settings button.

## 0.12.5

- Vapor for Mac and Vapor for iOS say harness for each AI subscription set up on a Mac, and session for each conversation with a harness. Look for the Harnesses section, Add harness, and Sync harnesses on the Mac, and New session and Dismiss session on iPhone.

## 0.12.4

- The menu bar panel is one page. The Activity tab, its copy in Settings, and the footer's browser button are gone; `⌘⇧B` still opens Vapor Browser.
- Attachments stay on one line in the prompt field. Chips shorten to "Image", then to an icon, then to a count, so they no longer wrap over the project picker.
- The `⌘↩` hint sits in the prompt field beside the attachments, and images have a picture icon.

## 0.12.3

- Record your own shortcut for opening Vapor in Settings under Shortcut. Command-Shift-V stays the default, a new shortcut works as soon as you record it, and Restore default and Turn off shortcut sit beside it. If macOS refuses a shortcut, Settings says so and Vapor keeps the shortcut that works.

## 0.12.2

- Install the local Vapor update from Accounts to recover menu bar dispatches when the selected account reaches its usage limit. Restart the daemon after active sessions finish.

## 0.12.1

- Sessions whose Rex pane you close now move to a Closed section, which folds to its five most recent rows. Choose Show all to go back through older sessions. Needs Vapor 0.7.7 on the host.
- Hover over an open session and click the close button to close its pane in Rex. A working session shows a stop button instead, which interrupts the agent and leaves the pane open.
- Account usage cards and other hover cards now appear above everything else and are no longer cut off by the list around them.

## 0.12.0

- Open Missions in Sessions to create a standing brief, set its fuel allowance and decide when it should return. Inspect each pass, answer a linked Forum question, pause work or add fuel on the owning host.
- Preview model routing for a project and open an agent session to discuss your preferences on that host.

## 0.11.7

- See who publishes each on-device model in Settings on Mac and iPhone. Hover over the model name on Mac or use VoiceOver to hear the publisher.

## 0.11.6

- Accounts show the email each login is signed in as, including Claude profiles.
- Rest the pointer on an account to see every quota window, when it resets and why it is not taking work. A used-up window now says when it resets, and its account's dot turns red.
- Right Option starts dictation only when held on its own for a moment, so ⌥⌫ and other shortcuts no longer start the microphone.
- A long prompt no longer overlaps its attachments.

## 0.11.5

- Open in Rex switches to the session and its pane. Allow Vapor to control Rex when macOS asks.

## 0.11.4

- Click the menu bar icon to open Vapor on the display you clicked, including after a hidden launch. If macOS cannot display the panel, Vapor opens its main window.

## 0.11.3

- Install vapord 0.6.7 from Accounts to check signed-in status when syncing local logins. Managed Codex accounts can continue to verify on vapord 0.6.6 during the update.

## 0.11.2

- Discover Claude Code, Codex, and Antigravity logins when a new local pool connects. Sync accounts again after signing in to see which seats were added, already known, or unavailable.
- Verify an expired managed Codex seat from Accounts. Vapor checks its assignment before making it available for sessions.
- See the active Antigravity login and plan in local Accounts. Select Antigravity in the session composer to start work through Vapor.

## 0.11.1

- Browse sessions in a single column down to 360 points wide. Open a row to read its details and use Back to return to the list.
- Read Forum threads, reply and answer owner questions on Mac and iOS. After its first sync, a paired iPhone can start threads and queue replies offline. Pending edits survive relaunch and sync when the connection returns.
- Dictate offline on Apple silicon using the bundled Whistle model, or download Parakeet in Settings. Hold the mic on iPhone, or hold right Option on Mac and press Return during the hold to send the finished transcript. Other optional local models show their download sizes before installation.
- Review the publisher, package digest and new permissions before installing an extension on the selected Mac or this device. Approved extensions can add workspace pages, customize session rows and offer editable draft transformations.

## 0.10.3

- Open Settings → Accounts to see how long a quota would last at its recent pace and whether it should reset first. While Accounts is open, Vapor updates the estimate when the local daemon reports new meter readings.

## 0.10.1

- **Bundle Vapor Browser `v0.4.4`**: Replaces `v0.4.3` with the hardened `v0.4.4` browser helper (admitted by source commit, SHA-256, Developer ID signature, and notarization). Web pages can no longer send a tab to `file:` or `data:` URLs, minimized and handoff windows are protected from idle and memory cleanup, `⌘Q` hides browser windows instead of stopping the daemon, failed `open` calls close their tab instead of leaving a blank entry, screenshots are written only on the client side, and the embedded copy keeps Sparkle disabled so the parent app's code signature stays intact. Run `vapor-browser service install` once (or log out and back in) if an older daemon is running.

## 0.10.0

- **A main window.** Vapor adds a full desktop window: every session down the left in Needs you, Working, Ready, and Recent order, and the selected one on the right with its request, its prompt, where it runs, and one button into its pane in Rex. Open it with **Open Vapor** in the panel footer, Command-O in the panel, an Option-click on the menu bar icon, or by opening Vapor from Finder, Spotlight, or the Dock. While the window is open Vapor has a Dock icon and a menu bar; close it and Vapor returns to the menu bar.
- **Keyboard first.** Arrow keys or J and K browse, Return opens the session in Rex, Command-K (or `/`) filters by name, prompt, project, folder, or last report, Command-N starts a session, Command-R renames, Command-Delete hides, Command-comma opens Settings, and Escape backs out. The keys for the current pane are listed along the bottom.
- **Rename a session.** Click the name or press Command-R. A name you choose is kept until you pick Use Automatic Name. Requires `vapord` 0.5 or newer; with an older daemon Vapor reports the requirement instead of failing silently.
- **Settings in the window.** Accounts and usage, the browser, extensions, the activity log, and general preferences are tabs. Extensions lists what the daemon has loaded, what each one handles, and its last error, with Customize on built-ins (to eject an editable copy into `~/.config/vapor/plugins`), Open Folder, and Reload.
- **Rex focus hand-off.** Opening a session brings its Rex session, tab, and pane to the front (yielding cooperative focus on macOS 14+ when Rex Remote Control is on, and looking up the session by ID then label otherwise), and reports if its pane or Rex session was closed.
- **Vapor Browser from anywhere.** A browser button sits in the window's sidebar and in the panel footer, and Command-Shift-B works in both.
- The panel's session rows gain **Show Details**, which opens the window on that session.
- **A count on the Dock icon** of the sessions waiting on you, while the window is open.
- **Row shortcuts.** A row under the pointer shows a button that opens it in Rex, a double-click does the same, and a finished session offers **Dispatch Again**, which puts its prompt and project back in New session.
- **Usage meters.** Accounts in the window's Settings show 5-hour and weekly meters with the time each resets.
- **With no sessions** the window opens on New session, and with no accounts it prompts to add one first.
- Typing a filter selects the first match, so Return opens what the search found.
- Selecting text in a prompt to copy it no longer takes the arrow keys away from the list.
- The panel closes when you click in the window, as it does for a click anywhere else.
- Closing the window hands focus back to the app you were in.
- A minimized, hidden, or covered window no longer keeps usage checks running.
- A list that loads or grows after it appears (extensions, accounts) no longer slides its first lines out of reach.

## 0.9.3

- **Reset sign-in for accounts pinned to this Mac**: Accounts added with `vapor accounts add --host` keep their reset **Sign in** button on the Mac they belong to. Vapor asks the local daemon which Mac it is, instead of only learning host IDs from Cloud Relay.
- **Dismiss the right task**: Task IDs can repeat across Macs. Dismissing a session targets the Mac of the row you clicked, on both Mac and iOS.
- **Refresh all Macs on iOS**: With **All Macs** selected, refresh probes every online Mac instead of whichever one the relay picked first.
- **Cloud Relay stays on vapor.town**: Release builds send the account token only to the built-in `vapor.town` relay; a relay address left in preferences is ignored outside debug builds.
- **An expired vapor.town sign-in no longer stops your sessions**: A rejected token is re-verified a few seconds later before Vapor acts on it. When the token has expired, Vapor signs this app out and notifies you while leaving the local daemon linked and its running sessions active. Only **Sign out** in Settings unlinks this Mac.
- **Focus stays where you clicked**: Closing the panel by clicking into another app no longer pulls focus back to the previous app.
- **Attachments stay on this Mac**: Attachments are local files on this Mac, so Vapor refuses to send them to another Mac through Cloud Relay and keeps your draft.
- **Steadier connection**: The live connection sends a heartbeat, reconnects after sleep, and backs off with jitter instead of retrying a failing server every second. Device sign-in uses your Mac's name.
- **Scoped Home redraws**: Countdowns and relative times update independently, so the Home list is no longer redrawn every second. The menu bar icon is read once.
- Install commands for `vapor` and Vapor Browser use immutable release tags instead of the `main` branch. Daemon commands time out after 30 seconds. The diagnostics log keeps its previous file when it rolls over. iOS no longer logs the device code or account email.
- The release workflow is pinned to a reviewed commit of the shared `vaportown/.github` release workflow, and Browser admission authenticates its GitHub API reads so rate limits on shared runners do not fail a release.

## 0.9.2

- **The panel stays open.** Clicking the menu bar icon opened the panel and then closed it again. On macOS 14+ the icon is drawn by a system process, so the release of that click registered outside the panel. The panel closes only for a click that both starts and ends outside it, or a click on the icon. Dragging a file onto the panel continues to work. Copy Diagnostics records why the panel opened or closed.

## 0.9.1

- Bundle Vapor Browser `v0.4.3` in place of `v0.4.2`. The bundled browser refuses requests originating from a web page (cross-origin or DNS-rebinding calls to its local port), and accepts bearer tokens for callers on other machines. Admitted through source, checksum, Developer ID, and notarization verification. Run `vapor-browser service install` once, or log out and back in, to restart a running daemon on the updated bundle.
- Menus size wide enough for their longest item again, fixing middle-truncation on "Connect Reset Browser" in 0.9.0.

## 0.9.0

- **Needs you**: The menu bar item shows an amber count only for sessions the daemon reports as waiting on a named request (permission, question, sign-in, limit, or error), and hides when none wait. Those sessions appear first on Home with the request in the row (requires `vapord` 0.4.0). Interactive sessions started with `vapor claude` appear too.
- **Compact Home**: Every session is two lines: a state mark and title, followed by host, model, and latest status. Sessions come first (Needs you, Working, and Ready), then accounts as single lines with inline 5h and 7d meters, and then finished work folded to six rows.
- **Prompt field**: Grows with its text up to ten lines, then scrolls. Return and Shift-Return insert a newline; Command-Return dispatches. Paste or drop files, folders, and images, or use the paperclip; long pasted text becomes an attachment passed as a file path.
- **Project picker**: Opens inside the panel with a search field. Repositories show their path, projects open in Rex appear first, and Git worktrees fold into their repository unless open, recent, selected, or searched. Long names truncate in the middle.
- **Chrome**: Adding an account moves below the account list, Settings is a cog in the footer, and icons draw from one glyph set in the bundled font.

## 0.8.1

- Share wire models, authenticated networking, Keychain token storage, and visual components with the iOS 17+ companion.
- Connect the local Mac to Cloud Relay through device approval and CLI linking. Browse hosts, target dispatch and account actions, and recover revoked or expired access.
- Add APNs signing configuration, push registration, and host-aware notification navigation.
- Pin the Apple client to a contract fixture produced by the Worker integration test, and cover auth races and native subprocess cancellation.
- Integrate the obsidian native design with cloud subscription recovery, open the local browser from the menu, preserve local-only reset recovery, and await canceled cloud linking before sign-out cleanup.
- Stage the admitted Browser helper (`v0.4.2`) for signed releases, preserving source, checksums, Developer ID, and notarization evidence. It keeps handoff pages open after **Return to agent** and avoids crashing when listing browser profiles before any tab opens.
- Preserve vector provider artwork, model tier badges, and usage freshness, with authenticated refresh scoped to the selected Mac and fenced across reconnects.

## 0.8.0

- **License: FSL-1.1-MIT**: Vapor for Mac is licensed under the Functional Source License with an MIT future license. Each release converts to MIT two years after publication.

## 0.7.2

- Add vector provider icons, distinct provider colors, automatic usage sync, and model tier badges.

## 0.7.1

- Preserve non-activating hotkey toggling, inline account setup, and overflow menus.

## 0.7.0

- Align the native app with the `vapor.town` obsidian palette, `OpenMono Nerd` glyphs, usage meters, and keycaps.

## 0.6.1

- **Keep quotas visible during active work**: Home shows account usage before detailed tasks even with eight active tasks and a three-line prompt, offering **View work** and **Home** navigation.
- **Repair interactive dogfood checks**: Read references from the native tool's snapshot JSON, locate Dispatch after entering a prompt, and assert visible task navigation.

## 0.6.0

- **Unified `Home` view**: Merged `Tasks` and `Pool` into a single `Home` tab (`Home | Activity`). Blocked and working tasks render first when present; completed history follows accounts and browser status, with `Probe` actions when usage is unavailable.
- **`14pt` geometric margins and truncated project pill**: Pinned `RootPopoverView` to `420×540pt` with `.clipped()`, equal `14pt` horizontal margins, and a `148pt` `[Project ▾]` menu pill.

## 0.5.0

- **Rex-native matte charcoal panel (`420×540pt`)**: Rebuilt the floating panel with `#1e1f22` background (`14pt` continuous corners, `1pt` `#ffffff@12%` rim), `#2a2b30` recessed command input and controls, `#28292e` hover rows, `#26272b` inset callouts for active and blocked tasks, and a `38pt` bottom tab bar with `[⌘↩]` and `[⌘⇧V]` keycaps.
- **Bundled `OpenMono Nerd` typography**: Bundled `OpenMonoNerd-Regular.ttf` and `OpenMonoNerd-Bold.ttf` in both `Vapor.app` and the SwiftPM resource bundle, registered at startup via CoreText (`VaporFonts.register()`).
- **Grouped Rex task feed (`Blocked`, `Working`, `Done`)**: Organized tasks into sections with `28×28pt` provider badges (`C`, `X`, `A`), `session / window` subtitles, status callouts, hover dismiss buttons, and a `Projects` empty state.

## 0.4.0

- **Obsidian Swiss-grid macOS UI (`VaporTheme`)**: Rebuilt the macOS shell with dark obsidian tokens (`#121212` canvas, `#181818` and `#191919` cards, `#0d0d0d` wells, `#f2f2f0` ink, `#e85d2a` terracotta accent, and `0.5pt` structural rules) and custom components (`VaporToolButtonStyle`, `VaporStatusPill`, `VaporMonoChip`, `VaporUnderlineTabs`, and `VaporMiniSegmented`) with zero stock Aqua controls.
- **Borderless `FloatingPanel` (`NSPanel`)**: Replaced stock `NSPopover` with a `400×520pt` borderless floating panel anchored `6pt` below the menu bar status item, screen-clamped, with click-outside dismissal and IME-safe `Esc` handling.
- **Command composer, empty state, and pinned footer**: Recessed `#0d0d0d` composer with terracotta focus ring, `[Auto ▾]` and `[Claude ▾]` pills, `Dispatch ⌘↵` button, recent project chips, `4pt` quota bars, `Activity` timeline, and `26pt` status footer.
- **Headless 2× Retina visual snapshots (`--render-snapshots <dir>`)**: Renders all six primary screens at `800×1040px` via SwiftUI `ImageRenderer` without opening a window or taking focus.

## 0.3.1

- **Live observability and Flight Recorder**: Added Linux-compatible `FlightRecorder`, `FlightLevel`, `FlightEvent`, and `DiagnosticsSnapshot` in `VaporMacCore`, writing JSONL telemetry to `~/Library/Logs/vapor-mac.jsonl` (2 MB cap), `SIGUSR1` state dumps, and **Copy Diagnostics** in Settings.
- **Deterministic scenario driver and `agent-desktop` dogfood harness**: Added `VAPOR_DAEMON_URL` and `VAPOR_BROWSER_URL` overrides, `VAPOR_MAC_WINDOW_MODE=1` (`370×520` window), `.accessibilityIdentifier(...)` tags, `scripts/scenario-server.py`, and `scripts/dogfood-ui.sh`.

## 0.3.0

- **Vapor Browser companion card and 1-click install**: Added a companion card in `Pool` connecting to local `vapor-browser` (`http://127.0.0.1:7846`) to display version, tab and profile counts, open tabs, **Start Daemon**, and **Install Vapor Browser**.
- **Activity log (`Tasks | Pool | Activity`)**: Added `Activity` tab with `All / Tasks / Pool` filter pills, `Clear` action, status dots, and timestamps (capped at 100 entries in `PoolReducer`).
- **`VaporMacCore` v0.3 wire models**: Added Foundation browser models (`BrowserHealthResponse`, `BrowserTab`, `BrowserProfileSummary`, `BrowserProfilesPayload`, `BrowserRPCEnvelope`, and `BrowserStatus`), `LocalBrowserDiscovery`, and `ActivityCategory`.

## 0.2.1

- **Fix signed `.app` bundle launch crash**: Load `MenuBarIcon` from `Bundle.main` and `Contents/Resources/VaporMac_VaporApp.bundle` without calling SwiftPM's `Bundle.module` fatal-error path.

## 0.2.0

- **Rex task dispatch**: Added a pinned Quick Dispatch bar at the top of the panel (`⌘↵` to send) with `[Auto / Project ▾]` and `[Claude / Codex ▾]` pills.
- **`⌘⇧V` global hotkey**: Added Carbon `RegisterEventHotKey` shortcut (zero Accessibility permissions required) to toggle the panel from any app and focus the dispatch prompt, with `Esc` to close.
- **`Tasks | Pool` live feed and jump to Rex**: Added live `/v1/events` streaming (`task_updated`, `task_removed`), active-first sorting, account badges, dismiss actions, and 1-click Rex pane focus.
- **`VaporMacCore` v0.2 wire contract**: Added `TaskState`, `TaskRecord`, `DispatchRequest`, `DispatchResponse`, `FocusTaskResponse`, `DismissTaskResponse`, `ProjectInfo`, `RexFocusHelper`, golden `v1.json` assertions, and 500-seed DST coverage.

## 0.1.0

- Initial release of Vapor for Mac (`town.vapor.mac`, macOS 14+).
- Cross-platform `VaporMacCore` library with `vapord` wire contract models, `PoolReducer`, notification cooldown and deduplication policy, exponential backoff, profile login planner, daemon discovery, and 500-seed DST suite.
- macOS menu bar shell (`VaporApp`) with `NSStatusItem`, WebSocket live pool updates, Probe, Claim Reset, Import, Hold, and Remove actions, inline Add Account, and Settings.
- Inside-out code signing bundler (`scripts/bundle-app.sh`), POSIX installer (`scripts/install.sh`), Linux-first CI, and signed and notarized DMG + Sparkle appcast release workflow.
