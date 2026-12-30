---
name: ci-warden
description: Watch a queue of open PRs over hours and push every one of them to merged. Tell an infrastructure failure from a real one, and keep each owner moving to its next step. Use when several PRs are in flight, when one red hits several at once, or for an unattended overnight watch.
user-invocable: true
argument-hint: "[repo]"
---

# CI Warden

Several pull requests are in flight and you are watching all of them, perhaps
overnight. Other people or other agents may be working the same repo.

This is not the same job as fixing one red PR. `/babysit-ci` takes a single PR,
asks whether that PR caused its own failure, and returns. When the answer is no,
it stops. **The warden's job starts there**, and the answer is no more often
than people expect. A queue that goes red at once usually points at a third
party or the runner image. It rarely points at anybody's diff.

**The job is convergence, not diagnosis.** A warden succeeds when every PR in
the queue has merged. Some PRs are stuck with no red at all. They are green but
unarmed, wait on a sibling that has since landed, or have an owner that went
quiet. No log shows them. Diagnosing a red is one way to move a PR forward.
Telling its owner the next step is the other.

The failure this skill exists to prevent is not a missed red. It is a warden who
reports colours. Such a warden relays which jobs are green without asking what a
green can hide. Then it hands out advice that costs everyone a run.

## Usage

```
/ci-warden
```

## The first question is never "what broke"

It is **how many PRs share this failure signature, and does the base branch have
it too**. Answer that before reading a single log, because it decides who owns
the problem.

| Signature on | Base branch | What it means | What to do |
|---|---|---|---|
| One PR | green | That PR's own | Hand it to its owner, or `/babysit-ci` |
| Two or more | green | A shared dependency, or a commit that just landed | Diagnose it; it is probably yours |
| Two or more | red | Infrastructure, or a bad merge to the base | Fix at the base, and tell everyone now |
| One PR | red | Coincidence, or that PR sits on the broken base | Check the merge base before judging |

A signature means the same cause, not the same job name. Two PRs failing
`build (linux)` for different reasons are two problems. Read enough of each log
to match causes, not labels.

## Reading the evidence honestly

This section is the skill. A warden who skips it produces confident wrong
answers faster than a warden who does nothing.

### A conclusion can have been rewritten under you

A re-run replaces a job's conclusion. The PR's check rollup and
`gh run view --job <id>` both show the **latest** attempt. A job that failed and
was re-run reads as success, so your tally silently undercounts.

```bash
gh api "repos/{owner}/{repo}/actions/runs/<run id>/attempts/1/jobs"
```

Read attempt 1 whenever the count decides something.

### A green proves the failure case was absent, not that your fix works

Suppose you fix a failure caused by a third party, and it recovers before your
PR's CI runs. The green then says the service came back. It does not say
your change works, and the same run would be green without it.

Check whether the failure case was still there to catch. If the log shows the
call succeeding, the guard you added was never exercised and the green is
vacuous. Say so rather than banking it.

Validate against a reproduction you control instead. Stub the dependency so it
fails the way it really failed. Run the **old** code against it and watch it
break, then the new code and watch it pass. Finally feed the stub a genuinely
broken input, and confirm your change still fails. The third case is the one that proves
you did not simply silence the check.

A corollary that saves everyone a run: once the outage ends, nobody needs your
fix merged to recover. A push retriggers green on its own, and the fix is
insurance against the next occurrence. Telling people to wait for it is wrong.

### Say what the number would look like if your fear were true

Before you read a measurement, write down what it would show if the thing you
suspect were true. Without that, you accept whichever question the number
happens to answer.

Numbers that are individually correct and answer the wrong question:

- **A suite total is not a coverage number.** `TOTAL` counts registered tests.
  A leg can skip half of them and still print a full-looking total with a clean
  green. Read the pass and skip counts, then name the specific test that covers
  your change and confirm it passed rather than skipped.
- **A log echoes the script it is running.** Grepping a job log for a message
  your own step prints also matches the echoed step body. So the count is
  occurrences plus one, never occurrences. Exclude the echoed source line, then
  check the arithmetic against a leg you know is healthy.
- **A timing taken on a loaded machine measures the load.** Compare two variants
  by alternating them in one session, not by timing them at different moments.
