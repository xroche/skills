# auto-clear

A long Claude Code session fills its context and gets slow and expensive. This
plugin lets the session clear itself and continue, with no human input.

When the context passes a threshold, a hook tells the model. The model writes a
checkpoint file and runs `request-clear`. After the turn ends, a hook types
`/clear` into the session's own terminal. The fresh session then starts a new
turn by itself, with the checkpoint in its context.

The same path can also rename the session. The model runs
`request-rename NAME`, and after the turn ends a hook types `/rename NAME`.
Peers address a session by its name, so a long-lived role such as a CI warden
can keep one stable name across restarts.

## You are opting in to keystroke injection

This plugin types keys into your terminal. Read this before you install it.

- **What is typed:** one of exactly two commands, `/clear` or
  `/rename NAME`. NAME must match `^[a-z0-9][a-z0-9-]{0,39}$`, so it holds no
  blank, slash or quote. `request-rename` refuses any other name, and the
  injector refuses it again. The plugin types the command only into an input
  box that it reads as empty. It presses Enter only after it reads exactly
  that command in the box. Otherwise it removes the command with one
  Backspace per character, and only when the box ends with the command.
  Nothing else. No other command can be requested, because a command such as
  `/permissions` or `/model` could get around the auto-mode classifier.
- **Your draft is safe:** the plugin never erases what you typed. If the box
  holds a draft, the plugin types nothing. It looks again every 12 seconds, up
  to 10 times. Then it stops, and the model is told to ask you to type the
  command.
- **Where:** only into the GNU screen window or tmux pane that runs this
  Claude Code session. The plugin walks up from the session's process to the
  nearest screen or tmux server. That server must be the one that the
  session's `STY` or `TMUX` variable names. When one multiplexer runs inside
  the other, the keys go to the inner one, because it holds the session. If
  the plugin cannot prove the target, it types nothing. GNU screen can drop
  keys while it shows a message. Then the box does not read the command, so the
  plugin sends no Enter. It waits 6 seconds and tries again, up to 5 times.
- **How it finds the target:** in tmux, the target is the pane whose process
  is the session or one of its parents. In screen, the plugin writes a marker
  title to the session's own terminal, then sends the keys to the window with
  that title. So a renumbered window still gets the keys. Afterwards the title
  is the name of the window's program, for example `claude`.
- **When:** only after the model ran `request-clear` or `request-rename` in
  the main session and its turn ended. No background task may be running, and the session must be
  idle for 3 seconds. It checks again just before each key. It stops if the session id
  changed, for example because you typed `/clear` yourself.
- **Cancel (clear only):** the `request-clear` call must stay the last tool call of the
  main session, alone in its message. The session must not go on after it. The
  plugin reads this from the transcript when the turn ends, just before it
  types `/clear`, and just before Enter. A prompt you type, a task
  notification, a later tool call, or a reply after another `Stop` hook blocks
  all cancel the clear. So does a new turn after the session was idle. If
  `/clear` is in the box, the plugin removes it and sends no Enter. The model
  is told to update the checkpoint and ask again. A rename loses no context,
  so the session may go on after `request-rename`.
- **Expiry:** a request that waits more than 15 minutes is dropped. A
  checkpoint older than 15 minutes when the turn ends also drops the request.
- **Background tasks (clear only):** if a task still runs when the turn ends, the plugin
  drops the request. The model is told to wait for the tasks or stop them,
  then ask again. When a `Stop` hook already blocked this turn, the plugin
  tells you instead, so the turn can end. The plugin reads the tasks from the input of the `Stop`
  hook, and Claude Code 2.1.358 sends that list. If a version does not send
  it, the plugin cannot see the tasks.
- A status message tells you "Do not type" a few seconds before the keys.

The model cannot type into the terminal itself. The auto-mode classifier
refuses that, and this plugin does not try to get past it. The keys come from a
`Stop` hook, which you install with the plugin.

## Requirements

- Linux (it reads `/proc`)
- GNU screen or tmux, with Claude Code running inside it
- `jq` and `flock`
- A Claude Code version with `asyncRewake` hooks (2.1.358 works)

Outside screen and tmux, the plugin still nudges the model at the threshold.
The model then writes the checkpoint and asks you to type `/clear`.

## Install

```
/plugin marketplace add xroche/skills
/plugin install auto-clear@xroche-skills
```

Then let the model run both scripts without a prompt. Add this rule to
`permissions.allow` in `~/.claude/settings.json`:

```json
"Bash(bash ~/.claude/auto-clear/request-clear:*)",
"Bash(bash ~/.claude/auto-clear/request-rename:*)"
```

Each path is a link that the plugin keeps up to date, so the rule survives
plugin updates. If you set `CLAUDE_CONFIG_DIR` or `AUTOCLEAR_DIR`, change the
path to match. The model also writes its checkpoint under
`~/.claude/auto-clear/checkpoints/`, so allow `Write` there if it asks.

**GNU screen users must turn off prompt suggestions.** Screen cannot show the
plugin which text is dim, so it reads a suggested prompt as your draft and
never types. Add this line to `~/.claude/settings.json`:

```json
"promptSuggestionEnabled": false
```

The project's `.claude/settings.json` or `.claude/settings.local.json` also
works, as do managed settings, `--settings`, and
`CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false` in the environment. Under screen,
both scripts refuse until one of them is set. If suggestions are on again
when the clear is due, the plugin types nothing and tells the model why. tmux
users do not need this step.

