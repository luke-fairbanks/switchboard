# Switchboard

A Mac app that tells you which coding agents are waiting on you: Claude Code, Codex, OpenCode, Gemini CLI and Amp.

- **Edge toolbar**: a pill of dots on the edge of every display. Amber pulses when an agent needs you, green means it finished, and a blue spinner means it's working. Idle agents stay out of the way. Hover and it springs open: agents waiting on you are at the top with how long they've waited, working agents show what they're doing right now ("Editing Router.swift"), and each agent from a desktop app carries a tag naming that app (e.g. "Claude Micro"). Click to jump to it, ✓ to mark finished work as seen, and drag anywhere on the open strip to slide it along the edge. It dims when nothing needs you and nudges out when something new does.
- **Inbox**: the Waiting tab lists every question and finished task. Press `1`–`9` to pick an option, `R` to reply, `E` to clear, `J`/`K` to move. Every answer waits 2 seconds, and `Esc` takes it back.
- **Talk**: double-tap `⌥` (or press `⌃⌥Space`) to send a request to the right agent, or to start a new one.
- **Notifications** when an agent asks something or finishes.

There's no menu-bar or Dock icon. Settings (toolbar edge, hooks, Quit) open from the `⋯` on the open strip, a right-click on the strip, or the `⋯` in the Inbox. Opening Switchboard again from Spotlight or Finder brings up the Inbox.

## Requirements

- macOS 14 or later, Xcode command-line tools (Swift 5.10+)
- tmux: `brew install tmux`

## Build and run

```sh
./build.sh            # builds build/Switchboard.app
./build.sh --install  # also copies it to /Applications and launches it
```

## How it works

| Piece | How |
|---|---|
| Finding agents | Every 1.5 s it lists tmux panes and walks each pane's process tree for `claude`, `codex`, `opencode`, `gemini` or `amp`. |
| Status | Reads the pane's screen. "esc to interrupt" means working. A numbered menu with a `❯`/`›` cursor at the bottom means it needs you. Going quiet after working means done. |
| Answering | `tmux send-keys` into the agent's pane. Multi-line replies use bracketed paste. |
| Hooks (optional) | **Connect hooks** in the menu adds `~/.switchboard/switchboard-hook` to `~/.claude/settings.json` and `~/.codex/hooks.json` (a backup of each is saved next to it). Hooks report questions (including `AskUserQuestion` options), permission prompts and finished turns instantly, and also surface agents that aren't in tmux (read-only). |
| Desktop apps | Each hook event carries its process ID. Switchboard walks up to the app it runs in (Claude, a second Claude profile, Codex, Terminal…), tags the agent with it, brings that exact copy forward on click, and drops the agent when its process exits. Headless runs (`claude -p`, Agent SDK scripts) are ignored. Agents seen this way are saved to `~/.switchboard/agents.json` so they survive a restart. |
| New agents | Opened in a window of the `agents` tmux session, typed into your login shell. **Open in Terminal** attaches to it. |

The hook server listens on `127.0.0.1:47821` only. `GET /state` returns the current agents as JSON.

## Command line

```sh
/Applications/Switchboard.app/Contents/MacOS/Switchboard --install-hooks
/Applications/Switchboard.app/Contents/MacOS/Switchboard --remove-hooks
/Applications/Switchboard.app/Contents/MacOS/Switchboard --open-at-login on   # or off
```

## Settings

```sh
# Custom launch command per agent type
defaults write local.switchboard.app launchCommand.claude "claude --model opus"
defaults write local.switchboard.app launchCommand.codex "codex --full-auto"

# Test-only endpoints (POST /debug/answer|reply|start|undo|clear|inbox|open|talk|expand|drag|mouse|menu|menuclose)
defaults write local.switchboard.app debugEndpoints -bool YES
```

The preferred toolbar edge (a display whose preferred edge touches another screen uses its outer edge instead), toolbar visibility, notifications, Open at login and Accessibility (for double-tap `⌥`) are in the settings menu.