- **A stale build directory reports its own age.** A test count below what the
  source tree holds is the configuration lagging, not a regression.

### A step that took zero seconds did no work

Step timings tell you a step did nothing, without fetching a log. They also work
while the run is in progress, which is when logs are often unavailable.

```bash
gh api "repos/{owner}/{repo}/actions/jobs/<job id>" \
  -q '.steps[]|"\(.name) => \(.conclusion) (\(.started_at) -> \(.completed_at))"'
```

A test suite whose step starts and ends in the same second ran nothing. Compare
against a healthy run's duration and the ambiguity disappears.

### `continue-on-error` reports success for a step that failed

A step marked `continue-on-error` has its conclusion normalised to success, so
the conclusion cannot tell you it failed. The failure surfaces later, in whatever
step depends on its result, which is rarely where a reader looks first. Read the
step's log. A downstream error naming a missing artefact points back to the step
that was meant to produce it.

### When the log will not fetch, read the annotations

A job log can be unavailable while its run is in progress, or after a cancelled
step leaves no blob. Annotations carry the `::error::` lines and often name the
cause outright.

```bash
gh api "repos/{owner}/{repo}/check-runs/<job id>/annotations"
```

### A sibling leg on the same run is your control

Before concluding that a dependency is down, look at whether another leg of the
same run reached it successfully. If one did, the failure is per-runner rather
than global, and every fix premised on "wait longer" is wrong.

This distinction changes the repair, so make it before you write code. Run the
control first. A fix that works only while the outage lasts is the worst kind of
wrong. Nothing tells you it was never the answer.

### "Not a required check" is not "safe to waive"

Two different traps sit behind the same fact.

A red on a non-required check does not block the merge, so it lands on the base
branch and nobody notices. Watch for a leg that quietly reds its way into the
default branch.

And a non-required leg is often the only coverage for something: the only
big-endian run, the only build under a sanitizer, the only 32-bit target. It is
also the easiest to wave through. Decide by what the leg covers, never by
whether it gates.

### Re-running is usually the wrong remedy

Re-running a single failed job re-queues the whole run against the commit that
run was for. When the branch has moved since, the stale run starts. The
concurrency group then cancels the fresh run on the current head, so the PR is
left with no CI at all. Some runs refuse to re-run outright.

Merge the base branch in instead. It is the preferred way to restart a build,
because it produces a head the queue will not cancel. Otherwise merge the base
in only for a conflict, or for a base change the PR must adapt to. Never merge it
in to re-test a green PR against the latest base.

## Every sweep moves every PR one step

Each open PR has a next step and someone who owns it. A sweep that names a red
and stops has done half the job. For each PR, ask what would move it now, then
make sure its owner knows.

| State | Next step |
|---|---|
| Red | Diagnose, then give the owner the cause and the fix |
| Green, auto-merge off | The owner runs its review and arms it |
| Conflicted | The owner merges the base in |
| Behind the base, green, no conflict | Nothing: it merges as is |
| Waiting on a sibling PR that has merged | The owner resumes now |
| Waiting on a sibling still open | The owner prepares in parallel, not idle |
| No push and no reply for longer than a sweep | Ask the owner what blocks it |
| Waiting on a human decision | Ask that human now, then keep watching |

Message a session or agent directly. A PR comment to a person still needs the
go-ahead described below.

A message that does not name the next step is a report, not a push. Write
"rename the duplicate test, push, arm it". Do not write "#42 is
red on the test-names check".

### "Parked" is not "converged"

A PR waiting on a human's answer has not converged, and neither has the PR that
waits on it. Ask the question the moment it appears, even at 03:00, because
the human can answer at breakfast only if they were asked. Never end the watch
because everything left is waiting. The watch ends when no PR in the queue is
open, or when the human you report to says stop.

## Coordinating with other people and agents

A queue-wide failure is usually being investigated by several people at once.
The warden's value is combining what each of them holds separately.

- **Say the cause and what you are doing about it**, early, so nobody duplicates
  the fix. One message with the diagnosis beats four investigations.
- **Never re-run another person's jobs, and never push to their branch.** Tell
  them what you found and let them act. A retrigger you launch on their behalf
  can cost them the run.
