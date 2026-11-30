# Switchboard

A Mac app that tells you which coding agents are waiting on you: Claude Code (including chats in the Claude desktop app, across every profile), Codex (CLI and desktop app), and other agents that support hooks. It lives as a thin strip on the edge of your screen, and on your iPhone.

<!-- DEMO VIDEO: drag the 1–3 minute video into this README on github.com (Edit → drop the file here); GitHub turns it into a player. -->

## Why it exists

I run eight or more AI coding agents at once, across two Claude accounts and Codex. Each one stops when it needs an answer, a permission, or a review, and then it just sits there. The apps only tell you about the chat you're looking at, so the real bottleneck stopped being the agents and became me noticing them.

Switchboard watches every agent through the hooks they already support and answers one question at a glance: **who is waiting on me, and for what?** It's built for one person's workflow (mine), and it's the app I use all day.

What makes it more than a status light:

- **It knows the difference between "done" and "waiting on CI".** An agent that ends its turn while a CI watch, a subagent or another chat is still running isn't finished; Switchboard reads its session log and shows it as working, with what it's waiting on, instead of pinging you early.
- **Finished work stays until you've seen it**, even overnight, and Claude chats you haven't opened are picked up from the Claude app's own chat lists even when Switchboard missed them.
- **One chat, two Claude accounts.** It can move a chat between Claude profiles (each signed in to its own account) with the whole conversation, which is handy when one account hits its usage limit.
- **It follows you to your phone** through your own private iCloud database: the same list, push notifications while you're away from the Mac, and a Live Activity on the Lock Screen, with no server and nothing to turn on.

Built by **Luke Fairbanks** · [LinkedIn](https://www.linkedin.com/in/luke-fairbanks/) · Time spent on each feature: [TIMELOG.md](TIMELOG.md)

## Features


- **Edge tab**: a dark tab flush to the edge of every display, with one tally mark per active agent: warm and longer when it needs you, solid when it finished, breathing while it works. It dims when nothing needs you and nudges out when something new does.
- **Panel on hover**: the tab grows into light frosted glass. Agents that need you or finished are at the top with how long they've waited; then "Working" (with what each is doing right now) and "Marked unread". Click a chat to jump straight to it: the exact chat in the right Claude app or the exact Codex thread, on whichever desktop it's on. ✓ marks finished work as seen; finished Claude chats also clear on their own once you open them in the app. Drag anywhere on the panel to slide it along the edge.
- **Notes and snooze, on any chat**: hover a row for the pencil ("waiting on Haley's docs") and the moon (1 hour, 3 hours, this evening, tomorrow, next week). A snoozed chat comes back with a nudge and a notification, or sooner if it needs you or finishes. On quiet rows the note replaces the subtitle; on live ones a note icon sits beside the question or activity.
- **Finished vs. waiting on something**: a Claude chat whose turn ends while work it started is still running (a CI watch, "merge once green", a test run, a background subagent or workflow, another chat it handed work to, a check-in it scheduled) isn't finished yet. It stays under "Working" with an hourglass and "Waiting on: Merge PR 9176 once CI is green", without a notification; it picks up by itself when that ends, and you hear from it when it stops with nothing left to wait for. Dev servers, databases and log tails it leaves running don't count. A job that goes quiet past its expected time (an hour, or longer for a long `sleep`, subagents and workflows) stops counting, so a stuck one can't hide a finished chat for long.
- **Finished work stays until you've seen it**: a chat that finished (green check, green mark on the closed tab) stays on the strip until you open it in its app or mark it seen, overnight and even after the app ends its process. A chat whose process ends mid-turn stays too, as "Stopped before it finished". Chats you've seen leave when their process ends or after 4 quiet hours.
- **Unseen Claude chats**: Claude chats from the last day with activity you haven't opened show up as finished even if Switchboard never heard about them (say it wasn't running); of a scheduled task's runs, only the newest. They leave once you open them. Off with ⋯ → "Show Claude chats you haven't opened".
- **Pins**: pin a chat (hover → pin, P, or Pin in the Inbox or on the phone) to keep it in its own Pinned card at the top of the strip, whatever its state. A pin is for that chat in that Claude app, and follows it when the app carries it on in a new session. Pins live in `~/.switchboard/pins.json`.
- **Marked unread**: chats you mark unread in the Claude app show up here (only while the panel is open).
- **One chat, two Claude accounts**: with two Claude profiles (say Claude and Claude Micro, each signed in to its own account), hover a Claude chat for the swap arrows, or press C: the chat opens in the other app and carries on there on that account, with the whole conversation. For a quiet chat that isn't on the strip, the settings menu (`⋯` on the panel) has "Continue a chat in Claude Micro ▸" with the latest chats from your other profile, one click each; "All chats…" there opens the Inbox's **Chats** tab, which lists every chat in every Claude profile with a search box, "Open" and "Continue in…". Handy when one account hits its usage limit. If that app is open but hasn't loaded the chat yet, it restarts first (and asks if it has chats in progress). To have every chat listed in both apps instead, turn on "Share chats between Claude profiles" in settings (off by default); "Remove N shared chats from Claude Micro…" takes the copies back out again.
- **Switching a profile to another account**: the Claude app lists only the signed-in account's Code chats, so after you sign Claude Micro in to a new account its list starts empty. The old chats and their conversations are still on your Mac, and the settings menu offers "Bring N chats from the previous account into Claude Micro…" (once the new account has started its first Code chat). Each keeps its whole conversation and continues on the new account; connectors, scheduled tasks and published artifacts stay with the old one. Claude Micro restarts once to show them. Archived chats and chats whose conversation is gone are left out.
- **Notes**: the note button on the strip (or ⋯ → Notes) opens your notes; ⌃⌥N starts a new one from anywhere. One Markdown file per note, titled by its first `# ` line, in `~/Documents/Notes`, or any folder you point it at with `defaults write local.switchboard.app notesFolder <path>` (I point it at a folder my agents read, so they see the same notes). Search, pinned notes, checklists you tick by clicking (⇧⌘L makes a line one), lists that carry on when you press Return, and styled headings, links and code. Saved as you type; files changed by an agent or another editor show up within seconds. Deleting moves a note to `notes/.trash/`.
- **Keyboard**: double-tap ⌥ (or ⌃⌥Space) opens the panel. ↑↓ or J/K choose, Return opens the chat, N edits a note, S snoozes, E marks finished work as seen, C continues a Claude chat in your other Claude profile, Esc closes.
- **Inbox**: the full list, with each chat's question or permission ask, your note, and its last reply.
- **iPhone app** (`Phone/`): the same list on your phone (needs you, finished, working, waiting on CI), each chat's question, note and last reply, and push notifications while you're away from the Mac (idle two minutes or locked). From the phone you can mark finished work as seen, snooze, and write notes. It goes through your own private iCloud database, so it works anywhere with nothing to turn on, and only while the Mac is awake: the phone says when it's asleep. Install it with `Phone/install-iphone.sh` (the iPhone paired with this Mac and unlocked); turn the mirroring off with ⋯ → "Mirror to the Switchboard iPhone app". A **Live Activity** puts the counts (needs you, finished, working) and the top three chats on the Lock Screen and in the Dynamic Island; the Mac updates it through Apple's push service while the app is closed, and starts a new one when iOS ends the last after 8 hours. That needs an APNs key from your developer account: put the `.p8` file in `~/.switchboard/` next to an `apns.json` of `{"keyID": "…", "teamID": "…", "keyFile": "AuthKey_….p8"}`. Turn it off in the app's ⋯ menu.
- **Notifications** when an agent asks something, finishes, or a snooze ends. If an agent is still waiting on you after 10 minutes, you get a reminder and the tab nudges again, then every half hour (5, 10, 30 minutes or never, in settings).

