# claudestatus — menu bar app

A native macOS menu bar app (Swift/Cocoa, no Python) showing, left to right:

- **iPhone battery** — SF Symbol `iphone` + level. While charging, the glyph becomes a white
  **Lucide `zap`** symbol instead of the phone (the bolt can't go inside the phone glyph).
- **Claude loader** — a procedurally drawn pixel animation whose look reflects Claude Code's
  state, with the current status text beside it:
  | State | Loader |
  |-------|--------|
  | thinking / tool | **bloom**, orange `#DE7356` |
  | waiting / permission | **bloom**, yellow `#F2F204` |
  | done | **bloom**, green `#04F20B` |
  | idle / offline | **wandering eyes**, adaptive tint |

No Mac battery (macOS already shows that natively). Nothing is bundled — both loaders are drawn
in code, ported from the supplied `pixloader` canvas scripts.

## Claude and Codex status

The menu bar shows one session; the dropdown lists every active one. A new question or permission
request comes first, then running work, then a finished turn. One session finishing never hides
another that is still working. Claude works in orange, Codex in blue.

| Tool | Where the status comes from |
|------|-----------------------------|
| Claude Code, desktop and CLI | Claude's own `~/.claude/sessions/<pid>.json`, plus hooks (`update.js`) for the tool name |
| Codex, desktop, CLI and `codex exec` | turn start/end events in `~/.codex/sessions`, plus hooks (`codex_status.py`) for permission dialogs |

- A long silent command, a background command or a subagent still counts as working.
- A background command that only serves a port (a dev server) does not, since it never ends.
- Esc goes straight to idle. A crashed or quit session is dropped.
- Sessions that only run in the cloud, and Claude chat, are not tracked.

Codex hooks must be trusted once through Codex's `/hooks` screen.
See the [official hook documentation](https://learn.chatgpt.com/docs/hooks).

## Keep awake while working

On by default; toggle it in the dropdown. While any session works, the Mac stays awake, lid closed
included. The green light shows for 90 seconds after the last one finishes, then the eyes return and
the Mac may sleep. If the lid is already closed by then, the app puts it to sleep.

- Idle sleep is held off with the same power assertion as `caffeinate -i`.
- `caffeinate` cannot stop lid-close sleep, so the app also runs `sudo -n pmset disablesleep 1`, and
  `0` afterwards. A helper process runs the `0` even if the app crashes or is killed.
- That needs a sudo rule for exactly those two commands. If there is none, the dropdown offers
  **Allow working with the lid closed…**, which asks for your password once and writes
  `/etc/sudoers.d/claudestatus-lid`.
- If another app has already disabled sleep, that setting is left alone and the dropdown says so.

**Keep screen on while working** (off by default) also holds off the screen saver and the lock screen
for as long as the Mac is kept awake. Without it the screen locks as usual and the work carries on
behind it. It does nothing with the lid shut, so the Mac still locks then.

It lets go early when the battery is at 10% or less and unplugged, when the Mac is critically hot,
after 30 minutes waiting for your answer, or after 2 hours without any sign of life.

## Sounds

A one-shot system sound plays when Claude's state transitions:

- **done** → `Glass`
- **waiting / permission** → `Ping`

Toggle with **Play sounds** in the dropdown (persisted; default on).

## Data source

Read from the local status server on **port 4770** (`~/.claude/statusbar/serve.py`):

- `GET /battery` → `phone.{level,charging,present,…}`
- `GET /agents`  → `{primary,sessions,working,hold}` (this Mac only)
- `GET /status`  → `{state,label,tool,project}`, the primary session, for the TV and watch

## Build, install & run

```sh
./build.sh            # -> build/claudestatus.app  (universal, ad-hoc signed)
./build.sh --install  # also updates the status server, copies the app to /Applications, launches it
./build.sh --dmg      # also -> build/claudestatus.dmg
```

Once installed, relaunch anytime from **Spotlight / Launchpad** (search "claudestatus"), or:

```sh
open "/Applications/claudestatus.app"
```

- **Quit** from the dropdown; reopen from Spotlight/Launchpad.
- **Start at login** — toggle in the dropdown (macOS 13+); uses `SMAppService` to register the
  app as a login item, so it starts with your Mac.
- Tests: `python3 -m unittest test_agent_activity`
- The 4770 server must be running. First launch of an ad-hoc-signed app may need **right-click → Open**.

## Credits

- Loader animations (bloom / brew): user-supplied `pixloader` canvas scripts, ported to Core Graphics.
- Menu bar app structure / packaging reference: [m1ckc3s/claude-status-bar](https://github.com/m1ckc3s/claude-status-bar)
- Charging glyph: [Lucide](https://lucide.dev) `zap`