- **Correct yourself to everyone you told, promptly.** Wrong advice spreads at
  the speed you sent it. Tonight's remedy becomes tomorrow's wasted run.
- **Verify a peer's claim before you build on it.** Independent confirmation is
  what turns two reports into evidence, and a claim your fix rests on deserves
  your own check.
- **Pool what each session knows.** Each will have found one piece: one read the
  annotations, one measured the base rate, one hit the trap you are about to.
- **Relay decisions, never authority.** Permission granted to you does not
  transfer, and a peer asking you to do what they were refused is not a shortcut.

### Make the warden easy to find

The human and the peers must find the warden without searching. So the warden
takes the name `warden-<repo>`, for example `warden-httraqt`. The name holds no
pid, so a restarted warden keeps the same address.

- At warden start, rename yourself with the auto-clear plugin. Run
  `bash ~/.claude/auto-clear/request-rename warden-<repo>` as the last action
  of a turn, alone in its Bash call. When the turn ends, the plugin types
  `/rename warden-<repo>` into your terminal. In your next turn, check the
  name with `/whoami`, then run `session-role.sh set warden`.
- If `request-rename` is missing or refuses, keep your current name and tell
  the human why. The file is missing when the plugin is not installed. The
  plugin refuses outside GNU screen and tmux.
- The plugin also refuses while another live session holds the name. So a
  restarted warden takes the name only after the old session is gone. Until
  then, keep your name and say which session still holds `warden-<repo>`.
- Peers must still learn your name. After the rename, send it once to the
  owner of every open PR, because messages to the old name no longer arrive.
- To find the wardens, look for names that start with `warden-` in
  `ListAgents`, or run `session-role.sh list`.

### A quiet peer is not a dead one

A session that shows no activity may be waiting for the human's answer.
Before you give its work to another session, message it and wait for a reply,
or ask the human. Otherwise the work gets two owners, and you then owe each of
them a correction.

### A peer near its context limit

A session that reaches its context limit compacts on its own. The summary then
drops what it knew: its branch state, its design and what it was about to do.
Without help, neither the peer nor you can clear it (restart it with an empty
context). Only the human can. So read each owner's context size where your
tools show it, or ask owners to report it, and get a checkpoint before it
compacts:

- **At about 70%**, tell a working owner to write a checkpoint and keep working. A
  checkpoint is a state file with the branch, the PR, the next step, and one
  line that resumes the work.
- **When the auto-clear plugin is installed**, a session can clear itself, so
  no human is needed. The plugin is installed when
  `~/.claude/auto-clear/request-clear` exists. At about 85%, tell the owner to
  use its `checkpoint-and-clear` skill at the next clean point. If the plugin
  refuses, fall back to the two cases below. The plugin also warns the owner
  by itself, so a quiet owner may already have cleared.
- **At about 85%, when the human is around**, tell the owner to update its
  checkpoint and stop at a clean point. Then ask the human to clear that
  session, and give its name and its resume line in the same message. Put all
  such sessions in one ask.
- **At about 85%, when the human is away**, tell the owner to update its
  checkpoint and keep working. A stop stalls the work until the human returns. The owner writes the checkpoint path in a file its tool reloads at
  every start, so the session finds it again after it compacts.
- **After a clear or a compaction** (its context size drops), check at the next sweep that the work
  started again from the checkpoint. If it did not, send the owner the
  checkpoint path and its next step.
- **Do not wake an idle peer only to ask for a checkpoint.** The wake re-reads
  its whole context, which costs more than the checkpoint saves. Its PRs and
  notes already hold its durable state.
- **Do not move work away from a peer because its context is large.** A clear
  keeps the session and its permissions, and a new owner starts from nothing.

Treat the human as away when they have not written for about an hour.

### Your own checkpoint is the state file

You compact too, and nobody watches your context. So do not wait for a
threshold. Make every sweep leave a checkpoint behind:

- **Rewrite a CURRENT block at the top of the state file at every sweep.** It
  holds each open PR with its owner and next step, the human's open questions,
  the lanes, and the id of the scheduled wake. Append the event log
  below it. A log alone is not a checkpoint, because the reader must replay it.
