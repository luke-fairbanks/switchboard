# Switchboard

A Mac app that tells you which coding agents are waiting on you: Claude Code (including chats in the Claude desktop app, across every profile), Codex, and other agents that support hooks.

- **Edge tab**: a dark tab flush to the edge of every display, with one tally mark per active agent: warm and longer when it needs you, solid when it finished, breathing while it works. It dims when nothing needs you and nudges out when something new does.
- **Panel on hover**: the tab grows into light frosted glass. Agents that need you or finished are at the top with how long they've waited; then "Working" (with what each is doing right now) and "Marked unread". Click a chat to jump straight to it in the right Claude app, on whichever desktop it's on. ✓ marks finished work as seen. Drag anywhere on the panel to slide it along the edge.
- **Marked unread**: chats you mark unread in the Claude app show up here (only while the panel is open). Add a note ("waiting on Haley's docs") with the pencil, or snooze it (1 hour, 3 hours, this evening, tomorrow, next week); it comes back with a nudge and a notification.
- **Keyboard**: double-tap ⌥ (or ⌃⌥Space) opens the panel. ↑↓ or J/K choose, Return opens the chat, N edits a note, S snoozes, Esc closes.
- **Inbox**: the full list, with each chat's question or permission ask, your note, and its last reply.
- **Notifications** when an agent asks something, finishes, or a snooze ends.

There's no menu-bar or Dock icon. Settings (toolbar edge, hooks, notifications, Open at login, Quit) open from the `⋯` on the panel, a right-click on it, or the `⋯` in the Inbox. Opening Switchboard again from Spotlight or Finder brings up the Inbox.

## Requirements

- macOS 14 or later, Xcode command-line tools (Swift 5.10+)
- Accessibility permission (System Settings → Privacy & Security → Device Control and Data Access) so a click can switch to the chat's desktop, and for double-tap ⌥
- The first time you click a Claude chat, macOS asks to let Switchboard control Claude; that's what opens the exact chat

## Build and run

```sh
./build.sh            # builds build/Switchboard.app
./build.sh --install  # also copies it to /Applications and launches it
```

## How it works

| Piece | How |
|---|---|
| Agents | **Connect hooks** adds `~/.switchboard/switchboard-hook` to `~/.claude/settings.json` and `~/.codex/hooks.json` (a backup of each is saved next to it). Hooks report prompts, tool use, permission prompts, questions and finished turns to `127.0.0.1:47821`. Headless runs (`claude -p`, Agent SDK scripts) are ignored. |
| Which app | Each event carries its process ID. Switchboard walks up to the app it runs in (Claude, a second Claude profile, a terminal), tags the chat with it, and drops the chat when its process exits. |
| Opening a chat | The Claude app's id for each chat comes from its session files; a click sends `claude://claude.ai/epitaxy/<id>` to that exact copy of the app as an Apple Event (both copies share a bundle ID, so `open` can't pick), then presses the app's Dock icon so you land on the right desktop. |
| Marked unread | Read-only from each Claude profile's web storage (`epitaxy-unread-v1`). Notes and snoozes live in `~/.switchboard/notes.json` and `snoozes.json`. |
| Restarts | Agents are saved to `~/.switchboard/agents.json` and restored. |

`GET 127.0.0.1:47821/state` returns the current agents as JSON.

## Command line

```sh
/Applications/Switchboard.app/Contents/MacOS/Switchboard --install-hooks
/Applications/Switchboard.app/Contents/MacOS/Switchboard --remove-hooks
/Applications/Switchboard.app/Contents/MacOS/Switchboard --open-at-login on   # or off
```

## Settings

```sh
# Test-only endpoints (POST /debug/clear|inbox|open|lookup|keyboard|snooze|note|editnote|type|expand|drag|mouse|menu|menuclose)
defaults write local.switchboard.app debugEndpoints -bool YES
```

The preferred toolbar edge (a display whose preferred edge touches another screen uses its outer edge instead), toolbar visibility, notifications, Open at login and Accessibility (for double-tap `⌥`) are in the settings menu.
