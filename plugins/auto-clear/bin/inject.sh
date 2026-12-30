#!/bin/bash
# Type /clear into the GNU screen window or tmux pane that holds a Claude Code
# session, then optionally paste a continuation prompt. With --rename NAME, type /rename NAME instead.
# Usage: inject.sh [--mark FILE] [--key KEY] [--tool-use ID --transcript FILE] [--rename NAME] <claude-pid> <expected-sessionId> [text | file]
# --mark FILE is touched just before the Enter that runs /clear.
# --key KEY is the pid and start time (ac_key) the process must still have.
# --tool-use ID arms it: the clear is cancelled once that call no longer ends the session in --transcript,
# or when the session turns busy after it was seen idle.
# It types only into a provably empty input box, and removes its own command when it cannot press Enter.
# Exit: 0 ok, 2 usage or no provable terminal or the terminal changed,
# 3 session moved (pid reused or gone, or sessionId changed) before the command was
# sent, 4 never idle, 5 /clear did not take (for a rename: the name did not change), 6 the continuation did not start a turn,
# 7 cancelled: the session went on after the request, 8 the user kept a draft in the input box,
# 9 GNU screen with prompt suggestions not turned off.
set -euo pipefail

AC_ME=inject
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

mark=""
key=""
tool_use=""
log=""
name=""
rename=false
while :; do
    case ${1:-} in
    --mark) mark=${2:?--mark needs a file} ;;
    --key) key=${2:?--key needs a key} ;;
    --tool-use) tool_use=${2:?--tool-use needs an id} ;;
    --transcript) log=${2-} ;;
    --rename)
        rename=true
        name=${2-}
        ;;
    *) break ;;
    esac
    shift 2
done
pid=${1:?usage: inject.sh [--mark FILE] <pid> <sessionId> [text|file]}
expect=${2:?usage: inject.sh [--mark FILE] <pid> <sessionId> [text|file]}
text=${3:-}
clear_timeout=${AUTOCLEAR_CLEAR_TIMEOUT:-60}
settle=${AUTOCLEAR_SCREEN_SETTLE:-0.2}
# Quiet seconds after a failed check: a screen command sent during a message only brings a new message.
backoff=${AUTOCLEAR_SCREEN_BACKOFF:-6}
# A draft in the box: look again this many times, this many seconds apart, then give up.
draft_tries=${AUTOCLEAR_DRAFT_TRIES:-10}
draft_wait=${AUTOCLEAR_DRAFT_WAIT:-12}
seen_idle=false
typed=false
sess=$AC_SESSIONS/$pid.json

die() {
    [ "$1" = 2 ] || ! $typed || untype
    ac_log "FAIL pid=$pid: $2"
    echo "inject: $2" >&2
    exit "$1"
}
field() { jq -r --arg k "$1" '.[$k] // empty' "$sess" 2>/dev/null || true; }

# Only two commands can be typed: /clear, or /rename with a checked name.
cmd=/clear
if $rename; then
    ac_valid_name "$name" || die 2 "refused name ${name:0:60}: it must match $AC_NAME_RE"
    [ -z "$text" ] || die 2 "a rename takes no continuation"
    cmd="/rename $name"
fi

