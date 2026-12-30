#!/bin/bash
# The auto-clear hook, dispatched on hook_event_name:
#   PostToolUse   nudge the model past a threshold; confirm a request-clear or request-rename call
#   Stop          arm a confirmed request and start fire.sh in the background
#   SessionStart  (source "clear", async rewake) resume from the checkpoint
# It never fails the tool call or the turn: errors are logged and swallowed.
set -euo pipefail
command -v jq >/dev/null && command -v flock >/dev/null || exit 0

AC_ME=hook
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

input=$(cat)
q() { jq -r "$1 // empty" <<<"$input" 2>/dev/null || true; }
event=$(q .hook_event_name)
sid=$(q .session_id)
agent=$(q .agent_id)
pid=$(ac_pid) || exit 0
key=$(ac_key "$pid")
req=$(ac_req "$key")

# Only additionalContext reaches the model; systemMessage reaches only the user.
say_model() {
    jq -nc --arg e "$event" --arg c "$1" '{hookSpecificOutput: {hookEventName: $e, additionalContext: $c}}'
}
say_user() { jq -nc --arg m "$1" '{systemMessage: $m}'; }

# The script that made the request: request-clear or request-rename.
what() {
    local a
    a=$(ac_get "$req" action)
    echo "request-${a:-clear}"
}

# Is $1 a call of request-clear or request-rename by one of its own paths, as the first word after bash?
# Return 2 for such a call with another command or --path in it: a second command could print a token.
is_request_cmd() {
    local c=$1 p f r paths=()
    c=${c#"${c%%[![:space:]]*}"}
    for p in "$AC_LINK" "$AC_RENAME_LINK" "$AC_BIN/request-clear" "$AC_BIN/request-rename" \
        ${CLAUDE_PLUGIN_ROOT:+"$CLAUDE_PLUGIN_ROOT/bin/request-clear" "$CLAUDE_PLUGIN_ROOT/bin/request-rename"}; do
        paths+=("$p" "$(ac_shell_path "$p")")
    done
    for p in "${paths[@]}"; do
        for f in "$p" "'$p'" "\"$p\"" "$(printf %q "$p")"; do
            case $c in "bash $f" | "bash $f"[[:space:]]*) ;; *) continue ;; esac
            r=${c#"bash $f"}
            r=${r#"${r%%[![:space:]]*}"}
            case $c in *';'* | *'&'* | *'|'* | *$'\n'* | *"\$("* | *"\`"*) return 2 ;; esac
            case $r in --path*) return 2 ;; esac
            return 0
        done
    done
    return 1
}

