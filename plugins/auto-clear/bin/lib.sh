#!/bin/bash
# Shared settings and helpers for the auto-clear scripts. Sourced, never run.
# shellcheck disable=SC2034 # the settings below are read by the sourcing scripts

AC_CLAUDE=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
AC_DIR=${AUTOCLEAR_DIR:-$AC_CLAUDE/auto-clear}
AC_CHECKPOINTS=${AUTOCLEAR_CHECKPOINTS:-$AC_DIR/checkpoints}
AC_SESSIONS=${AUTOCLEAR_SESSIONS:-$AC_CLAUDE/sessions}
AC_PROJECTS=${AUTOCLEAR_PROJECTS:-$AC_CLAUDE/projects}
# Opt-in: a status line script may cache its JSON here (see README).
AC_CONTEXT=${AUTOCLEAR_CONTEXT:-$AC_DIR/context}
AC_BIN=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)
# Stable paths to request-clear and request-rename, so a permission rule survives plugin updates.
AC_LINK=$AC_DIR/request-clear
AC_RENAME_LINK=$AC_DIR/request-rename
# Only these names can follow /rename, so no blank, slash or quote reaches the keys.
AC_NAME_RE='^[a-z0-9][a-z0-9-]{0,39}$'

# The auto-compact window, not the model's context size: hooks report 1M where
# the status line percentage is computed against about 400k.
AC_WINDOW=${AUTOCLEAR_WINDOW:-400000}
AC_NUDGE=${AUTOCLEAR_NUDGE:-70}
AC_URGENT=${AUTOCLEAR_URGENT:-85}
# A request below this is refused: a fresh context has nothing to clear.
AC_MIN_PCT=${AUTOCLEAR_MIN_PCT:-40}
# Loop guard: seconds between two clears, and a cap per window of seconds.
AC_MIN_GAP=${AUTOCLEAR_MIN_GAP:-900}
AC_MAX_CLEARS=${AUTOCLEAR_MAX_CLEARS:-3}
AC_MAX_WINDOW=${AUTOCLEAR_MAX_WINDOW:-10800}
AC_CHECKPOINT_AGE=${AUTOCLEAR_CHECKPOINT_AGE:-900}
# A confirmed request not armed within this many seconds expires.
AC_CONFIRM_TTL=${AUTOCLEAR_CONFIRM_TTL:-900}
# A fired request older than this is stale, so a later /clear does not resume it.
AC_FIRE_TTL=${AUTOCLEAR_FIRE_TTL:-300}
AC_IDLE_STABLE=${AUTOCLEAR_IDLE_STABLE:-3}
AC_IDLE_TIMEOUT=${AUTOCLEAR_IDLE_TIMEOUT:-600}
AC_LOCK_WAIT=${AUTOCLEAR_LOCK_WAIT:-10}
# Claude Code's managed settings; a knob for the tests.
AC_MANAGED=${AUTOCLEAR_MANAGED_DIR:-/etc/claude-code}

ac_now() { date +%s; }

ac_log() {
    mkdir -p "$AC_DIR"
    printf '%s %s %s\n' "$(date '+%F %T')" "${AC_ME:-auto-clear}" "$*" >>"$AC_DIR/auto-clear.log"
}

ac_get() { jq -r --arg k "$2" '.[$k] // empty' "$1" 2>/dev/null || true; }

# Merge a JSON object into a file, atomically.
ac_set() {
    local f=$1 patch=$2 tmp
    tmp=$(mktemp "$f.XXXXXX")
    if [ -r "$f" ]; then
        jq -c --argjson p "$patch" '. + $p' "$f" >"$tmp"
    else
        jq -nc --argjson p "$patch" '$p' >"$tmp"
    fi
    mv -f "$tmp" "$f"
}

ac_reg_field() { jq -r --arg k "$2" '.[$k] // empty' "$AC_SESSIONS/$1.json" 2>/dev/null || true; }

# Parent pid of a live process.
ac_ppid() {
    local s
    s=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
    awk '{print $2}' <<<"${s##*) }"
}

# The claude pid: CLAUDE_PID, else the nearest ancestor with a registry entry.
ac_pid() {
    local p=${CLAUDE_PID:-}
    if [ -n "$p" ]; then
        printf '%s\n' "$p"
        return
    fi
    p=$PPID
    while [ "${p:-0}" -gt 1 ]; do
        [ ! -r "$AC_SESSIONS/$p.json" ] || {
            printf '%s\n' "$p"
            return
        }
        p=$(ac_ppid "$p") || return 1
    done
    return 1
}

# A key that survives /clear and never matches a later process with the same pid.
ac_key() {
    local stat start
    stat=$(cat "/proc/$1/stat" 2>/dev/null || true)
    # starttime is field 22; the command name in field 2 may hold spaces.
    start=$(awk '{print $20}' <<<"${stat##*) }")
    printf '%s%s\n' "$1" "${start:+-$start}"
}

# Hex sha256 of a string: the request file keeps only this hash of its token.
ac_hash() { printf '%s' "$1" | sha256sum | awk '{print $1}'; }

