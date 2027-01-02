# session-respawn

A reboot kills every Claude Code session on the machine. The transcripts
survive, so `claude --resume <id>` can bring each one back, but finding twenty
ids, folders and names by hand is slow.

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
claude-respawn drain-start | ready | wait [SECONDS]
```

`ready` marks the Claude session that runs it, so it takes no name.

`save` reads Claude Code's session registry, `~/.claude/sessions/<pid>.json`.
It records each live interactive session: its screen or tmux window, folder,
session id and name. The list goes to `~/.claude/respawn/manifest.tsv`, in the
old window order. Delete a line to leave that session out.

`restore` opens one window per line, titled after the session name. The window
runs your shell as an interactive shell, so your own `claude` wrapper or alias
applies. It runs `claude --resume <id> --name=<name>` there, and the shell
stays open when Claude exits. It skips a session that already runs, a folder
that is gone, a bad session id and a session with no transcript, and says why.

Then `restore` waits up to 30 seconds for the sessions to come back. When a
session comes back under another name, because a launcher renamed it,
`restore` prints the old name, the new name and the session id. It also
appends them to `~/.claude/respawn/renamed.tsv`. When a session does not come
back, `restore` names it and exits with an error. Options:

- `--mux screen|tmux` picks the multiplexer. The default is the one most
  sessions were saved from.
- `--session NAME` names the screen or tmux session. The default is `claude`.
- `--rename-re REGEX` does not pass `--name` to names that match. Use it when a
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
  renames `sessionId` or `cwd`, `save` stops with an error and keeps the
  previous list. It does the same when a registry file cannot be read.
- **It needs Linux, `jq`, and screen or tmux.** The script reads `/proc`
  to find each window and to tell a live session from a reused process id.
  `ready` also reads it to find its own session.
- **Your shell must be bash, zsh or sh.** With fish or tcsh, the windows run
  bash, so a `claude` alias defined only in that shell does not apply.
- **It types nothing.** `restore` creates new windows and gives each one a
  command to run. It never sends keys to a window that already exists.