[ -n "$key" ] || key=$(ac_key "$pid")
term=$(ac_terminal "$pid" || true)
# The socket path may hold spaces; the kind and the pane or window cannot.
kind=${term%% *}
target=${term#* }
sub=${target##* }
target=${target% *}
[ -n "$term" ] || die 2 "pid $pid is not inside a GNU screen window or tmux pane that provably holds it"
if [ "$kind" = tmux ]; then
    keys() { tmux -S "$target" send-keys -t "$sub" "$@"; }
    send_enter() { keys Enter; }
    send_cmd() { keys -l "$cmd"; }
    send_untype() {
        local bs=()
        for ((i = 0; i < ${#cmd}; i++)); do bs+=(BSpace); done
        keys "${bs[@]}"
    }
    # Dim text in an empty box is a hint or a suggested prompt, not a draft: drop it unless $2 is "raw".
    snap() {
        local dim=$'s/\033\\[(2|2;[0-9;]*|[0-9;]*;2)m[^\033]*//g; '
        [ "${2:-}" != raw ] || dim=""
        tmux -S "$target" capture-pane -e -p -t "$sub" 2>/dev/null |
            LC_ALL=C sed -E "$dim"$'s/\033\\[[0-9;]*m//g' >"$1"
    }
    # -p wraps the text in bracketed-paste markers, so a newline cannot submit early.
    paste_file() {
        tmux -S "$target" load-buffer -b auto-clear "$1"
        tmux -S "$target" paste-buffer -p -d -b auto-clear -t "$sub"
    }
else
    # Address the window by a title written to the session's own terminal, not by its number.
    tty=$(ac_tty "$pid") || die 2 "pid $pid has no terminal"
    # Screen shows no dim text, so a prompt suggestion would read as a draft.
    why=$(ac_suggestions_off "$pid") || die 9 "GNU screen, and $why"
    # Screen cuts titles and -p to 20 characters and -p matches a prefix, so the random part leads; letters only, never a window number.
    marker=$(od -An -N5 -tx1 /dev/urandom | tr -d ' \n' | tr 0-9 g-p)-autoclear
    old=$(tr '\0' '\n' <"/proc/$sub/cmdline" 2>/dev/null | head -n 1 || true)
    old=${old##*/}
    old=${old#-}
    old=$(printf '%s' "$old" | LC_ALL=C tr -d '\000-\037\177')
    title() { printf '\033k%s\033\134' "$1" >"$tty"; }
    # Screen reads the terminal and its command socket in no set order, hence the sleeps.
    scr() {
        title "$marker"
        sleep "$settle"
        screen -S "$target" -p "$marker" -X "$@"
        sleep "$settle"
        title "$old"
    }
    send_enter() { scr stuff $'\r'; }
    send_cmd() { scr stuff "$cmd"; }
    send_untype() {
        local del=""
        for ((i = 0; i < ${#cmd}; i++)); do del+=$'\177'; done
        scr stuff "$del"
    }
    snap() {
        scr hardcopy "$1"
        for _ in 1 2 3 4; do
            [ ! -s "$1" ] || return 0
            sleep 0.1
        done
        return 1
    }
    # stuff drops an argument over ~750 bytes, so paste from a private register.
    paste_file() {
        local w
        w=$(mktemp "${TMPDIR:-/tmp}/auto-clear-paste.XXXXXX")
        { printf '\033[200~' && cat -- "$1" && printf '\033[201~'; } >"$w"
        scr readreg z "$w"
        scr paste z
        rm -f -- "$w"
    }
fi

# Abort when the session is gone or someone else already cleared it.
same_session() {
    [ -r "/proc/$pid/environ" ] || die 3 "session $pid went away"
    [ "$(ac_key "$pid")" = "$key" ] || die 3 "pid $pid is now another process"
    [ "$(field sessionId)" = "$1" ] || die 3 "sessionId is no longer $1 (a /clear by hand?); no Enter sent"
}

# Stop for good: the turn's input is not in the checkpoint.
cancel() { die 7 "$1; no Enter sent"; }

# Does the request still end the session? Always true when not armed.
holds() { [ -z "$tool_use" ] || ac_request_holds "$log" "$tool_use" >/dev/null; }

# Once armed, a busy session after an idle one, or a request that no longer ends the session, cancels the clear.
armed_check() {
    local why
    [ -n "$tool_use" ] || return 0
    if [ "$1" = idle ]; then
        $seen_idle || ac_log "pid=$pid: idle after the arm"
        seen_idle=true
    elif $seen_idle; then
        cancel "a turn started after the arm"
    fi
    why=$(ac_request_holds "$log" "$tool_use") || cancel "the request no longer ends the session ($why)"
}

# Wait until status has read idle for AC_IDLE_STABLE seconds in a row.
wait_idle() {
    local since="" now start st
    start=$(ac_now)
    while :; do
        same_session "$1"
        st=$(field status)
        armed_check "$st"
        now=$(ac_now)
        if [ "$st" = idle ]; then
            [ -n "$since" ] || since=$now
            [ $((now - since)) -lt "$AC_IDLE_STABLE" ] || return 0
        else
            since=""
        fi
        [ $((now - start)) -lt "$AC_IDLE_TIMEOUT" ] || die 4 "never idle for ${AC_IDLE_STABLE}s within ${AC_IDLE_TIMEOUT}s"
        sleep 0.5
    done
}

# Is it still safe to press a key right now?
ready() {
    local st
    same_session "$1"
    st=$(field status)
    armed_check "$st"
    [ "$st" = idle ]
}

# Is the window or pane found at start still the one that holds the pid?
same_target() {
    [ "$(ac_terminal "$pid" || true)" = "$term" ] || die 2 "the window or pane of pid $pid changed; stopped typing"
}

# Print the text of the input box ($1 "raw" keeps dim text), the last "❯ " line between two rule lines, with its "  " continuation lines.
# Screen's hardcopy turns ─ to NUL and ❯ to "o". A trailing dot keeps trailing newlines.
box() {
    local d rc=1
    d=$(mktemp -d "${TMPDIR:-/tmp}/auto-clear-snap.XXXXXX")
    if snap "$d/s" "${1:-}"; then
        LC_ALL=C tr '\000' '\036' <"$d/s" | LC_ALL=C awk '
            function rule(x) { return x ~ /^(\342\224\200|\036)(\342\224\200|\036)(\342\224\200|\036)(\342\224\200|\036)/ }
            { l[NR] = $0 }
            END {
                for (i = 2; i < NR; i++) {
                    if (!rule(l[i - 1]) || l[i] !~ /^(\342\235\257|>|o)( |\302\240|\240|$)/) continue
                    for (j = i + 1; j <= NR && l[j] ~ /^  / && !rule(l[j]); j++) ;
                    if (j > NR || !rule(l[j])) continue
                    t = l[i]
                    sub(/^(\342\235\257|>|o)( |\302\240|\240)?/, "", t)
                    for (k = i + 1; k < j; k++) t = t "\n" substr(l[k], 3)
                    found = 1
                }
                if (!found) exit 1
                gsub(/[ \t]+\n/, "\n", t)
                sub(/[ \t]+$/, "", t)
                printf "%s.", t
            }' >"$d/b" && rc=0
        cat "$d/b"
    fi
    rm -rf -- "$d"
    return "$rc"
}

# Print "empty", "exact" (exactly $cmd), "ours" (text ending in $cmd), "draft" or "unknown" (no box seen); $1 as for box.
box_state() {
    local t
    t=$(box "${1:-}") || {
        echo unknown
        return
    }
    t=${t%.}
    case $t in
    "") echo empty ;;
    "$cmd") echo exact ;;
    *"$cmd") echo ours ;;
    *) echo draft ;;
    esac
}

# Wait for the box to settle, then read it.
settled_state() {
    sleep 0.3
    box_state "${1:-}"
}

# Remove the command we typed: one Backspace per character, only while the box ends with it.
untype() {
    local s
    typed=false
    [ -r "/proc/$pid/environ" ] && [ "$(ac_key "$pid")" = "$key" ] || return 0
    [ "$(ac_terminal "$pid" || true)" = "$term" ] || return 0
    for _ in 1 2 3; do
        s=$(settled_state)
        [ "$s" = exact ] || [ "$s" = ours ] || return 0
        ac_log "pid=$pid: removing the $cmd we typed"
        send_untype
    done
}

# A rename succeeds when the registry name moves to NAME after our Enter.
since0=$(field nameSince)
renamed() { [ "$(field name)" = "$name" ] && { [ -z "$since0" ] || [ "$(field nameSince)" != "$since0" ]; }; }
ac_log "start pid=$pid $kind $target $sub sid=$expect cmd=$cmd"
tries=0
drafts=0
while :; do
    wait_idle "$expect"
    ready "$expect" || continue
    same_target
    # Type only into a box seen empty: a draft is never touched.
    st=$(box_state)
    if [ "$st" != empty ]; then
        if [ "$st" = unknown ]; then
            tries=$((tries + 1))
            ac_log "pid=$pid: no input box seen (try $tries)"
            [ "$tries" -lt 5 ] || die 5 "the input box was never seen; nothing typed"
            sleep "$backoff"
        else
            drafts=$((drafts + 1))
            ac_log "pid=$pid: the input box holds a draft (look $drafts); nothing typed"
            [ "$drafts" -lt "$draft_tries" ] || die 8 "the input box kept a draft; nothing typed"
            sleep "$draft_wait"
        fi
        continue
    fi
    ready "$expect" || continue
    same_target
    typed=true
    send_cmd
    # A dropped batch leaves the box as it was: never press Enter on it. Dim text counts here.
    st=$(settled_state raw)
    if [ "$st" != exact ]; then
        tries=$((tries + 1))
        ac_log "pid=$pid: the input box does not read $cmd (try $tries)"
        untype
        [ "$tries" -lt 5 ] || die 5 "the input box never read $cmd; no Enter sent"
        # A message that dropped the keys makes the next look fail, and that look backs off.
        continue
    fi
    if ! ready "$expect"; then
        untype
        continue
    fi
    same_target
    [ -z "$mark" ] || touch "$mark"
    send_enter
    break
done
ac_log "sent $cmd pid=$pid"

if $rename; then
    t=0
    next=$(($(ac_now) + backoff))
    while ! renamed; do
        t=$((t + 1))
        [ "$t" -le $((clear_timeout * 2)) ] || die 5 "the registry name did not become $name"
        # Once the box has left our command, any later text there is the user's.
        if $typed; then
            st=$(settled_state raw)
            [ "$st" = exact ] || [ "$st" = unknown ] || typed=false
        fi
        # A dropped Enter leaves the command in the box: press it again.
        if $typed && [ "$(ac_now)" -ge "$next" ] && [ "$(field status)" = idle ]; then
            next=$(($(ac_now) + backoff))
            if [ "$(settled_state raw)" = exact ] && ! renamed; then
                same_session "$expect"
                same_target
                ac_log "pid=$pid: $cmd still in the box; Enter again"
                send_enter
            fi
        fi
        sleep 0.5
    done
    ac_log "renamed pid=$pid to $name"
    exit 0
fi

t=0
next=$(($(ac_now) + backoff))
while [ "$(field sessionId)" = "$expect" ]; do
    t=$((t + 1))
    if [ "$t" -gt $((clear_timeout * 2)) ]; then
        holds || cancel "the request no longer ends the session after the Enter"
        die 5 "sessionId did not change after /clear"
    fi
    # A dropped Enter leaves /clear in the box: press it again.
    if [ "$(ac_now)" -ge "$next" ] && [ "$(field status)" = idle ] && holds; then
        next=$(($(ac_now) + backoff))
        if [ "$(settled_state raw)" = exact ]; then
            # A new sessionId here means the first Enter worked: leave the loop.
            [ "$(field sessionId)" = "$expect" ] || continue
            same_session "$expect"
            same_target
            ac_log "pid=$pid: /clear still in the box; Enter again"
            send_enter
        fi
    fi
    sleep 0.5
done
typed=false
tool_use=""
new=$(field sessionId)
ac_log "cleared pid=$pid new sid=$new"
[ -n "$text" ] || exit 0

# The text may not end the bracketed paste early.
f=$(mktemp "${TMPDIR:-/tmp}/auto-clear-text.XXXXXX")
trap 'rm -f -- "$f"' EXIT
if [ -f "$text" ]; then cat -- "$text"; else printf '%s' "$text"; fi |
    LC_ALL=C sed $'s/\033\\[201~//g' >"$f"
wait_idle "$new"
paste_file "$f"
sleep 0.8
send_enter
t=0
while [ "$(field status)" != busy ]; do
    t=$((t + 1))
    [ "$t" -le 20 ] || die 6 "no busy status within 10s of the continuation"
    sleep 0.5
done
ac_log "continuation started pid=$pid sid=$new"