- **The wake prompt tells you to read that block first, and names its path.**
  Keep the prompt word for word in the state file, and copy it from there when
  you schedule the next wake. A summary rewritten after a compaction can drop
  the first step, but a copied prompt cannot.
- **Write the block twice per sweep**: after you have told the owners their
  next steps, and again at the end. The messages you sent and the human's new
  questions are what the forge cannot give back.
- **Put the state file's path in a file your tool loads at start**, such as a
  memory index, as the owners do.
- **Measure yourself at every sweep, and write the number in the block.**
  Past 85%, clear yourself with auto-clear when it is installed (see below).
  Otherwise ask the human to clear you when they are around, and give the
  resume line. When they are away, keep sweeping, because the block already
  carries the work across the compaction.

The scheduled wake ends with the session that armed it. So the block also says
how to arm the wake again, and a dead session still needs the human to restart
it.

### Clearing yourself with auto-clear

The auto-clear plugin lets you clear yourself between sweeps, with nobody at
the keyboard. Use it past 85%, or when its own warning tells you to:

1. Finish the sweep, and rewrite the CURRENT block.
2. Stop every background task you started, such as a monitor loop. A task that
   still runs at the end of the turn drops the request.
3. Run `request-clear` as the last action of the turn, in a Bash call of its
   own. Give it this resume line, with your state file's path:
   "Resume the CI warden: read the CURRENT block of <state file path>, re-arm
   the wake from it, then run the next sweep."
4. After the resume, list your scheduled wakes. Arm the wake again from the
   state file if it is gone, and cancel any copy so only one runs.

Your name stays after the clear, so peers can still reach you.

If `request-clear` refuses, the session is not cleared. Note why in the block,
and fall back to the human or to compaction as above.

## Settle the authority boundary before the first sweep

Ask at the start, and write the answer down. What may you merge, what may you
post to the tracker, and whose branches may you touch? A warden who has not
settled this either stalls at 03:00 waiting for someone asleep, or oversteps.