## How it decides

The default context number is the last turn's input tokens in the transcript,
divided by `AUTOCLEAR_WINDOW`. The default window is 400000. This is the
auto-compact window, not the model's context size: hooks report 1M, but the
percentage in the status line was measured against about 400k.

`request-clear` refuses when:

- the session is not interactive, or not in screen or tmux
- the session is in screen, and prompt suggestions are not turned off
- the context size cannot be read from the transcript
- the checkpoint is missing, empty, or older than 15 minutes
- the context is below 40%, so a fresh session cannot loop
- a clear is already pending
- the last clear was less than 15 minutes ago, or there were 3 clears in 3 hours.

Only the main session can request a clear or a rename. The main thread must run
`request-clear` with the Bash tool, in the foreground, as a command of its
own. The request's token must also be in the output of that same call. The
plugin drops a request that a subagent or a background run makes. A request
run inside a longer command, such as `cd x && bash ...`, is never confirmed.
When the turn ends, the plugin drops it and tells the model to run it alone.

`request-rename NAME` refuses when:

- NAME does not match `^[a-z0-9][a-z0-9-]{0,39}$`, or there is not exactly one argument
- the session already has that name
- another live session has that name in its registry entry
- the session is not interactive, or not in screen or tmux
- the session is in screen, and prompt suggestions are not turned off
- a clear or a rename is already pending.

The rename succeeds when the session's registry entry shows the new name. The
name stays after a `/clear`.

## Configuration

Set these in the `env` block of your settings. They reach the hooks and the
Bash tool.

| Variable | Default | Meaning |
|---|---|---|
| `AUTOCLEAR_WINDOW` | 400000 | Tokens that count as 100% |
| `AUTOCLEAR_NUDGE` | 70 | Percent where the model is told to checkpoint |
| `AUTOCLEAR_URGENT` | 85 | Percent where it is told to do it now |
| `AUTOCLEAR_MIN_PCT` | 40 | Below this, `request-clear` refuses |
| `AUTOCLEAR_MIN_GAP` | 900 | Seconds between two clears |
| `AUTOCLEAR_MAX_CLEARS` | 3 | Clears allowed per window of time |
| `AUTOCLEAR_MAX_WINDOW` | 10800 | That window, in seconds |
| `AUTOCLEAR_CHECKPOINT_AGE` | 900 | Oldest checkpoint accepted, in seconds |
| `AUTOCLEAR_IDLE_STABLE` | 3 | Seconds of idle before the keys |
| `AUTOCLEAR_IDLE_TIMEOUT` | 600 | Seconds to wait for idle before giving up |
| `AUTOCLEAR_CLEAR_TIMEOUT` | 60 | Seconds to wait for `/clear` to start a new session, or for `/rename` to change the name |
| `AUTOCLEAR_FIRE_TTL` | 300 | Seconds after which a typed `/clear` no longer resumes |
| `AUTOCLEAR_CONFIRM_TTL` | 900 | Seconds a request may wait for the turn to end |
| `AUTOCLEAR_DRAFT_TRIES` | 10 | Looks at a draft in the box before giving up |
| `AUTOCLEAR_DRAFT_WAIT` | 12 | Seconds between two looks |
| `AUTOCLEAR_DIR` | `~/.claude/auto-clear` | State, log and checkpoints |

The log is `~/.claude/auto-clear/auto-clear.log`.

### Exact numbers from your status line (optional)

A plugin cannot change your status line. If you have your own status line
script, it can cache the exact percentage for the plugin. Add this to the
script, where `$input` holds the JSON it reads on stdin:

```bash
sid=$(jq -r '.session_id // empty' <<<"$input")
if [ -n "$sid" ]; then
    d=${AUTOCLEAR_DIR:-$HOME/.claude/auto-clear}/context
    mkdir -p "$d"
    jq -c '{pct: .context_window.used_percentage, tokens: .context_window.total_input_tokens}' \
        <<<"$input" >"$d/$sid.json.$$" && mv -f "$d/$sid.json.$$" "$d/$sid.json"
fi
```

The plugin uses this number when its token count matches the transcript.

## Known limits

- An open permission dialog receives the keys. The plugin waits for idle, but
  it cannot see a dialog. It sends Enter only when the input box reads
  exactly the command.
- Vim mode or custom keybindings can stop the plugin from working, for
  example when Backspace or Enter does something else. It then fails safe:
  it sends no Enter on a box that does not read the command.
- Claude Code may show a hint or a suggested prompt in dim text in the empty
  box. In tmux, the plugin ignores dim text in the empty box. After it types
  `/clear`, the box must hold only `/clear`, dim text included. GNU screen
  cannot show dim text, so screen needs the setting in the install section.
- You may type into the box while the plugin types its command. Then the command
  can stay in the box next to your text, because the plugin never erases
  your text.
- A prompt that arrives less than a second before the Enter is not seen, so
  the clear goes ahead without it. An earlier one cancels the clear.
- The plugin finds the input box by how Claude Code 2.1.358 draws it. If a
  later version draws it another way, every request fails, and no key is sent.
- A hook change needs a restart of the session.

## Test

```
bash tests/run-tests.sh
```

The test uses fake `screen` and `tmux` commands, so it types nothing.
