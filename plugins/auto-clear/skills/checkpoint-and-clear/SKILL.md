---
name: checkpoint-and-clear
description: Write a checkpoint of the current work, then ask for this session to be cleared and resumed from it. Use when an auto-clear message says the context is large, or when the user asks you to checkpoint and clear.
user-invocable: true
---

# Checkpoint and clear

The auto-clear plugin can type `/clear` into this session's terminal and then
resume the work in a fresh context. You write the checkpoint and make the
request. The plugin does the rest after your turn ends.

## When

- An `auto-clear:` message says the context is at some percent. Finish the step
  in hand, then do this. When the message says it is urgent, do it now.
- The user asks you to checkpoint and clear.

Do not do it on your own guess of the context size.

## 1. Write the checkpoint

Write it to the path the `auto-clear:` message gave. Without a message,
`bash ${CLAUDE_PLUGIN_ROOT}/bin/request-clear --path` prints the path.

The fresh session knows only this file, so write down:

- the goal, in one or two sentences
- what is done, with the proof (commit SHAs, test results)
- the branch, the worktree and the open PRs
- the exact next step, as a command when you can
- what NOT to redo, such as checks that already passed or ideas that failed
- background work still running: agents, shells, CI runs, with their ids

A background agent or shell that still runs when the turn ends cancels the
request. Wait for it to finish, or stop it, before you request the clear.

Keep it short. Point at files rather than copying them.

## 2. Request the clear

Run this with the Bash tool, in the foreground, as your LAST action of the
turn. Use the command from the message:

```
bash <path from the message> "<one-line resume instruction>"
```

Without a message, the command is
`bash ${CLAUDE_PLUGIN_ROOT}/bin/request-clear "<one-line resume instruction>"`.
Both paths run the same script.

The resume line says what to do first, for example
`"Resume PR #123: run the review round"`. Run the command alone, with no
`;`, `&`, `|`, `$(`, backtick or newline in it, or the plugin drops the
request. Do not call another tool in the same message. Then end your turn
with text only. Any tool call after it cancels the clear. Do not ask the
user to type anything.

## When it refuses

`request-clear: REFUSED:` says why. Fix the cause and run it again, for
example refresh an old checkpoint. It may say that the session is not in
screen or tmux, or that it was cleared too recently. Then tell the user the
checkpoint path and ask them to type `/clear`.

Running background tasks do not make it refuse. But if a task still runs
when your turn ends, the plugin drops the request. Wait for the tasks or
stop them, then request it again. A request that waits more than 15 minutes
is dropped.

Under GNU screen, it refuses until prompt suggestions are off. Give the user
the settings line from the message, and do not edit their settings.

If an `auto-clear:` message says that the clear was cancelled or not
confirmed, do what it says, update the checkpoint, then request the clear
again.

The plugin never types over the user's draft. A message may say that the
user has a draft in the input box. Then tell the user the checkpoint path
and ask them to type `/clear`.

Only the main session can request a clear. The plugin drops a request from a
subagent or from a background run. A subagent reports back to its caller
instead.

---

From [xroche/skills](https://github.com/xroche/skills). Written by Xavier Roche, MIT licensed.