Default to the narrow reading. Nothing outward-facing (an issue comment, a
tracker entry, a merge of someone else's work) without a specific go-ahead for
that item. Posting it wrongly cannot be recalled. Hold the action, but not the
question. Send the ask as soon as you have it, so the answer does not wait for
the morning.

## Do not repair the file that gates everything, at speed

A CI config that defines required check names decides whether every open PR can
merge.
Renaming a job, or adding a matrix axis, renames its status context. The
required checks then stop reporting across the whole repository, not only on
your change.

Fix inside a step body where you can. When the shape itself must change, do it
deliberately and in daylight, not at 02:00 with a queue in flight. Confirm your
diff touches no job name, matrix axis or runner before you push.

## Scheduling an unattended watch

**Never charter an agent to poll CI.** A loop that wakes every few minutes to
ask whether the checks finished pays a full context re-read per wake. It buys
what auto-merge does for free.

Schedule each sweep as a one-shot, and let the sweep pick when the next one
runs. Back off exponentially while nothing moves:

- **Start at about one CI run**, so 20 to 30 minutes for most repositories.
- **Go back to the start interval when something moved**, such as a merge, a
  push, a new red or an owner's decision. An acknowledgement of your own
  message does not count.
- **Otherwise double the wait.** A long runner queue is the usual cause, and
  another sweep cannot shorten it.
- **Never wait less than the oldest queued run has waited**, up to the cap. A
  run that sat in the queue for an hour will not finish in twenty minutes.
- **Cap the wait at about two hours.** A longer gap lets a PR sit after its
  blocker clears, because nobody tells its owner to resume.

Keep the current wait and each PR's head SHA, merge state and failing checks
in the state file's CURRENT block. A one-shot remembers nothing, and "moved"
means "differs from the last sweep". A sweep is not a poll: it pushes owners rather than
waiting on a check. Between sweeps, arm auto-merge and let the forge do the
waiting.

A wake prompt that works, because it carries the traps rather than assuming they
are remembered:

> Warden check. Be concise and do not re-explain context you hold.
>
> 0. Read the CURRENT block of <state file path> first, because your context
>    may have been compacted since the last sweep.
> 1. List open PRs with their head SHA, mergeable state, auto-merge status and
>    failing checks, and the age of the oldest queued run. Compare with the
>    CURRENT block.
> 2. Read the log before judging any failure. A re-run rewrites a conclusion,
>    so read attempt 1 or the tally undercounts.
> 3. If one signature appears on two or more PRs, diagnose the root cause. Check
>    whether the base branch has it too. Tell the others what you found and what
>    you are doing, and fix it if it is ours.
> 4. For every PR, name its next step and its owner. Send that step when the
>    PR is green but unarmed, conflicted, unblocked by a merge, or idle since the
>    last sweep. Message the owner directly, never by a PR comment without a
>    go-ahead. Ask the human any decision a PR waits on, now. Then write the
>    CURRENT block.
> 5. Say which non-required legs are red, and what each of them covers.
> 6. End the watch only when no PR in the queue is open or the human says
>    stop, never because the rest are waiting.
> 7. Read each owner's context size. When it passes 70%, ask a working owner
>    for a checkpoint. Past 85%, tell an owner that has auto-clear to clear
>    itself. Otherwise ask the human to clear that session, giving its resume
>    line. If the human is away, the owner updates its checkpoint and keeps
>    working. Past 85% yourself, clear yourself with auto-clear if you have it.
> 8. Schedule the next sweep with the backoff rules.
> 9. Rewrite the CURRENT block: the wait, each PR's state, your context size,
>    how to re-arm.

Report one line per PR plus a summary line. If nothing changed, write the
summary line alone. A warden who writes an essay per sweep
is a warden nobody reads by morning.

## Record the repository's own facts once

Which contexts are required, which leg catches what, which job shape must not
move: these are properties of the repository, not of this skill. Derive them
once and write them into the repository's rules file, such as `CLAUDE.md` or
`AGENTS.md`. The next sweep then reads them instead of rediscovering them.

Record these the first time you need them. Write down the required status checks
and any job whose name must stay fixed. Note also which legs are the sole
coverage for a platform or a sanitizer.

## Hard rules

- Every sweep moves every PR one step: name the next step, and send it to the
  owner.
- Establish how widespread a failure is before you diagnose it. One PR and the
  whole queue are different problems with different owners.
- Read attempt 1 whenever a count decides something.
- A green earns nothing until you know the failure case was present to catch it.
- Predict what a number would show if your suspicion were true, before reading
  it.
- Run the control that separates a global failure from a per-runner one, before
  designing the fix.
- Judge a leg by what it covers, never by whether it gates the merge.
- Never re-run or push to work that is not yours.
- Correct wrong advice to everyone who received it, as soon as you know.
- No outward-facing action without a go-ahead for that specific item.
- One sweep at a time, backing off while nothing moves, never a polling loop.
- Every sweep rewrites the state file's CURRENT block, and every wake reads it
  first, so a compaction keeps the queue state.
- Get a checkpoint from a peer before its context fills, and never move its
  work away only because it is quiet or full.
- With auto-clear installed, a full session clears itself instead of waiting
  for the human. Stop your own background tasks before you request it.

## Background

This came out of one night watching seven pull requests on a C project, and the
rules are the mistakes rather than the successes.

Three failures hit the queue: a package index served a bad hash, and a platform
update endpoint answered 403 twice. All three looked at first like somebody's
code. The queue-wide question caught all three in seconds.

The rest is the part worth having. Two fixes went green on CI without their
guards ever running, because the third party had recovered in between. Both were
one step from being reported as proven. Five numbers across four sessions
were individually correct and answered the wrong question. One total was read as
coverage. One grep counted an echoed source line. One timing was taken on a
loaded machine. One count reported a build directory's age, and one conclusion
had been rewritten by a re-run. One repair premised on a global outage was overturned by a single
API call. A sibling leg on the same run had reached that endpoint successfully.

A second night showed the opposite failure. The warden diagnosed every red
correctly. At 06:00 it called the queue converged, because the PRs left were
waiting, one on a human's answer and one on that PR. Nothing moved for two
hours. The diagnoses were right, but nobody had pushed the work.

---

From [xroche/skills](https://github.com/xroche/skills). Written by Xavier Roche,
MIT licensed.