# Print "fg" for a foreground Bash run of a request script whose stdout holds the token hashed as $1,
# "bg" if backgrounded, "mixed" if the command held more than the call.
ran_request() {
    local t r=0 hit=""
    [ "$(q .tool_name)" = Bash ] || return 0
    is_request_cmd "$(q .tool_input.command)" || r=$?
    [ "$r" != 1 ] || return 0
    if [ "$(q .tool_input.run_in_background)" = true ]; then
        echo bg
        return
    fi
    for t in $(jq -r '.tool_response.stdout // "" | tostring' <<<"$input" | command grep -o 'token=[0-9a-f]*' || true); do
        [ "$(ac_hash "${t#token=}")" != "$1" ] || hit=1
    done
    [ -n "$hit" ] || return 0
    if [ "$r" = 2 ]; then echo mixed; else echo fg; fi
}

# What the model is told once after a failed or cancelled request (the request is in $req.last).
failed_note() {
    local rc name
    rc=$(ac_get "$req.last" rc)
    name=$(ac_get "$req.last" name)
    if [ "$(ac_get "$req.last" action)" = rename ]; then
        if [ "$rc" = 8 ]; then
            echo "auto-clear typed nothing: the user has a draft in the input box. The session keeps its name. Ask the user to type /rename $name."
        else
            echo "auto-clear could not rename this session to $name (injector exit $rc, see $AC_DIR/auto-clear.log). The session keeps its name: say so."
        fi
    elif [ "$rc" = 8 ]; then
        echo "auto-clear typed nothing: the user has a draft in the input box. Ask the user to type /clear."
    elif [ "$rc" = 7 ]; then
        echo "auto-clear cancelled the clear: the session went on after request-clear (new input, another tool call, or a reply), so the checkpoint misses it. Nothing was submitted. Finish that, update the checkpoint, then run request-clear again as your last action."
    elif [ "$rc" = 9 ]; then
        echo "auto-clear typed nothing: this session runs in GNU screen and prompt suggestions are not turned off, so a suggestion would look like a draft. Ask the user to add \"promptSuggestionEnabled\": false to $(ac_shell_path "$AC_CLAUDE/settings.json"), then run request-clear again."
    else
        echo "auto-clear could not type /clear into this session (injector exit $rc, see $AC_DIR/auto-clear.log). Ask the user to type /clear."
    fi
}

post_tool_use() {
    local state token level pct prev msg cp ran at w
    if [ -r "$req" ]; then
        ac_lock "$key" || return 1
        state=$(ac_get "$req" state)
        token=$(ac_get "$req" token_hash)
        ran=""
        [ "$state" != requested ] || [ -z "$token" ] || ran=$(ran_request "$token")
        if [ -n "$ran" ]; then
            w=$(what)
            # A subagent's hook carries the parent's session id, but an agent_id too.
            if [ -n "$agent" ]; then
                rm -f "$req"
                ac_log "dropped request from subagent $agent pid=$pid"
                say_model "$w was cancelled: only the main session may ask for it. Report back to your caller instead."
            elif [ "$ran" = mixed ]; then
                rm -f "$req"
                ac_log "dropped request run with another command pid=$pid"
                say_model "$w was cancelled: run it alone, as bash <path> <argument>, with no ; & | \$( or backtick in the command."
            elif [ "$ran" = bg ]; then
                rm -f "$req"
                ac_log "dropped backgrounded request pid=$pid"
                say_model "$w was cancelled: run it in the foreground, as the last action of your turn."
            elif [ -z "$(q .tool_use_id)" ]; then
                ac_set "$req" '{"no_tool_id": true}'
                ac_log "no tool_use_id in PostToolUse pid=$pid: not confirmed"
            else
                ac_set "$req" "$(jq -nc --arg s "$sid" --argjson t "$(ac_now)" --arg u "$(q .tool_use_id)" '{state: "confirmed", session_id: $s, confirmed_at: $t, tool_use_id: $u}')"
                ac_log "confirmed pid=$pid sid=$sid"
            fi
            return
        fi
        at=$(ac_get "$req" requested_at)
        if [ "$state" = requested ] && [ $(($(ac_now) - ${at:-0})) -gt 120 ]; then
            rm -f "$req"
            ac_log "dropped unconfirmed request pid=$pid"
        fi
        if [ "$state" = failed ] && [ -z "$agent" ]; then
            mv -f "$req" "$req.last"
            say_model "$(failed_note)"
            return
        fi
        exec 9>&-
    fi
    [ -z "$agent" ] || return 0
    ac_refresh_link

    pct=$(bash "$AC_BIN/context-pct.sh" "$(q .transcript_path)" 2>/dev/null) ||
        pct=$(bash "$AC_BIN/context-pct.sh" "$sid" 2>/dev/null) || return 0
    level=0
    [ "$pct" -lt "$AC_NUDGE" ] || level=1
    [ "$pct" -lt "$AC_URGENT" ] || level=2
    [ "$level" -gt 0 ] || return 0
    # Once per level, per session id; /clear starts a new id.
    mkdir -p "$AC_DIR/nudge"
    prev=$(cat "$AC_DIR/nudge/$sid" 2>/dev/null || echo 0)
    [ "$level" -gt "$prev" ] || return 0
    echo "$level" >"$AC_DIR/nudge/$sid"

    cp=$(ac_checkpoint_of "$key")
    msg="auto-clear: context is at $pct% of the auto-compact window."
    if ac_terminal "$pid" >/dev/null; then
        if [ "$level" = 2 ]; then
            msg+=" This is urgent: do it before any other work."
        else
            msg+=" Finish the step in hand, but do not start a new one."
        fi
        msg+=" Use the checkpoint-and-clear skill: write your checkpoint to \"$cp\", then run as your last action, in the foreground: bash $(ac_shell_path "$AC_LINK") \"<one-line resume instruction>\". The session is then cleared and resumed from the checkpoint. Do not ask the user."
    else
        msg+=" Write your checkpoint to \"$cp\", then ask the user to type /clear. This session is not in GNU screen or tmux, so it cannot clear itself."
    fi
    ac_log "nudge level=$level pct=$pct pid=$pid sid=$sid"
    say_model "$msg"
}

# Arm the confirmed request and start fire.sh, detached.
arm() {
    ac_set "$req" "$(jq -nc --argjson t "$(ac_now)" --arg tp "$(q .transcript_path)" '{state: "armed", armed_at: $t, transcript: $tp}')"
    ac_log "armed pid=$pid sid=$sid"
    setsid nohup bash "$AC_BIN/fire.sh" "$pid" "$key" "$(ac_get "$req" token_hash)" \
        >>"$AC_DIR/auto-clear.log" 2>&1 </dev/null &
}

# Block the stop once, telling the model $1.
block() { jq -nc --arg r "$1" '{decision: "block", reason: $r}'; }

stop() {
    local n at cp age state why line w
    [ -r "$req" ] || return 0
    ac_lock "$key" || return 1
    state=$(ac_get "$req" state)
    # A turn without a tool call still hears about a failed or cancelled request.
    if [ "$state" = failed ] && [ -z "$agent" ]; then
        mv -f "$req" "$req.last"
        block "$(failed_note)"
        return 0
    fi
    # Run in a compound command, a request script prints its token but is never confirmed.
    if [ "$state" = requested ]; then
        if [ "$(ac_get "$req" action)" = rename ]; then
            line="$(ac_shell_path "$AC_RENAME_LINK") $(ac_get "$req" name)"
        else
            line="$(ac_shell_path "$AC_LINK") \"$(ac_get "$req" resume | sed 's/[\\"$`]/\\&/g')\""
        fi
        why=$(ac_get "$req" no_tool_id)
        rm -f "$req"
        ac_log "unconfirmed request at stop pid=$pid"
        if [ "$why" = true ]; then
            block "auto-clear: this Claude Code version does not report tool ids, so auto-clear cannot confirm requests. Ask the user to type /clear."
            return 0
        fi
        block "auto-clear: the request was not confirmed, so nothing will be typed. Run it on its own, as one Bash call: bash $line"
        return 0
    fi
    [ "$state" = confirmed ] || return 0
    [ "$(ac_get "$req" session_id)" = "$sid" ] || {
        ac_log "stale request pid=$pid for another session id"
        rm -f "$req"
        return 0
    }
    at=$(ac_get "$req" confirmed_at)
    if [ $(($(ac_now) - ${at:-0})) -gt "$AC_CONFIRM_TTL" ]; then
        w="Update the checkpoint, then run request-clear"
        [ "$(ac_get "$req" action)" != rename ] || w="Run request-rename"
        rm -f "$req"
        ac_log "expired confirmed request pid=$pid"
        block "auto-clear dropped the request: it waited too long. $w again as your last action."
        return 0
    fi
    # A rename loses no context, so arm it even if the session went on.
    if [ "$(ac_get "$req" action)" = rename ]; then
        arm
        say_user "auto-clear: /rename $(ac_get "$req" name) will be typed into this terminal in a few seconds. Do not type."
        return 0
    fi
    if ! why=$(ac_request_holds "$(q .transcript_path)" "$(ac_get "$req" tool_use_id)"); then
        rm -f "$req"
        ac_log "request no longer ends the session pid=$pid ($why)"
        block "auto-clear cancelled the clear: request-clear must be your last action, alone in its message, with no new input after it ($why). Update the checkpoint, then run request-clear again."
        return 0
    fi
    # A background task's result would land in the cleared context.
    n=$(q '.background_tasks | length')
    if [ "${n:-0}" -gt 0 ]; then
        rm -f "$req"
        ac_log "dropped: $n background tasks pid=$pid"
        # A second block in a row would loop while a task never ends.
        if [ "$(q .stop_hook_active)" = true ]; then
            say_user "auto-clear dropped the clear request: $n background task(s) still run. Type /clear yourself once they end."
            return 0
        fi
        block "auto-clear dropped the request: $n background task(s) still run, and a result would arrive after the clear. Wait for them, or stop them, then update the checkpoint and run request-clear again."
        return 0
    fi
    cp=$(ac_get "$req" checkpoint)
    age=$(($(ac_now) - $(stat -c %Y "$cp" 2>/dev/null || echo 0)))
    if [ "$age" -gt "$AC_CHECKPOINT_AGE" ]; then
        rm -f "$req"
        ac_log "checkpoint too old at arm pid=$pid age=$age"
        block "auto-clear dropped the request: the checkpoint $cp is too old or gone. Update it, then run request-clear again as your last action."
        return 0
    fi
    arm
    say_user "auto-clear: /clear will be typed into this terminal in a few seconds, then the session resumes from its checkpoint. Do not type."
}

# Async with asyncRewake: exit 2 turns stderr into a new turn with no typing.
session_start() {
    local state sent cp resume body
    [ "$(q .source)" = clear ] || return 0
    [ -r "$req" ] || return 0
    ac_lock "$key" || return 0
    state=$(ac_get "$req" state)
    # A /clear never resumes a rename. Drop one not yet fired, because it waits on the old sessionId.
    if [ "$(ac_get "$req" action)" = rename ]; then
        case $state in confirmed | armed | requested) rm -f "$req" ;; esac
        return 0
    fi
    # The mark is touched just before our Enter; a draft may have delayed it well past fired_at.
    sent=$(stat -c %Y "$req.sent" 2>/dev/null || echo 0)
    cp=$(ac_get "$req" checkpoint)
    if [ "$state" != fired ] || [ $(($(ac_now) - sent)) -gt "$AC_FIRE_TTL" ]; then
        # A /clear we did not send: drop the request silently.
        ac_set "$req" '{"state":"cancelled"}'
        mv -f "$req" "$req.last"
        ac_log "manual /clear pid=$pid cancelled state=$state"
        return 0
    fi
    # The loop guard counts the clear now: fire.sh may still be waiting for the new sessionId.
    ac_note_clear "$key" "$(ac_get "$req" fired_at)"
    # One shot: consume the request before handing it over.
    ac_set "$req" "$(jq -nc --arg s "$sid" --argjson t "$(ac_now)" '{state: "done", new_session_id: $s, done_at: $t}')"
    mv -f "$req" "$req.last"
    rm -f "$req.sent"
    resume=$(ac_get "$req.last" resume)
    body=$(head -c 12000 "$cp" 2>/dev/null || echo "(checkpoint $cp is unreadable)")
    ac_log "resumed pid=$pid new sid=$sid"
    printf '%s\n' "auto-clear: this session was cleared to free context. Resume the work from the checkpoint below (file: $cp). Do not redo what it marks done. Resume instruction: $resume

$body" >&2
    return 2
}

# Only SessionStart may write to stderr: its stderr is the resume turn.
mkdir -p "$AC_DIR"
rc=0
case $event in
PostToolUse) post_tool_use 2>>"$AC_DIR/auto-clear.log" || ac_log "error in $event pid=$pid (ignored)" ;;
Stop) stop 2>>"$AC_DIR/auto-clear.log" || ac_log "error in $event pid=$pid (ignored)" ;;
SessionStart) session_start || rc=$? ;;
esac
[ "$rc" = 2 ] || rc=0
exit "$rc"