# Does tool call $2 still end the main thread of transcript $1? Else print why not:
# "missing", "beside" (a parallel call), "work" (a later call), "input", or "reply" (an answer after a later note, such as a blocking Stop hook).
ac_request_holds() {
    local r
    if [ -z "$1" ] || [ -z "$2" ] || [ ! -r "$1" ]; then
        echo missing
        return 1
    fi
    # Line by line: a partial last line or a corrupt one is skipped, not fatal.
    r=$(tail -n 1000 "$1" | jq -rRn --arg id "$2" '
        # The auto-mode classifier logs its file reads as tool calls in the same message.
        def calls: [.message.content[]? | select(.type == "tool_use" and (.id | tostring | startswith("toolu_classifier_") | not))];
        # The harness asks for visible text after a silent turn; the answer to it is not a reply to a hook.
        def nudge: .isMeta == true and (.message.content | type == "string" and startswith("[Your previous response had no visible output"));
        def note: .type == "user" and (nudge | not) and (.message.content | type == "string" or (type == "array" and any(.[]; .type != "tool_result")));
        [inputs | fromjson? | objects | select(.isSidechain != true)] as $e
        | ([range(0; $e | length) | select($e[.].type == "assistant" and any($e[.] | calls[]; .id == $id))] | first) as $u
        | if $u == null then "missing" else
            $e[$u].message.id as $m | $e[$u + 1:] as $a
            | ([range(0; $a | length) | select($a[.] | note)] | first) as $n
            | if $m != null and any($e[] | select(.type == "assistant" and .message.id == $m) | calls[]; .id != $id) then "beside"
              elif any($a[]; .type == "assistant" and (calls | length > 0)) then "work"
              elif any($a[]; .attachment.type == "queued_command" or (note and .isMeta != true)) then "input"
              elif $n != null and any($a[$n + 1:][]; .type == "assistant") then "reply"
              else "ok" end
          end' 2>/dev/null) || r=unreadable
    [ "$r" = ok ] && return 0
    echo "${r:-unreadable}"
    return 1
}

# Add clear stamp $2 to the loop-guard history of key $1, once. Call it under ac_lock.
ac_note_clear() {
    local h=$AC_DIR/req/$1.history
    [ -n "$2" ] || return 0
    ! command grep -qxF -- "$2" "$h" 2>/dev/null || return 0
    printf '%s\n' "$2" >>"$h"
}

# Path $1 as the shell should read it: quoted, with a leading $HOME/ shown as ~/.
ac_shell_path() {
    # shellcheck disable=SC2088 # the ~ is text for the model, not expanded here
    case $1 in
    "$HOME"/*) printf '~/%q\n' "${1#"$HOME"/}" ;;
    *) printf '%q\n' "$1" ;;
    esac
}

ac_req() { printf '%s/req/%s.json\n' "$AC_DIR" "$1"; }
ac_checkpoint_of() { printf '%s/%s.md\n' "$AC_CHECKPOINTS" "$1"; }

# Serialize every state change on one session's request.
ac_lock() {
    mkdir -p "$AC_DIR/req"
    exec 9>"$AC_DIR/req/$1.lock"
    flock -w "$AC_LOCK_WAIT" 9
}

# Value of a variable in a live process's environment.
ac_env_of() { { tr '\0' '\n' <"/proc/$1/environ" || true; } 2>/dev/null | sed -n "s/^$2=//p"; }

# The /dev/pts path of a pid's controlling terminal, from tty_nr.
ac_tty() {
    local s nr maj min
    s=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
    nr=$(awk '{print $5}' <<<"${s##*) }")
    maj=$(((nr >> 8) & 0xfff))
    min=$(((nr & 0xff) | ((nr >> 12) & 0xfff00)))
    [ "$maj" -ge 136 ] && [ "$maj" -le 143 ] || return 1
    printf '/dev/pts/%s\n' $(((maj - 136) * 256 + min))
}

# Print "tmux <socket> <pane>" or "screen <sty> <window pid>" for the nearest multiplexer ancestor, or fail.
ac_terminal() {
    local tm sty spid="" tpid="" a=$1 w=$1 chain=" "
    tm=$(ac_env_of "$1" TMUX)
    sty=$(ac_env_of "$1" STY)
    [ -z "$sty" ] || spid=${sty%%.*}
    if [ -n "$tm" ]; then
        tpid=${tm#*,}
        tpid=${tpid%%,*}
    fi
    while :; do
        chain+="$a "
        w=$a
        a=$(ac_ppid "$a") || return 1
        [ "${a:-0}" -gt 1 ] || return 1
        if [ "$a" = "$spid" ]; then
            ac_screen_window "$sty" "$w"
            return
        fi
        if [ "$a" = "$tpid" ]; then
            ac_tmux_pane "${tm%%,*}" "$a" "$chain"
            return
        fi
    done
}

# The pane of server $2 on socket $1 whose pane_pid is in the pid chain $3.
ac_tmux_pane() {
    local out pp id
    [ "$(tmux -S "$1" display-message -p '#{pid}' 2>/dev/null || true)" = "$2" ] || return 1
    out=$(tmux -S "$1" list-panes -a -F '#{pane_pid} #{pane_id}' 2>/dev/null) || return 1
    while read -r pp id; do
        case $3 in *" $pp "*)
            printf 'tmux %s %s\n' "$1" "$id"
            return
            ;;
        esac
    done <<<"$out"
    return 1
}

# The window number is not trusted: inject.sh addresses the window by a title.
ac_screen_window() {
    local out
    out=$(screen -ls "$1" 2>/dev/null || true)
    command grep -qF "$1" <<<"$out" || return 1
    printf 'screen %s %s\n' "$1" "$2"
}

# Point the stable request paths at this copy of the plugin.
ac_refresh_link() {
    local l
    for l in "$AC_LINK" "$AC_RENAME_LINK"; do
        [ "$(readlink "$l" 2>/dev/null)" != "$AC_BIN/${l##*/}" ] || continue
        mkdir -p "$AC_DIR"
        ln -sfn "$AC_BIN/${l##*/}" "$l"
    done
}

