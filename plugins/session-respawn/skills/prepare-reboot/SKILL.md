---
name: prepare-reboot
description: Get every Claude Code session here ready for a reboot, then save the list so they can be resumed after it. Use when the user says they will reboot, restart or migrate the machine, or asks to prepare the sessions for it.
user-invocable: true
---

# Prepare the sessions for a reboot

A reboot kills every session. Their transcripts survive, so `claude --resume`
brings each conversation back. These do not survive:

- `/tmp` when it is a tmpfs, which includes each session's scratchpad
- background shells, subagents, `Monitor` watches and `CronCreate` wakeups
- a turn in progress: the session comes back idle, waiting for a prompt

So each session must move what it still needs out of `/tmp`, and write down
what to re-arm. You ask them to do it, wait until they all say they are ready,
and then save the list. The script is
`bash ${CLAUDE_PLUGIN_ROOT}/bin/claude-respawn`, written `claude-respawn`
below. Give the other sessions and the user the full path, with
`${CLAUDE_PLUGIN_ROOT}` expanded, because they cannot expand it.

## 1. List the sessions

Run `claude-respawn drain-start`. It prints the name of every live session and
forgets older ready marks. Run `findmnt -no FSTYPE /tmp`, so you can tell the
sessions whether `/tmp` will be wiped (`tmpfs`) or kept.

## 2. Ask every other session

Call `ListAgents`, then send this message with `SendMessage` to each local
session that `drain-start` listed, except yourself. Use the names as
`ListAgents` prints them. Do not send it to Remote Control or cloud sessions,
because the reboot does not touch them. Fill in the parts in brackets.

> This machine reboots soon. /tmp [will be wiped / is kept], and your
> scratchpad is under it.
> 1. Copy anything you still need out of /tmp to a folder that survives, such
>    as /var/tmp or your project.
> 2. Write your checkpoint. Note which background jobs, Monitor watches and
>    CronCreate wakeups you must re-arm, because all of them die.
> 3. Then run `bash [full path to the script] ready`. It finds your session
>    by itself.
> Send no reply. The ready mark tells me you are done.

## 3. Get yourself ready

Do the same three steps for this session.

## 4. Wait

Run `claude-respawn wait` as a background shell, so the turn is not blocked.
It returns when every listed session is ready or has exited, or after 45
minutes with the names still missing. Do not poll. You are told when it ends.

## 5. Save, and hand over

When `wait` reports all sessions ready, run `claude-respawn save`. It must run
last, because it records the sessions as they are now. Report any warning it
prints, such as a busy session or a missing transcript.

Then tell the user the two commands for after the reboot:

```
bash [full path to the script] restore
screen -r claude        # or: tmux attach -t claude
```

`restore` waits for each session to come back. It prints any session that
came back under a new name, and names any session that did not come back.

If `wait` timed out, name the missing sessions and let the user decide. Do not
save until they have answered.