There's no menu-bar or Dock icon. Settings (toolbar edge, hooks, notifications, Open at login, Quit) open from the `⋯` on the panel, a right-click on it, or the `⋯` in the Inbox. Opening Switchboard again from Spotlight or Finder brings up the Inbox.

## Requirements

- macOS 14 or later, Xcode command-line tools (Swift 5.10+)
- Accessibility permission (System Settings → Privacy & Security → Device Control and Data Access) so a click can switch to the chat's desktop, and for double-tap ⌥
- The first time you click a Claude chat, macOS asks to let Switchboard control Claude; that's what opens the exact chat

## Build and run

```sh
./build.sh            # builds build/Switchboard.app
./build.sh --install  # also copies it to /Applications and launches it
swift test            # parser tests: hook payloads, HTTP, Claude web storage, transcripts, Codex threads, chat sharing
```

Building the iPhone app and its Mac helper (`Phone/`) needs Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen) and your own Apple developer team: change `DEVELOPMENT_TEAM` in `Phone/project.yml`, then `Phone/install-iphone.sh` builds and installs it on a paired iPhone. Without XcodeGen, `build.sh` builds the Mac app on its own.

Codex asks you to trust new hooks before it runs them: open the hooks review in the Codex app, or run `/hooks` in the `codex` CLI, and trust the `switchboard-hook` entries.

## How it works