# In C collation only, because other locales let [a-z] match letters such as é.
ac_valid_name() (
    LC_ALL=C
    shopt -u nocasematch
    [[ $1 =~ $AC_NAME_RE ]]
)

# Print the pid of a live session whose registry name is $1, or fail.
ac_name_owner() {
    local f p st
    for f in "$AC_SESSIONS"/*.json; do
        p=${f##*/}
        p=${p%.json}
        [ "$(ac_get "$f" name)" = "$1" ] || continue
        # A registry file can outlive its session, and its pid can be reused.
        st=$(ac_get "$f" procStart)
        if [ -n "$st" ]; then
            [ "$(ac_key "$p")" = "$p-$st" ] || continue
        else
            [ -r "/proc/$p/stat" ] || continue
        fi
        printf '%s\n' "$p"
        return 0
    done
    return 1
}

# Under ac_lock: print why request file $1 still blocks a new request, or fail when it is absent or stale.
ac_request_pending() {
    local state at fk
    [ -r "$1" ] || return 1
    state=$(ac_get "$1" state)
    # A fire.sh that died, or an arm that never fired, must not block forever.
    case $state in
    fired)
        fk=$(ac_get "$1" fire_key)
        if [ -n "$fk" ] && [ "$(ac_key "${fk%%-*}")" = "$fk" ]; then
            echo "a request is already fired for this session"
            return 0
        fi
        ac_log "stale fired request: its fire.sh is gone"
        ;;
    armed)
        at=$(ac_get "$1" armed_at)
        if [ $(($(ac_now) - ${at:-0})) -le "$AC_FIRE_TTL" ]; then
            echo "a request is already armed for this session"
            return 0
        fi
        ac_log "stale armed request"
        ;;
    confirmed)
        at=$(ac_get "$1" confirmed_at)
        if [ $(($(ac_now) - ${at:-0})) -le "$AC_CONFIRM_TTL" ]; then
            echo "a request is already confirmed for this session"
            return 0
        fi
        ac_log "expired confirmed request"
        ;;
    esac
    return 1
}

# Is Claude Code's prompt suggestion off for pid $1? Else print why not.
# The environment wins; else some settings source must say false and none true. Unreadable is "no".
ac_suggestions_off() {
    local v cwd a i src off="" args=()
    v=$(ac_env_of "$1" CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION)
    case $v in
    false) return 0 ;;
    "") ;;
    *)
        echo "CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=$v is in its environment"
        return 1
        ;;
    esac
    cwd=$(ac_reg_field "$1" cwd)
    [ -n "$cwd" ] || cwd=$(readlink "/proc/$1/cwd" 2>/dev/null || true)
    mapfile -d '' -t args <"/proc/$1/cmdline" 2>/dev/null || true
    local srcs=("$AC_MANAGED/managed-settings.json" "$AC_MANAGED"/managed-settings.d/*.json "$AC_CLAUDE/settings.json" "$cwd/.claude/settings.json" "$cwd/.claude/settings.local.json")
    for ((i = 0; i < ${#args[@]}; i++)); do
        case ${args[i]} in
        --settings) srcs+=("${args[i + 1]:-}") ;;
        --settings=*) srcs+=("${args[i]#--settings=}") ;;
        esac
    done
    # Prints "true" for each value that turns suggestions off, "false" for one that turns them on.
    local q='[.promptSuggestionEnabled, .env.CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION] | map(select(. != null) | . == false or . == "false") | .[]'
    for src in "${srcs[@]}"; do
        src=${src#"${src%%[![:space:]]*}"}
        case $src in
        "{"*) a=$(jq -r "$q" <<<"$src" 2>/dev/null) || a=bad ;;
        "") continue ;;
        *)
            [ "${src#/}" != "$src" ] || src=$cwd/$src
            [ -e "$src" ] || continue
            a=$(jq -r "$q" "$src" 2>/dev/null) || a=bad
            ;;
        esac
        case $a in
        *bad* | *false*)
            echo "the settings in ${src:0:80} turn suggestions on or cannot be read"
            return 1
            ;;
        *true*) off=1 ;;
        esac
    done
    [ -n "$off" ] || {
        echo "no settings file turns them off"
        return 1
    }
}
