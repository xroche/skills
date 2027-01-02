# session-respawn

A reboot kills every Claude Code session on the machine. The transcripts
survive, so `claude --resume <id>` can bring each one back, but finding twenty
ids, folders and names by hand is slow. This plugin does it for you.

```
/prepare-reboot                 # in any session, before the reboot
sudo reboot
claude-respawn restore          # after you log back in
screen -r claude                # or: tmux attach -t claude
```

## What a reboot loses

- **`/tmp`, when it is a tmpfs.** Each session's scratchpad lives there.
- **Running work.** Background shells, subagents, `Monitor` watches and
  `CronCreate` wakeups all stop.
- **A turn in progress.** The session comes back idle and waits for a prompt.

Uncommitted files in your projects survive. So does everything in each
transcript.

## `/prepare-reboot`

The skill drains the sessions before the reboot:

1. It lists the live sessions, then messages each one. Each session copies what
   it needs out of `/tmp`, writes its checkpoint, and marks itself ready.
2. It waits, without polling, until every session is ready or has exited. After
   45 minutes it names the ones still missing and lets you decide.
3. It runs `claude-respawn save` last.

## `claude-respawn`

```
claude-respawn save                  record the live sessions
claude-respawn show                  print the saved list
claude-respawn restore [OPTIONS]     reopen each session in its own window
claude-respawn whoami                print this session's name
claude-respawn drain-start | ready NAME | wait [SECONDS]
```

`save` reads Claude Code's session registry, `~/.claude/sessions/<pid>.json`.
It records each live interactive session: its screen or tmux window, folder,
session id and name. The list goes to `~/.claude/respawn/manifest.tsv`, in the
old window order. Delete a line to leave that session out.

`restore` opens one window per line, titled with the session name. The window
runs your shell as an interactive shell, so your own `claude` wrapper or alias
applies. It runs `claude --resume <id> -n <name>` there, and the shell stays
open when Claude exits. It skips a session that already runs, a folder that is
gone, and a session with no transcript, and says why. Options:

- `--mux screen|tmux` picks the multiplexer. The default is the one most
  sessions were saved from.
- `--session NAME` names the screen or tmux session. The default is `claude`.
- `--rename-re REGEX` does not pass `-n` to names that match. Use it when a
  launcher gives each session a name, such as one ending in its process id.
- `--dry-run` prints what would run.

The script is at
`~/.claude/plugins/marketplaces/xroche-skills/plugins/session-respawn/bin/claude-respawn`.
After a reboot no session is running to find it for you, so link it into your
`PATH` once:

```
ln -s ~/.claude/plugins/marketplaces/xroche-skills/plugins/session-respawn/bin/claude-respawn ~/bin/
```

## Limits

- **The registry is not a documented interface.** If a Claude Code release
  renames a field, `save` stops with an error and keeps the previous list. It
  never writes a list with missing sessions.
- **It needs Linux.** The window of each session comes from
  `/proc/<pid>/environ`. Elsewhere `save` still works, but the window order
  is lost.
- **It types nothing.** `restore` creates new windows and gives each one a
  command to run. It never sends keys to a window that already exists.

## Test

`bash tests/run-tests.sh` runs an offline test. Its fake registry is backed by
`sleep` processes, and a fake `claude` logs its folder and arguments. It drives
a real GNU screen and a stub tmux.