| Piece | How |
|---|---|
| Agents | **Connect hooks** adds `~/.switchboard/switchboard-hook` to `~/.claude/settings.json` and `~/.codex/hooks.json` (a backup of each is saved next to it). Hooks report prompts, tool use, permission prompts, questions and finished turns to `127.0.0.1:47821`. Headless runs (`claude -p`, Agent SDK scripts) are ignored. |
| Which app | Each event carries its process ID. Switchboard walks up to the app it runs in (Claude, a second Claude profile, a terminal), tags the chat with it, and drops the chat when its process exits. |
| Opening a chat | The Claude app's id for each chat comes from its session files; a click sends `claude://claude.ai/epitaxy/<id>` to that exact copy of the app as an Apple Event (both copies share a bundle ID, so `open` can't pick), then presses the app's Dock icon so you land on the right desktop. Codex threads open with `codex://threads/<id>`. |
| Titles | Claude chats: the transcript's latest `custom-title`. Codex threads: the thread's name or title in `~/.codex/state_N.sqlite` (read-only). |
| Waiting on work | At the end of each Claude turn, Switchboard reads the session log (the last 32 MB the first time, then only what's new) for background jobs started with `run_in_background`, Monitor, Workflow, ScheduleWakeup and `start_session`, and the `<task-notification>` reports that end them. A chat it started counts while Switchboard sees that chat working. |
| Seen | A finished Claude chat clears once its session file's `lastFocusedAt` is later than when it finished. |
| Marked unread | Read-only from each Claude profile's web storage (`epitaxy-unread-v1`). Notes and snoozes live in `~/.switchboard/notes.json` and `snoozes.json`. |
| iPhone | Switchboard Bridge, a helper inside Switchboard.app (built from `Phone/` by `build.sh`, with Xcode, because iCloud needs a provisioning profile), reads `GET /state` every 2 seconds and writes it to one record in the private CloudKit database of `iCloud.com.lukefairbanks.switchboard`. Each notification also becomes an `Alert` record, which the phone's CloudKit subscription turns into a push. What you tap on the phone is appended to a `commands` record that the bridge applies once each through `POST /action`. The bridge quits about 45 seconds after Switchboard does and tells the phone. Its log is `~/.switchboard/bridge.log`. |
| Restarts | Agents are saved to `~/.switchboard/agents.json` and restored. |
| Sharing chats | Every Claude profile keeps conversations in the same `~/.claude/projects`; only its list of chats is its own, one file per chat in `claude-code-sessions/<account>/<org>/` (the account from `lastKnownAccountUuid` in its `config.json`). Switchboard copies those files between profiles every minute, leaving out per-account settings (connectors, Remote Control, Chrome and computer-use grants, scheduled tasks) and skipping archived chats and scheduled-task runs. An app reads its list only at launch, which is why a chat copied in later needs a restart. Copies are logged in `~/.switchboard/mirrored.json`, so a chat you delete in one app isn't copied back. A chat that's working or waiting on a question can't move; still, don't type into the same chat in both apps at the same time, since both would write to one conversation. Moving a chat back works the same way: if the app it returns to still has its old Claude Code process open on it (holding the conversation as it was before it left), Switchboard ends that process first, and the app starts a fresh one that reads everything said in the other app since. Its window keeps its own copy of the messages, so Switchboard also reloads the window (View → Reload, through Accessibility) before opening the chat. Moving one chat copies just that file; "Share chats between Claude profiles" copies all of them every minute. "Remove N shared chats…" deletes only the copies (quitting that app first, since it keeps its list in memory). In the receiving app, archiving or deleting a copy leaves the original alone: the app deletes a conversation only when no other profile still lists it. Both do clean up the chat's worktree, though, which the original uses too. |

`GET 127.0.0.1:47821/state` returns the current agents as JSON.

## Command line

```sh
/Applications/Switchboard.app/Contents/MacOS/Switchboard --install-hooks
/Applications/Switchboard.app/Contents/MacOS/Switchboard --remove-hooks
/Applications/Switchboard.app/Contents/MacOS/Switchboard --open-at-login on   # or off
/Applications/Switchboard.app/Contents/MacOS/Switchboard --share-chats --dry-run   # what sharing would copy (drop --dry-run to copy)
/Applications/Switchboard.app/Contents/MacOS/Switchboard --previous-chats          # chats left under an earlier account (add --bring-over, with that app quit, to list them under the current one)
/Applications/Switchboard.app/Contents/MacOS/Switchboard --background-work ~/.claude/projects/<folder>/<session>.jsonl   # what a chat is waiting on
```

## Settings

```sh
# Test-only endpoints (POST /debug/clear|inbox|open|lookup|age|keyboard|snooze|note|editnote|type|expand|drag|mouse|menu|menuclose|handoff|mirror)
defaults write local.switchboard.app debugEndpoints -bool YES
```

The preferred toolbar edge (a display whose preferred edge touches another screen uses its outer edge instead), toolbar visibility, notifications, Open at login and Accessibility (for double-tap `⌥`) are in the settings menu.
