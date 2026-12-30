#!/bin/bash
# shellcheck disable=SC2016,SC2034,SC2031 # check() conditions are single-quoted and read their variables in an eval
# Offline test of the auto-clear state machine and injector: fake registry,
# fake hook inputs, fake multiplexer process trees, and stub screen and tmux
# commands that only log their keys.
# Usage: bash tests/run-tests.sh
set -euo pipefail

B=$(cd "$(dirname "${BASH_SOURCE[0]}")/../bin" && pwd)
# A space in every path, as in a HOME with spaces.
T=$(mktemp -d "${TMPDIR:-/tmp}/auto-clear test.XXXXXX")
pids=()
cleanup() {
    set +e
    [ "${#pids[@]}" -eq 0 ] || kill "${pids[@]}" 2>/dev/null
    rm -rf "$T"
}
trap 'cleanup' EXIT

export AUTOCLEAR_DIR=$T/state AUTOCLEAR_CONTEXT=$T/ctx AUTOCLEAR_CHECKPOINTS=$T/cp
export AUTOCLEAR_SESSIONS=$T/sess AUTOCLEAR_PROJECTS=$T/proj CLAUDE_CONFIG_DIR=$T/cfg
export AUTOCLEAR_IDLE_STABLE=0 AUTOCLEAR_CLEAR_TIMEOUT=3 AUTOCLEAR_IDLE_TIMEOUT=5 AUTOCLEAR_SCREEN_SETTLE=0.1 AUTOCLEAR_SCREEN_BACKOFF=1
export STUB_LINE=$T/line STUB_LOG=$T/keys.log STUB_SOCK=$T/tmux.sock STUB_TSDIR=$T/ts STUB_WINFILE=$T/win
mkdir -p "$T/state" "$T/ctx" "$T/cp" "$T/sess" "$T/proj" "$T/bin" "$T/ts" "$T/cfg" "$T/wd/.claude"
# GNU screen needs prompt suggestions off.
echo '{"promptSuggestionEnabled": false}' >"$T/cfg/settings.json"

# Stub screen and tmux: log each call; keys act only on the fake claude's window, by number or title prefix.
# STUB_LINE holds the input line; the STUB_* variables script how the registry and the window react to keys.
cat >"$T/bin/stub" <<'EOF'
#!/bin/bash
me=$(basename "$0")
reg=$AUTOCLEAR_SESSIONS/$STUB_PID.json
setf() { jq -c --arg k "$1" --arg v "$2" '.[$k] = $v' "$reg" >"$reg.t" && mv -f "$reg.t" "$reg"; }
line() { cat "$STUB_LINE" 2>/dev/null || true; }
# The box text and a cursor offset in it (end by default), as Claude Code keeps them.
cur() { cat "$STUB_LINE.cur" 2>/dev/null || { l=$(line) && echo "${#l}"; }; }
put() {
    printf '%s' "$1" >"$STUB_LINE"
    echo "$2" >"$STUB_LINE.cur"
}
bs() {
    local l c
    l=$(line)
    c=$(cur)
    [ "$c" -gt 0 ] || return 0
    put "${l:0:c-1}${l:c}" $((c - 1))
}
typed() {
    local l c
    l=$(line)
    c=$(cur)
    [ -n "${STUB_NOECHO:-}" ] || put "${l:0:c}$1${l:c}" $((c + ${#1}))
    case $1 in /clear | "/rename "*) ;; *) return 0 ;; esac
    [ -z "${STUB_FLIP_ON_TYPE:-}" ] || setf sessionId "$STUB_FLIP_ON_TYPE"
    [ -z "${STUB_RENUMBER_ON_TYPE:-}" ] || echo "$STUB_RENUMBER_ON_TYPE" >"$STUB_WINFILE"
    [ -z "${STUB_DIE_ON_TYPE:-}" ] || touch "$STUB_WINFILE.dead"
    [ -z "${STUB_NOBOTTOM_ON_TYPE:-}" ] || touch "$STUB_LINE.nobottom"
    # Text the user types meanwhile, before and after ours.
    [ -z "${STUB_PREPEND_ON_TYPE:-}" ] || put "$STUB_PREPEND_ON_TYPE$(line)" $(($(cur) + ${#STUB_PREPEND_ON_TYPE}))
    [ -z "${STUB_APPEND_ON_TYPE:-}" ] || put "$(line)$STUB_APPEND_ON_TYPE" "$(cur)"
    [ -z "${STUB_BUSY_ON_CLEAR:-}" ] || setf status busy
    [ -z "${STUB_INPUT_ON_CLEAR:-}" ] || jq -nc --arg t "$(date -u +%FT%T.000Z)" '{type: "user", timestamp: $t, message: {content: "typed meanwhile"}}' >>"$STUB_INPUT_ON_CLEAR"
}
enter() {
    [ -z "${STUB_INPUT_ON_ENTER:-}" ] || jq -nc --arg t "$(date -u +%FT%T.000Z)" '{type: "user", timestamp: $t, message: {content: "typed at Enter"}}' >>"$STUB_INPUT_ON_ENTER"
    if [ -e "$STUB_LINE.dropenter" ]; then
        rm -f "$STUB_LINE.dropenter"
        [ -z "${STUB_DIM_ON_DROP:-}" ] || touch "$STUB_LINE.dim"
        return
    fi
    if [ -e "$STUB_LINE.pasted" ]; then
        rm -f "$STUB_LINE.pasted"
        setf status busy
    elif [ "$(line)" = /clear ]; then
        [ -z "${STUB_NEWSID:-}" ] || setf sessionId "$STUB_NEWSID"
        # The async SessionStart hook can finish before the injector sees the new sessionId.
        [ -z "${STUB_SESSIONSTART:-}" ] || jq -nc --arg s "$STUB_NEWSID" '{hook_event_name: "SessionStart", source: "clear", session_id: $s}' |
            CLAUDE_PID=$STUB_PID bash "$STUB_SESSIONSTART" >/dev/null 2>"$STUB_LINE.resumed"
    elif [[ $(line) == "/rename "* ]] && [ -z "${STUB_NORENAME:-}" ]; then
        # As in Claude Code 2.1.358, /rename asks nothing and moves the registry name (STUB_RENAME_TO: to another one).
        setf name "${STUB_RENAME_TO:-$(line | cut -c9-)}"
        setf nameSince "$(date +%s%N)"
    else
        line >>"$STUB_LINE.submitted"
        echo >>"$STUB_LINE.submitted"
    fi
    # Text the user puts in the box after our Enter.
    put "${STUB_AFTER_ENTER:-}" "${#STUB_AFTER_ENTER}"
}
# The input box as Claude Code draws it: continuation lines start with two blanks.
# Screen's hardcopy keeps only each character's low byte and pads lines with blanks.
render() {
    local p pad="" first=1 ln dim=""
    if [ "$me" = screen ]; then
        r() { printf '\0%.0s' $(seq 1 30) && echo; }
        p=$'o\240'
        pad="    "
    else
        r() { echo "──────────"; }
        p=$'\033[39m❯\302\240'
        # A suggested prompt is drawn dim in an empty box.
        [ -n "$(line)" ] || [ -z "${STUB_GHOST:-}" ] || p+=$'\033[2m'"$STUB_GHOST"$'\033[0m'
        # Dim text after typed text, as a hint would be.
        [ -z "$(line)" ] || { [ -z "${STUB_DIMTAIL:-}" ] && [ ! -e "$STUB_LINE.dim" ]; } || dim=$'\033[2m'"${STUB_DIMTAIL:- hint}"$'\033[0m'
    fi
    r && printf '%s\n' "$p/clear$pad" "● an earlier prompt, not the box"
    r
    while IFS= read -r ln || [ -n "$first" ]; do
        if [ -n "$first" ]; then printf '%s%s%s%s\n' "$p" "$ln" "$dim" "$pad"; else printf '  %s%s\n' "$ln" "$pad"; fi
        first=""
    done <<<"$(line)"
    [ -e "$STUB_LINE.nobottom" ] || r
    echo "  status line"
}
if [ "$me" = screen ]; then
    if [ "$1" = -ls ]; then
        printf '%s %s\n' "$me" "$*" >>"$STUB_LOG"
        [ ! -e "$STUB_WINFILE.dead" ] || exit 1
        printf '\t%s\t(Detached)\n' "$2"
        exit 0
    fi
    t=$(LC_ALL=C grep -ao $'\ek[^\e]*' "$STUB_TSDIR/$2" 2>/dev/null | tail -n 1)
    t=${t#?k}
    case $4 in
    "$(cat "$STUB_WINFILE" 2>/dev/null || echo 0)") w=claude ;;
    *[!0-9]*) if [ "${t#"$4"}" != "$t" ]; then w=claude; else w=none; fi ;;
    [0-9]*) w=other ;;
    *) w=none ;;
    esac
    # A screen message drops whole commands, as a title set late does; a command in a timed message renews it.
    d=$(cat "$STUB_LINE.drop" 2>/dev/null || echo 0)
    now=$(($(date +%s%N) / 1000000))
    if [ "$w" = claude ] && [ "$d" -gt 0 ] && [ "$6" = stuff ]; then
        echo $((d - 1)) >"$STUB_LINE.drop"
        w=dropped
        # STUB_MSG_ON_DROP: the drop comes with a message that the next commands renew.
        [ -z "${STUB_MSG_ON_DROP:-}" ] || echo $((now + ${STUB_MSG_RENEW:-900})) >"$STUB_LINE.msg"
    fi
    if [ "$w" = claude ] && [ "$(cat "$STUB_LINE.msg" 2>/dev/null || echo 0)" -gt "$now" ]; then
        echo $((now + ${STUB_MSG_RENEW:-900})) >"$STUB_LINE.msg"
        w=dropped
    fi
    shift 5
    printf 'screen@%s %s\n' "$w" "$*" >>"$STUB_LOG"
    [ "$w" = claude ] || exit 0
    case $1 in
    stuff)
        case $2 in
        $'\r') enter ;;
        $'\177'*) for ((i = 0; i < ${#2}; i++)); do bs; done ;;
        *) typed "$2" ;;
        esac
        ;;
    hardcopy) render >"$2" ;;
    paste) touch "$STUB_LINE.pasted" ;;
    esac
    exit 0
fi
printf '%s %s\n' "$me" "$*" >>"$STUB_LOG"
[ "$2" = "$STUB_SOCK" ] || exit 1
case $3 in
display-message)
    echo "$STUB_TMUX_SERVER"
    ;;
list-panes)
    printf '1 %%9\n%s %%3\n' "$STUB_PANE_PID"
    ;;
capture-pane) render ;;
load-buffer) cp -- "${*: -1}" "$STUB_LOG.pasted" ;;
paste-buffer) touch "$STUB_LINE.pasted" ;;
send-keys)
    shift 5
    if [ "$1" = -l ]; then
        typed "$2"
        exit 0
    fi
    for k in "$@"; do
        case $k in
        BSpace) bs ;;
        C-u) put "" 0 ;;
        Enter) enter ;;
        *) typed "$k" ;;
        esac
    done
    ;;
esac
exit 0
EOF
# A fake multiplexer server is a shell whose pid is in STY or TMUX, as a real one's is.
cat >"$T/bin/fakesrv" <<'EOF'
#!/bin/bash
case $1 in
screen)
    export STY=$$.$2 WINDOW=0
    shift 2
    ;;
tmux)
    export TMUX=$2,$$,0 TMUX_PANE=%3
    shift 2
    ;;
pty)
    script -qfc "sleep 600" "$STUB_TSDIR/$STY" </dev/null >/dev/null 2>&1 &
    wait
    exit
    ;;
bare) exec sleep 600 ;;
esac
"$@" &
wait
EOF
chmod +x "$T/bin/stub" "$T/bin/fakesrv"
ln -s stub "$T/bin/screen"
ln -s stub "$T/bin/tmux"
export PATH=$T/bin:$PATH

fails=0
n=0
ok() { echo "ok   $*"; }
ko() {
    echo "FAIL $*"
    fails=$((fails + 1))
}
check() {
    n=$((n + 1))
    if eval "$2"; then ok "$1"; else ko "$1"; fi
}

# Start a fake process tree; LEAF is its innermost sleep, ROOT its first process.
spawn() {
    local p c
    "$@" &
    ROOT=$!
    pids+=("$ROOT")
    for _ in $(seq 1 40); do
        p=$ROOT
        while c=$(pgrep -P "$p" | head -n 1) && [ -n "$c" ]; do p=$c; done
        [ "$(cat "/proc/$p/comm" 2>/dev/null)" != "${SPAWN_COMM:-sleep}" ] || break
        sleep 0.1
    done
    pids+=("$p")
    LEAF=$p
}
spawn fakesrv screen s1 fakesrv pty
pid=$LEAF
STY1=$ROOT.s1
wpid=$(pgrep -P "$ROOT")
spawn fakesrv tmux "$STUB_SOCK" fakesrv bare
tpid=$LEAF
export STUB_TMUX_SERVER=$ROOT STUB_PANE_PID=$LEAF
spawn fakesrv tmux "$STUB_SOCK" fakesrv screen nest fakesrv pty
npid=$LEAF
spawn env -u STY -u WINDOW -u TMUX -u TMUX_PANE sleep 600
nos=$LEAF
spawn env STY="$STY1" WINDOW=0 TMUX="$STUB_SOCK,$STUB_TMUX_SERVER,0" TMUX_PANE=%3 sleep 600
envonly=$LEAF
export STUB_PID=$pid
# Run one lib.sh function in a subshell.
# shellcheck source-path=SCRIPTDIR source=../bin/lib.sh
lib() { (. "$B/lib.sh" && "$@"); }
key=$(lib ac_key "$pid")
reqf=$T/state/req/$key.json
term() { lib ac_terminal "$1" 2>/dev/null || echo none; }
keys() { grep -E '^screen@| send-keys | paste-buffer ' "$STUB_LOG" | grep -v ' hardcopy ' || true; }
CR=$'\r'
BS6=$'\177\177\177\177\177\177'
# Set the box text, and the cursor offset in it (end by default).
setline() {
    printf '%s' "$1" >"$STUB_LINE"
    if [ -n "${2:-}" ]; then echo "$2" >"$STUB_LINE.cur"; else rm -f "$STUB_LINE.cur"; fi
}
title() { LC_ALL=C grep -ao $'\ek[^\e]*' "$T/ts/$1" | tail -n 1 | cut -c3-; }

# No "name" field: the checkpoint must not depend on one.
reg() { jq -nc --arg s "$2" --arg st "${3:-busy}" --arg wd "$T/wd" '{kind: "interactive", sessionId: $s, status: $st, cwd: $wd}' >"$T/sess/$1.json"; }
ctx() { jq -nc --argjson p "$2" '{pct: $p, tokens: ($p * 4000)}' >"$T/ctx/$1.json"; }
hook() { CLAUDE_PID=$pid bash "$B/hook.sh"; }
rc() { CLAUDE_PID=${RC_PID:-$pid} bash "$B/request-clear" "$@" 2>&1; }
state() { jq -r .state "$reqf" 2>/dev/null || echo none; }
setreq() { jq -c "$1" "$reqf" >"$reqf.t" && mv -f "$reqf.t" "$reqf"; }
# PostToolUse input: session, agent, stdout, transcript; PTU_TOOL, PTU_CMD, PTU_BG, PTU_ERR and PTU_ID shape the call.
ptu() { jq -nc --arg s "$1" --arg a "${2:-}" --arg out "${3:-}" --arg tp "${4:-}" --arg id "${PTU_ID-tu1}" \
    --arg tool "${PTU_TOOL:-Bash}" --arg cmd "${PTU_CMD-bash $T/state/request-clear x}" --argjson bg "${PTU_BG:-false}" --arg err "${PTU_ERR:-}" \
    '{hook_event_name: "PostToolUse", session_id: $s, tool_name: $tool, tool_input: {command: $cmd, run_in_background: $bg},
      tool_response: {stdout: $out, stderr: $err}, transcript_path: $tp} + (if $a == "" then {} else {agent_id: $a} end)
      + (if $id == "" then {} else {tool_use_id: $id} end)'; }
# Transcript lines: a main-thread call, its result, a reply, a note, a prompt; $1 is the file.
t_call() { jq -nc --arg id "$2" --arg m "${3:-m-$2}" --argjson sc "${4:-false}" '{type: "assistant", isSidechain: $sc, message: {id: $m, content: [{type: "tool_use", id: $id, name: "Bash"}]}}' >>"$1"; }
t_result() { jq -nc --arg id "$2" '{type: "user", message: {content: [{type: "tool_result", tool_use_id: $id, content: "x"}]}}' >>"$1"; }
t_reply() { jq -nc '{type: "assistant", message: {id: "m-reply", content: [{type: "text", text: "done"}]}}' >>"$1"; }
t_note() { jq -nc '{type: "user", isMeta: true, message: {content: "Stop hook feedback: go on"}}' >>"$1"; }
t_prompt() { jq -nc --arg t "$(date -u +%FT%T.000Z)" '{type: "user", timestamp: $t, message: {content: "typed"}}' >>"$1"; }
# A transcript $1 that request call $2 (tu1 by default) still ends: prompt, call, result, attachment, reply.
t_ok() {
    jq -nc '{type: "user", message: {content: "do it"}}' >"$1"
    t_call "$1" "${2:-tu1}"
    t_result "$1" "${2:-tu1}"
    jq -nc '{type: "attachment", attachment: {type: "hook_success"}}' >>"$1"
    t_reply "$1"
}
TOK=$T/tr-ok.jsonl
t_ok "$TOK"
# Stop input: session id, transcript (TOK by default), background tasks.
stopj() { jq -nc --arg s "$1" --arg p "${2-$TOK}" --argjson bg "${3:-[]}" '{hook_event_name: "Stop", session_id: $s, background_tasks: $bg, transcript_path: $p}'; }
wait_for() {
    for _ in $(seq 1 40); do
        ! eval "$1" || return 0
        sleep 0.25
    done
    return 1
}
inject() {
    set +e
    bash "$B/inject.sh" "$@" 2>/dev/null
    code=$?
    set -e
}

start=$(python3 -c 'import sys; print(open("/proc/%s/stat" % sys.argv[1]).read().rsplit(")", 1)[1].split()[19])' "$pid")
check "key is pid plus its start time" '[ "$key" = "$pid-$start" ]'
check "--path prints the checkpoint path" '[ "$(CLAUDE_PID=$pid bash "$B/request-clear" --path)" = "$T/cp/$key.md" ]'

# Which terminal holds the pid: the nearest declared server, proven.
check "screen session found with the window process" '[ "$(term "$pid")" = "screen $STY1 $wpid" ]'
check "tmux pane found from the pane pids" '[ "$(term "$tpid")" = "tmux $STUB_SOCK %3" ]'
check "screen inside tmux targets the inner screen" '[[ $(term "$npid") == "screen "*".nest "* ]]'
check "STY and TMUX with no such ancestor are refused" '[ "$(term "$envonly")" = none ]'
check "tmux pane not holding the pid is refused" '[ "$(STUB_PANE_PID=1 term "$tpid")" = none ]'
check "tmux socket of another server is refused" '[ "$(STUB_TMUX_SERVER=1 term "$tpid")" = none ]'

# Context from the transcript alone, against the configured window.
printf '%s\n' '{"type":"assistant","message":{"usage":{"input_tokens":10,"cache_read_input_tokens":299990,"cache_creation_input_tokens":0}}}' >"$T/proj/T1.jsonl"
check "transcript usage over the default 400k window" '[ "$(bash "$B/context-pct.sh" "$T/proj/T1.jsonl")" = 75 ]'
check "window is configurable" '[ "$(AUTOCLEAR_WINDOW=1000000 bash "$B/context-pct.sh" "$T/proj/T1.jsonl")" = 30 ]'

reg "$pid" S1
ctx S1 75

# Nudge: once per level, never in a subagent.
out=$(ptu S1 sub1 | hook)
check "no nudge inside a subagent" '[ -z "$out" ]'
out=$(ptu S1 | hook)
check "nudge at 75% names the pid-keyed checkpoint" 'jq -e --arg c "\"$T/cp/$key.md\"" ".hookSpecificOutput.additionalContext | contains(\"75%\") and contains(\$c)" <<<"$out" >/dev/null'
check "nudge quotes the request-clear command" 'jq -e --arg c "$(printf "bash %q" "$T/state/request-clear")" ".hookSpecificOutput.additionalContext | contains(\$c)" <<<"$out" >/dev/null'
check "nudge creates the stable request-clear link" '[ "$(readlink "$T/state/request-clear")" = "$B/request-clear" ]'
ctx S1h 75
out=$(ptu S1h | HOME=$T hook)
check "nudge shows a link under HOME as ~/, for the README allow rule" 'jq -e ".hookSpecificOutput.additionalContext | contains(\"run as your last action, in the foreground: bash ~/state/request-clear \")" <<<"$out" >/dev/null'
up=${T%/*}
tilde='~'"/$(printf %q "${T##*/}")/state/request-clear"
ctx S1i 75
out=$(ptu S1i | HOME=$up hook)
check "nudge quotes the part after ~/" 'jq -e --arg c "bash $tilde " ".hookSpecificOutput.additionalContext | contains(\$c)" <<<"$out" >/dev/null'
out=$(ptu S1 | hook)
check "no second nudge at the same level" '[ -z "$out" ]'
ctx S1 90
out=$(ptu S1 | hook)
check "urgent nudge at 90%" 'jq -e ".hookSpecificOutput.additionalContext | contains(\"urgent\")" <<<"$out" >/dev/null'
ctx S1b 90
out=$(ptu S1b | AUTOCLEAR_NUDGE=95 AUTOCLEAR_URGENT=99 hook)
check "nudge threshold is configurable" '[ -z "$out" ]'

# Without jq the hook is silent and succeeds.
mkdir -p "$T/nojq"
ln -sf "$(command -v bash)" "$T/nojq/bash"
set +e
ptu S1 >"$T/ptu.json"
out=$(env PATH="$T/nojq" CLAUDE_PID="$pid" "$T/nojq/bash" "$B/hook.sh" <"$T/ptu.json" 2>&1)
code=$?
set -e
check "no jq: no output, exit 0" '[ -z "$out" ] && [ "$code" = 0 ]'

# Refusals.
out=$(rc "resume") || true
check "refused without a checkpoint" '[[ $out == *missing* ]]'
echo "# cp" >"$T/cp/$key.md"
out=$(RC_PID=$nos rc "resume") || true
check "refused without a registry entry" '[[ $out == *"no session registry"* ]]'
reg "$nos" S9
out=$(RC_PID=$nos rc "resume") || true
check "refused outside screen and tmux" '[[ $out == *"not inside GNU screen or tmux"* ]]'
reg "$envonly" S9
out=$(RC_PID=$envonly rc "resume") || true
check "refused with inherited STY/TMUX but no such ancestor" '[[ $out == *"not inside GNU screen or tmux"* ]]'
out=$(rc "$(printf 'x%.0s' $(seq 1 401))") || true
check "refused with a resume line over 400 characters" '[[ $out == *"over 400"* ]]'
touch -d '-20 min' "$T/cp/$key.md"
out=$(rc "resume") || true
check "refused with an old checkpoint" '[[ $out == *"s old"* ]]'
touch "$T/cp/$key.md"
jq -nc '{kind: "sdk", sessionId: "S1", status: "busy"}' >"$T/sess/$pid.json"
out=$(rc "resume") || true
check "refused in a non-interactive session" '[[ $out == *"not interactive"* ]]'
reg "$pid" S1
ctx S1 10
out=$(rc "resume") || true
check "refused on a small context" '[[ $out == *"below"* ]]'
out=$(AUTOCLEAR_MIN_PCT=5 rc "resume") || true
rm -f "$reqf"
check "minimum percent is configurable" '[[ $out == *recorded* ]]'
rm -f "$T/ctx/S1.json"
out=$(rc "resume") || true
check "refused when the context size cannot be read" '[[ $out == *"cannot read the context size"* ]] && [ "$(state)" = none ]'
ctx S1 90

# GNU screen needs prompt suggestions off, from the environment or a settings source.
sline='"promptSuggestionEnabled": false'
mv "$T/cfg/settings.json" "$T/cfg/settings.off"
out=$(rc "resume") || true
check "screen without suggestions off is refused with the settings line" '[[ $out == *"$sline"* ]] && [ "$(state)" = none ]'
echo '{"promptSuggestionEnabled": false}' >"$T/wd/.claude/settings.json"
out=$(rc "resume") || true
rm -f "$reqf" "$T/wd/.claude/settings.json"
check "project settings can turn suggestions off" '[[ $out == *recorded* ]]'
echo '{"env": {"CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION": "false"}}' >"$T/wd/.claude/settings.local.json"
out=$(rc "resume") || true
rm -f "$reqf"
check "the env block of local settings can turn suggestions off" '[[ $out == *recorded* ]]'
mv "$T/cfg/settings.off" "$T/cfg/settings.json"
echo '{"promptSuggestionEnabled": true}' >"$T/wd/.claude/settings.local.json"
out=$(rc "resume") || true
check "local settings that turn suggestions on win over user settings" '[[ $out == *"$sline"* ]] && [ "$(state)" = none ]'
echo '{' >"$T/wd/.claude/settings.local.json"
out=$(rc "resume") || true
check "unreadable settings refuse" '[[ $out == *"$sline"* ]] && [ "$(state)" = none ]'
rm -f "$T/wd/.claude/settings.local.json"
# Run request-clear for another fake session $1, with its own registry, context and checkpoint.
rcp() {
    local p=$1 o
    shift
    reg "$p" "SP$p"
    ctx "SP$p" 90
    echo "# cp" >"$T/cp/$(lib ac_key "$p").md"
    o=$(RC_PID=$p rc "$@") || true
    rm -f "$T/state/req/$(lib ac_key "$p").json"
    printf '%s\n' "$o"
}
mv "$T/cfg/settings.json" "$T/cfg/settings.off"
spawn env CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false fakesrv screen s2 fakesrv bare
out=$(rcp "$LEAF" "x")
check "the environment can turn suggestions off" '[[ $out == *recorded* ]]'
spawn env CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=true fakesrv screen s3 fakesrv bare
mv "$T/cfg/settings.off" "$T/cfg/settings.json"
out=$(rcp "$LEAF" "x")
check "the environment that turns suggestions on wins over settings" '[[ $out == *"$sline"* ]]'
mv "$T/cfg/settings.json" "$T/cfg/settings.off"
SPAWN_COMM=python3 spawn fakesrv screen s4 python3 -c 'import time; time.sleep(600)' --settings '{"promptSuggestionEnabled": false}'
out=$(rcp "$LEAF" "x")
check "--settings JSON can turn suggestions off" '[[ $out == *recorded* ]]'
echo '{"promptSuggestionEnabled": true}' >"$T/on.json"
mv "$T/cfg/settings.off" "$T/cfg/settings.json"
SPAWN_COMM=python3 spawn fakesrv screen s5 python3 -c 'import time; time.sleep(600)' "--settings=$T/on.json"
out=$(rcp "$LEAF" "x")
check "a --settings file that turns suggestions on wins" '[[ $out == *"$sline"* ]]'
SPAWN_COMM=python3 spawn fakesrv screen s6 python3 -c 'import time; time.sleep(600)' --settings ' {bad'
out=$(rcp "$LEAF" "x")
check "--settings JSON after a blank that does not parse refuses" '[[ $out == *"$sline"* ]] && [[ $out == *"cannot be read"* ]]'
SPAWN_COMM=python3 spawn fakesrv screen s7 python3 -c 'import time; time.sleep(600)' --settings '{"promptSuggestionEnabled": false'
out=$(rcp "$LEAF" "x")
check "--settings JSON that does not parse refuses" '[[ $out == *"$sline"* ]]'
mv "$T/cfg/settings.json" "$T/cfg/settings.off"
SPAWN_COMM=python3 spawn fakesrv screen s8 python3 -c 'import time; time.sleep(600)' --settings ' {"promptSuggestionEnabled": false}'
out=$(rcp "$LEAF" "x")
check "--settings JSON after a blank can turn suggestions off" '[[ $out == *recorded* ]]'
mkdir -p "$T/managed/managed-settings.d"
echo '{"promptSuggestionEnabled": false}' >"$T/managed/managed-settings.d/10-x.json"
out=$(AUTOCLEAR_MANAGED_DIR=$T/managed rc "resume") || true
rm -f "$reqf"
check "a managed-settings.d drop-in can turn suggestions off" '[[ $out == *recorded* ]]'
mv "$T/cfg/settings.off" "$T/cfg/settings.json"
echo '{"promptSuggestionEnabled": true}' >"$T/managed/managed-settings.d/20-y.json"
out=$(AUTOCLEAR_MANAGED_DIR=$T/managed rc "resume") || true
check "a managed-settings.d drop-in that turns suggestions on wins" '[[ $out == *"$sline"* ]] && [ "$(state)" = none ]'
rm -rf "$T/managed"

# Only a foreground Bash run of request-clear in the main thread confirms.
out=$(rc "resume from sub")
check "request recorded" '[ "$(state)" = requested ]'
PTU_TOOL=Agent PTU_CMD="" ptu S1 "" "report: $out" | hook >/dev/null
check "token relayed in an Agent result does not confirm" '[ "$(state)" = requested ]'
PTU_TOOL=mcp__shell__run ptu S1 "" "$out" | hook >/dev/null
check "token from a non-Bash tool does not confirm" '[ "$(state)" = requested ]'
PTU_CMD="cat notes" ptu S1 "" "$out" | hook >/dev/null
check "token in another Bash command does not confirm" '[ "$(state)" = requested ]'
PTU_ERR="$out" ptu S1 "" "" | hook >/dev/null
check "token outside the call's stdout does not confirm" '[ "$(state)" = requested ]'
PTU_CMD="cat $T/state/req/*.json" ptu S1 "" "$out" | hook >/dev/null
check "token read back by another command does not confirm" '[ "$(state)" = requested ]'
tok=$(grep -o 'token=[0-9a-f]*' <<<"$out" | cut -d= -f2)
check "the request file holds no token" '[ -n "$tok" ] && ! grep -q "$tok" "$reqf"'
PTU_CMD="echo; bash $(printf %q "$T/state/request-clear") x" ptu S1 "" "$out" | hook >/dev/null
check "request-clear after another command does not confirm" '[ "$(state)" = requested ]'
o2=$(PTU_CMD="bash $(printf %q "$T/state/request-clear") --path; echo $out" ptu S1 "" "$out" | hook)
check "--path with a second command does not confirm, and the model is told" '[ "$(state)" = none ] && [[ $o2 == *"run it alone"* ]]'
out=$(rc "resume from sub")
PTU_CMD="bash $(printf %q "$T/state/request-clear") --path" ptu S1 "" "$out" | hook >/dev/null
check "--path does not confirm" '[ "$(state)" = none ]'
out=$(rc "resume from sub")
PTU_CMD="bash $(printf %q "$T/state/request-clear") \"a\" && true" ptu S1 "" "$out" | hook >/dev/null
check "request-clear followed by && does not confirm" '[ "$(state)" = none ]'
o2=$(rc "a" "b") || true
check "request-clear refuses a second argument" '[[ $o2 == *"one quoted argument"* ]]'
out=$(rc "resume from sub")
o2=$(ptu S1 sub1 "$out" | hook)
check "subagent request dropped" '[ "$(state)" = none ] && [[ $o2 == *"only the main session"* ]]'
out=$(rc "resume bg")
o2=$(PTU_BG=true ptu S1 "" "" | hook)
check "backgrounded request dropped" '[ "$(state)" = none ] && [[ $o2 == *"foreground"* ]]'
out=$(rc 'say "hi" $x')
check "request-clear says it must be its own Bash call" '[[ $out == *"only as its own Bash call"* ]]'
check "request-clear asks for a one-line reply" '[[ $out == *"End your turn now with a one-line reply"* ]]'
PTU_CMD="bash $(printf %q "$T/state/request-clear") \"x\"
echo $out" ptu S1 "" "$out" | hook >/dev/null
check "a newline after request-clear does not confirm" '[ "$(state)" = none ]'
out=$(rc 'say "hi" $x')
PTU_CMD="cd /tmp && bash $(printf %q "$T/state/request-clear") x" ptu S1 "" "$out" | hook >/dev/null
o2=$(stopj S1 | hook)
want="bash $(printf %q "$T/state/request-clear") \"say \\\"hi\\\" \\\$x\""
check "an unconfirmed request is dropped at Stop, with the command to run alone" '[ "$(state)" = none ] && [ "$(jq -r .decision <<<"$o2")" = block ] && [[ $(jq -r .reason <<<"$o2") == *"not confirmed"*"$want"* ]]'

# An unconfirmed request expires after 120s.
out=$(rc "stale")
setreq '.requested_at -= 200'
ptu S1 "" "unrelated" | hook >/dev/null
check "unconfirmed request expires" '[ "$(state)" = none ]'

# A held lock: the hook neither confirms nor prints, and the tool call succeeds.
out=$(rc "locked")
flock "$T/state/req/$key.lock" sleep 3 &
holder=$!
pids+=("$holder")
sleep 0.3
set +e
o2=$(ptu S1 "" "$out" | AUTOCLEAR_LOCK_WAIT=1 hook 2>&1)
code=$?
set -e
check "held lock: no confirm, no output, exit 0" '[ "$(state)" = requested ] && [ -z "$o2" ] && [ "$code" = 0 ]'
wait "$holder" || true
rm -f "$reqf"

# Main thread: confirm, wait for background tasks, arm, fire.
out=$(rc "resume main")
ptu S1 "" "unrelated output" | hook >/dev/null
check "unrelated tool output does not confirm" '[ "$(state)" = requested ]'
ptu S1 "" "$out" | hook >/dev/null
check "main request confirmed" '[ "$(state)" = confirmed ]'
rm -f "$reqf"
out=$(rc "quoted")
PTU_CMD="  bash '$B/request-clear' \"quoted\"" ptu S1 "" "$out" | hook >/dev/null
check "quoted plugin path with leading blanks confirms" '[ "$(state)" = confirmed ]'
rm -f "$reqf"
out=$(rc "tilde")
PTU_CMD='bash ~/state/request-clear "tilde"' ptu S1 "" "$out" | HOME=$T hook >/dev/null
check "the ~/ form of the link confirms" '[ "$(state)" = confirmed ]'
rm -f "$reqf"
out=$(rc "tilde")
PTU_CMD="bash $tilde \"tilde\"" ptu S1 "" "$out" | HOME=$up hook >/dev/null
check "the ~/ form with a quoted rest confirms" '[ "$(state)" = confirmed ]'
rm -f "$reqf"

# request-clear must be the last action of the turn: the Stop hook reads the transcript.
out=$(rc "last")
ptu S1 "" "$out" | hook >/dev/null
check "the confirmed request keeps the confirming call's id" '[ "$(jq -r .tool_use_id "$reqf")" = tu1 ]'
ptu S1 "" "$out" | hook >/dev/null
PTU_ID=tu2 PTU_CMD="ls" ptu S1 "" "" | hook >/dev/null
check "a second hook run on the confirming call, or a later call, leaves it confirmed" '[ "$(state)" = confirmed ] && [ "$(jq -r .tool_use_id "$reqf")" = tu1 ]'
cp "$TOK" "$T/trw.jsonl"
t_call "$T/trw.jsonl" tu2
: >"$STUB_LOG"
o2=$(stopj S1 "$T/trw.jsonl" | hook)
check "a main tool call after request-clear cancels it at Stop, and the model is told" '[ "$(state)" = none ] && [ "$(jq -r .decision <<<"$o2")" = block ] && [[ $o2 == *"(work)"* ]] && ! grep -q stuff "$STUB_LOG"'
out=$(rc "parallel")
ptu S1 "" "$out" | hook >/dev/null
jq -nc '{type: "user", message: {content: "do it"}}' >"$T/trp.jsonl"
t_call "$T/trp.jsonl" tu0 mp
t_call "$T/trp.jsonl" tu1 mp
t_result "$T/trp.jsonl" tu0
t_result "$T/trp.jsonl" tu1
t_reply "$T/trp.jsonl"
o2=$(stopj S1 "$T/trp.jsonl" | hook)
check "request-clear beside another call in one message is cancelled at Stop" '[ "$(state)" = none ] && [[ $o2 == *"(beside)"* ]]'
out=$(PTU_ID="" rc "no id")
PTU_ID="" ptu S1 "" "$out" | hook >/dev/null
check "a PostToolUse without a tool_use_id does not confirm" '[ "$(state)" = requested ]'
o2=$(stopj S1 | hook)
check "with no tool_use_id, Stop says this version cannot confirm" '[ "$(state)" = none ] && [[ $(jq -r .reason <<<"$o2") == *"does not report tool ids"* ]] && [[ $o2 != *"on its own"* ]]'
rm -f "$reqf"

# A confirmed request expires: request-clear replaces it, and Stop drops it.
jq -nc --argjson t "$(($(date +%s) - 1000))" '{state: "confirmed", confirmed_at: $t}' >"$reqf"
out=$(rc "after expiry") || true
check "an expired confirmed request is replaced" '[[ $out == *recorded* ]]'
ptu S1 "" "$out" | hook >/dev/null
setreq '.confirmed_at = (now | floor) - 1000'
o2=$(stopj S1 | hook)
check "Stop drops an expired confirmed request and tells the model" '[ "$(state)" = none ] && [ "$(jq -r .decision <<<"$o2")" = block ] && [[ $o2 == *"waited too long"* ]]'
out=$(rc "old cp")
ptu S1 "" "$out" | hook >/dev/null
touch -d '-20 min' "$T/cp/$key.md"
: >"$STUB_LOG"
o2=$(stopj S1 | hook)
touch "$T/cp/$key.md"
check "a checkpoint gone old by the arm drops the request" '[ "$(state)" = none ] && [ "$(jq -r .decision <<<"$o2")" = block ] && [[ $o2 == *"too old"* ]] && ! grep -q stuff "$STUB_LOG"'
out=$(rc "resume main")
ptu S1 "" "$out" | hook >/dev/null
out=$(rc "again") || true
check "second request refused while one is pending" '[[ $out == *"already confirmed"* ]]'
o2=$(stopj S1 "$TOK" '[{"id": "a"}]' | hook)
check "stop with a background task drops the request, and tells the model" '[ "$(state)" = none ] && [ "$(jq -r .decision <<<"$o2")" = block ] && [[ $o2 == *"1 background task"* ]] && [[ $o2 == *"stop them"* ]]'
out=$(rc "bg again")
ptu S1 "" "$out" | hook >/dev/null
o2=$(stopj S1 "$TOK" '[{"id": "a"}]' | jq -c '.stop_hook_active = true' | hook)
check "after another Stop block, a background task drops the request without blocking" '[ "$(state)" = none ] && [ "$(jq -r .decision <<<"$o2")" = null ] && [[ $(jq -r .systemMessage <<<"$o2") == *"1 background task"* ]]'
out=$(rc "resume main")
ptu S1 "" "$out" | hook >/dev/null
export STUB_NEWSID=S2
: >"$STUB_LOG"
stopj S1 | hook >/dev/null
sleep 1
check "busy session is not fired" '! grep -q /clear "$STUB_LOG"'
reg "$pid" S1 idle
wait_for '[ "$(jq -r .sessionId "$T/sess/$pid.json")" = S2 ]' || true
check "idle session gets only /clear then Enter on screen, no kill keys" '[ "$(keys)" = "screen@claude stuff /clear
screen@claude stuff $CR" ]'
wait_for '[ "$(title "$STY1")" = bash ]' || true
check "the window title is put back after the keys" '[ "$(title "$STY1")" = bash ]'
wait_for '[ -s "$T/state/req/$key.history" ]' || true
check "fired clear is recorded for the loop guard" '[ "$(cat "$T/state/req/$key.history")" = "$(jq -r .fired_at "$reqf")" ] && [ -e "$reqf.sent" ]'
hist1=$(cat "$T/state/req/$key.history")
rm -f "$T/state/req/$key.history"

# The /clear the injector sent: rewake once with the checkpoint, then never again.
set +e
err=$(jq -nc '{hook_event_name: "SessionStart", source: "clear", session_id: "S2"}' | hook 2>&1 >/dev/null)
code=$?
err2=$(jq -nc '{hook_event_name: "SessionStart", source: "clear", session_id: "S3"}' | hook 2>&1 >/dev/null)
code2=$?
set -e
check "resume exits 2 with the checkpoint on stderr" '[ "$code" = 2 ] && [[ $err == *"# cp"* ]] && [[ $err == *"resume main"* ]]'
check "second /clear is silent" '[ "$code2" = 0 ] && [ -z "$err2" ]'
check "SessionStart records the clear for the loop guard" '[ "$(cat "$T/state/req/$key.history")" = "$hist1" ]'

# A fired request resumes only with the .sent mark and within AC_FIRE_TTL.
fired() {
    jq -nc --argjson t "$(($(date +%s) - $1))" '{state: "fired", fired_at: $t, checkpoint: "x", resume: "r"}' >"$reqf"
    set +e
    err=$(jq -nc '{hook_event_name: "SessionStart", source: "clear", session_id: "SX"}' | hook 2>&1 >/dev/null)
    code=$?
    set -e
}
fired 0
check "fired but no .sent mark: no resume" '[ "$code" = 0 ] && [ -z "$err" ] && [ "$(state)" = none ]'
touch -d '-1000 sec' "$reqf.sent"
fired 0
check "fired too long ago: no resume" '[ "$code" = 0 ] && [ -z "$err" ] && [ "$(state)" = none ]'
rm -f "$reqf.sent" "$reqf.last"

# Loop guard: a new context at 90% may not clear again within the gap.
reg "$pid" S3 busy
ctx S3 90
out=$(rc "loop") || true
check "loop guard refuses a quick second clear" '[[ $out == *"auto-cleared"* ]]'
out=$(AUTOCLEAR_MIN_GAP=0 AUTOCLEAR_MAX_CLEARS=1 rc "loop") || true
check "clear cap per window is configurable" '[[ $out == *"auto-clears in the last"* ]]'
rm -f "$T/state/req/$key.history"

# SessionStart may finish before the injector sees the new sessionId: the clear is still counted, once.
reg "$pid" SR busy
ctx SR 90
out=$(rc "race")
ptu SR "" "$out" | hook >/dev/null
reg "$pid" SR idle
: >"$STUB_LOG"
rm -f "$STUB_LINE.resumed"
STUB_NEWSID=SR2 STUB_SESSIONSTART=$B/hook.sh bash -c 'CLAUDE_PID=$0 bash "$1/hook.sh" >/dev/null' "$pid" "$B" <<<"$(stopj SR)"
wait_for 'grep -q "injector ok pid=$pid" "$T/state/auto-clear.log" && [ -s "$T/state/req/$key.history" ]' || true
sleep 0.5
check "SessionStart before the injector returns: resumed, one history entry" '[[ $(cat "$STUB_LINE.resumed") == *"race"* ]] && [ "$(wc -l <"$T/state/req/$key.history")" = 1 ] && [ ! -e "$reqf" ]'
ctx SR2 90
out=$(rc "loop again") || true
check "the loop guard holds after that race" '[[ $out == *"auto-cleared"* ]]'
rm -f "$T/state/req/$key.history" "$reqf.last"
reg "$pid" S3 busy

# A fire.sh that died, or an old arm, does not block a new request.
jq -nc '{state: "fired", fire_key: "999999999-1"}' >"$reqf"
out=$(rc "after dead fire") || true
check "fired request with a dead fire.sh is replaced" '[[ $out == *recorded* ]]'
jq -nc --arg k "$(lib ac_key "$nos")" '{state: "fired", fire_key: $k}' >"$reqf"
out=$(rc "live fire") || true
check "fired request with a live fire.sh blocks" '[[ $out == *"already fired"* ]]'
jq -nc --argjson t "$(($(date +%s) - 1000))" '{state: "armed", armed_at: $t}' >"$reqf"
out=$(rc "old arm") || true
check "old armed request is replaced" '[[ $out == *recorded* ]]'
jq -nc --argjson t "$(date +%s)" '{state: "armed", armed_at: $t}' >"$reqf"
out=$(rc "new arm") || true
check "recent armed request blocks" '[[ $out == *"already armed"* ]]'
rm -f "$reqf"

# The injector failed: the next main-thread tool call tells the model.
jq -nc '{state: "failed", rc: 5}' >"$reqf"
out=$(ptu S3 sub1 "" | hook)
check "failure is not reported to a subagent" '[ "$(state)" = failed ] && [ -z "$out" ]'
out=$(ptu S3 "" "" | hook)
check "failure is reported once to the main thread" '[ "$(state)" = none ] && [[ $out == *"injector exit 5"* ]]'

# A /clear the user types by hand cancels a pending request without resuming it.
out=$(rc "manual")
ptu S3 "" "$out" | hook >/dev/null
set +e
err=$(jq -nc '{hook_event_name: "SessionStart", source: "clear", session_id: "S4"}' | hook 2>&1)
code=$?
set -e
check "manual /clear cancels and starts no turn" '[ "$(state)" = none ] && [ "$code" = 0 ] && [ -z "$err" ]'

# The rule: the confirming call (tu1) still ends the main thread.
holds() { lib ac_request_holds "$1" tu1 >/dev/null; }
why() { lib ac_request_holds "$1" tu1 || true; }
check "a reply after the request's result keeps it" 'holds "$TOK"'
check "a transcript without the call drops it" '[ "$(why "$T/none.jsonl")" = missing ] && [ "$(lib ac_request_holds "$TOK" tu9 || true)" = missing ]'
cp "$TOK" "$T/r.jsonl" && t_call "$T/r.jsonl" tu1b m-x true
check "a subagent call after it keeps it" 'holds "$T/r.jsonl"'
cp "$TOK" "$T/r.jsonl" && t_call "$T/r.jsonl" tu2
check "a main call after it drops it" '[ "$(why "$T/r.jsonl")" = work ]'
cp "$TOK" "$T/r.jsonl" && t_note "$T/r.jsonl"
check "a harness note alone keeps it" 'holds "$T/r.jsonl"'
t_reply "$T/r.jsonl"
check "a reply after a later note (a blocking Stop hook) drops it" '[ "$(why "$T/r.jsonl")" = reply ]'
cp "$TOK" "$T/r.jsonl" && t_prompt "$T/r.jsonl"
check "a typed prompt after it drops it" '[ "$(why "$T/r.jsonl")" = input ]'
cp "$TOK" "$T/r.jsonl" && t_result "$T/r.jsonl" tu0
check "a tool result after it keeps it" 'holds "$T/r.jsonl"'
cp "$TOK" "$T/r.jsonl" && jq -nc '{type: "user", message: {content: [{type: "image"}, {type: "text", text: "see this"}]}}' >>"$T/r.jsonl"
check "a prompt with an image (array content) after it drops it" '[ "$(why "$T/r.jsonl")" = input ]'
cp "$TOK" "$T/r.jsonl" && jq -nc '{type: "attachment", attachment: {type: "queued_command", prompt: "<task-notification>"}}' >>"$T/r.jsonl"
check "a queued notification after it drops it" '[ "$(why "$T/r.jsonl")" = input ]'
jq -nc '{type: "user", message: {content: "do it"}}' >"$T/r.jsonl"
t_call "$T/r.jsonl" tu1 mp
t_call "$T/r.jsonl" tu0 mp
check "a call after it in the same message drops it" '! holds "$T/r.jsonl"'
jq -nc '{type: "user", message: {content: "do it"}}' >"$T/r.jsonl"
t_call "$T/r.jsonl" tu0 mp
t_call "$T/r.jsonl" tu1 mp
t_result "$T/r.jsonl" tu1
check "a call before it in the same message drops it" '[ "$(why "$T/r.jsonl")" = beside ]'
echo '{' >"$T/r.jsonl"
check "a transcript with no parsable line drops it" '[ "$(why "$T/r.jsonl")" = missing ]'
cp "$TOK" "$T/r.jsonl" && echo '{"attachment": 5}' >>"$T/r.jsonl"
check "a line the rule cannot walk drops it" '[ "$(why "$T/r.jsonl")" = unreadable ]'
cp "$TOK" "$T/r.jsonl" && printf '{"type": "user", "mess' >>"$T/r.jsonl"
check "a partial last line keeps it" 'holds "$T/r.jsonl"'
{ head -n 2 "$TOK" && echo 42 && echo '{"type": "us' && tail -n +3 "$TOK"; } >"$T/r.jsonl"
check "a corrupt line in the middle keeps it" 'holds "$T/r.jsonl"'
# Shape of a real transcript: a silent turn, the harness asks for text, the model answers.
cp "$TOK" "$T/r.jsonl" && sed -i '$d' "$T/r.jsonl"
jq -nc '{type: "user", isMeta: true, message: {content: "[Your previous response had no visible output. Please continue and produce a user-visible response.]"}}' >>"$T/r.jsonl"
t_reply "$T/r.jsonl"
check "a reply to the no-visible-output note keeps it" 'holds "$T/r.jsonl"'
t_note "$T/r.jsonl" && t_reply "$T/r.jsonl"
check "a reply after a Stop hook note that follows it still drops it" '[ "$(why "$T/r.jsonl")" = reply ]'
jq -nc '{type: "user", message: {content: "do it"}}' >"$T/r.jsonl"
t_call "$T/r.jsonl" tu1 mp
jq -nc '{type: "assistant", message: {id: "mp", content: [{type: "tool_use", id: "toolu_classifier_01x", name: "Read"}]}}' >>"$T/r.jsonl"
t_result "$T/r.jsonl" tu1
t_reply "$T/r.jsonl"
check "an auto-mode classifier read in its message keeps it" 'holds "$T/r.jsonl"'
jq -nc '{type: "assistant", message: {id: "mp", content: [{type: "tool_use", id: "toolu_01other", name: "Bash"}]}}' >>"$T/r.jsonl"
check "a real toolu_ call in its message still drops it" '[ "$(why "$T/r.jsonl")" = beside ]'

# A failed clear leaves no way for a later /clear to resume, even with a fresh .sent mark.
jq -nc '{state: "failed", rc: 5, checkpoint: "x", resume: "r"}' >"$reqf"
touch "$reqf.sent"
set +e
err=$(jq -nc '{hook_event_name: "SessionStart", source: "clear", session_id: "SF"}' | hook 2>&1 >/dev/null)
code=$?
set -e
check "a failed request with a .sent mark does not resume" '[ "$code" = 0 ] && [ -z "$err" ] && [ "$(state)" = none ]'
# fire.sh removes an old .sent mark, so a hand-typed /clear while it waits on a draft is not ours.
reg "$pid" SM idle
jq -nc --argjson t "$(date +%s)" --arg tp "$TOK" '{state: "armed", token_hash: "tm", session_id: "SM", armed_at: $t, checkpoint: "x", resume: "r", transcript: $tp, tool_use_id: "tu1"}' >"$reqf"
touch "$reqf.sent"
setline "a draft"
AUTOCLEAR_DRAFT_TRIES=30 AUTOCLEAR_DRAFT_WAIT=0.5 bash "$B/fire.sh" "$pid" "$key" tm >/dev/null 2>&1 &
fp=$!
wait_for '[ "$(state)" = fired ]' || true
set +e
err=$(jq -nc '{hook_event_name: "SessionStart", source: "clear", session_id: "SM2"}' | hook 2>&1 >/dev/null)
code=$?
set -e
reg "$pid" SM3 idle
wait "$fp" || true
setline ""
check "a hand-typed /clear while fire.sh waits on a draft does not resume" '[ "$code" = 0 ] && [ -z "$err" ] && [ "$(state)" = none ]'
rm -f "$reqf.sent" "$reqf.last"

# Input after the request bounces the stop back to the model.
reg "$pid" S4 busy
ctx S4 90
out=$(rc "fresh")
ptu S4 "" "$out" | hook >/dev/null
cp "$TOK" "$T/tr.jsonl"
jq -nc '{type: "attachment", attachment: {type: "queued_command", prompt: "<task-notification>"}}' >>"$T/tr.jsonl"
out=$(stopj S4 "$T/tr.jsonl" | hook)
check "new input after the request blocks the stop" '[ "$(jq -r .decision <<<"$out")" = block ] && [ "$(state)" = none ] && [[ $out == *"(input)"* ]]'

# A confirmed request from another session id is dropped at Stop.
jq -nc --argjson t "$(date +%s)" --arg c "$T/cp/$key.md" '{state: "confirmed", session_id: "S-other", token_hash: "h", confirmed_at: $t, checkpoint: $c, tool_use_id: "tu1"}' >"$reqf"
touch "$T/cp/$key.md"
: >"$STUB_LOG"
arms=$(grep -c ' armed pid=' "$T/state/auto-clear.log" || true)
stopj S4 | hook >/dev/null
sleep 0.5
check "stop drops a request confirmed in another session id, unarmed" '[ "$(state)" = none ] && [ "$(grep -c " armed pid=" "$T/state/auto-clear.log")" = "$arms" ] && ! grep -q stuff "$STUB_LOG"'

# A cancelled clear is told once, at the next tool call or else at the next Stop.
jq -nc '{state: "failed", rc: 7}' >"$reqf"
out=$(ptu S4 "" "" | hook)
check "cancelled clear is told at the next tool call" '[ "$(state)" = none ] && [[ $out == *"cancelled"* ]] && [[ $out == *"request-clear again"* ]]'
jq -nc '{state: "failed", rc: 7}' >"$reqf"
out=$(stopj S4 | hook)
check "cancelled clear blocks the next Stop once" '[ "$(jq -r .decision <<<"$out")" = block ] && [[ $out == *"cancelled"* ]] && [ "$(state)" = none ]'

# Input after the arm: fire.sh passes the call id and transcript, and nothing is submitted.
reg "$pid" S4 idle
out=$(rc "after arm")
ptu S4 "" "$out" | hook >/dev/null
cp "$TOK" "$T/tr4.jsonl"
: >"$STUB_LOG"
STUB_NEWSID=S4b STUB_INPUT_ON_CLEAR=$T/tr4.jsonl bash -c 'jq -nc --arg p "$2" "{hook_event_name: \"Stop\", session_id: \"S4\", background_tasks: [], transcript_path: \$p}" | CLAUDE_PID=$0 bash "$1/hook.sh" >/dev/null' "$pid" "$B" "$T/tr4.jsonl"
wait_for '[ "$(state)" = failed ]' || true
check "input after the arm: fired clear cancelled with exit 7, no Enter" '[ "$(state)" = failed ] && [ "$(jq -r .rc "$reqf")" = 7 ] && ! keys | grep -q "stuff $CR\$" && [ ! -s "$STUB_LINE" ] && [ "$(jq -r .sessionId "$T/sess/$pid.json")" = S4 ]'
rm -f "$reqf"

# The sessionId moves while the injector empties the input line: no /clear.
reg "$pid" S5 busy
ctx S5 90
out=$(rc "moved")
ptu S5 "" "$out" | hook >/dev/null
: >"$STUB_LOG"
reg "$pid" S5 idle
STUB_FLIP_ON_TYPE=S6 STUB_NEWSID="" bash -c 'CLAUDE_PID=$0 bash "$1/hook.sh" >/dev/null' "$pid" "$B" <<<"$(stopj S5)"
wait_for '[ "$(state)" = none ]' || true
check "sessionId changed while typing /clear: no Enter, /clear removed, request dropped" '[ "$(state)" = none ] && grep -q /clear "$STUB_LOG" && ! keys | grep -q "stuff $CR\$" && [ ! -s "$STUB_LINE" ] && [ ! -s "$T/state/req/$key.history" ]'

# Direct injector runs.
reg "$pid" S7 idle
: >"$STUB_LOG"
inject "$pid" S-old
check "injector aborts with 3 on a stale sessionId" '[ "$code" = 3 ] && ! grep -q stuff "$STUB_LOG"'
mv "$T/cfg/settings.json" "$T/cfg/settings.off"
inject "$pid" S7
mv "$T/cfg/settings.off" "$T/cfg/settings.json"
check "screen with suggestions on at inject time: exit 9, no key" '[ "$code" = 9 ] && [ -z "$(keys)" ]'
jq -nc '{state: "failed", rc: 9}' >"$reqf"
out=$(ptu S7 "" "" | hook)
check "exit 9 tells the model about suggestions, not a draft" '[[ $out == *"prompt suggestions are not turned off"* ]] && [[ $out != *draft\ in* ]]'
inject --key "$pid-1" "$pid" S7
check "injector aborts with 3 when the pid has another start time" '[ "$code" = 3 ] && ! grep -q stuff "$STUB_LOG"'
STUB_NEWSID="" STUB_BUSY_ON_CLEAR=1 AUTOCLEAR_IDLE_TIMEOUT=1 inject "$pid" S7
check "busy after typing /clear: no Enter, six Backspaces empty the box" '[ "$code" = 4 ] && [ "$(keys | tail -n 1)" = "screen@claude stuff $BS6" ] && ! keys | grep -q "stuff $CR\$" && [ "$(cat "$STUB_LINE")" = "" ]'
reg "$pid" S7 idle
: >"$STUB_LOG"
STUB_NEWSID="" STUB_DIE_ON_TYPE=1 inject "$pid" S7
rm -f "$STUB_WINFILE.dead"
check "screen session gone after /clear is typed: exit 2, no Enter" '[ "$code" = 2 ] && grep -q "/clear$" "$STUB_LOG" && ! keys | grep -q "stuff $CR\$"'
: >"$STUB_LOG"
setline ""
STUB_NEWSID=S8 STUB_RENUMBER_ON_TYPE=7 inject "$pid" S7
rm -f "$STUB_WINFILE"
check "window renumbered mid-run still gets every key" '[ "$code" = 0 ] && keys | grep -qxF "screen@claude stuff /clear" && ! keys | grep -qv "^screen@claude "'
reg "$pid" S8 idle
: >"$STUB_LOG"
(STUB_NEWSID=S9 AUTOCLEAR_IDLE_STABLE=2 bash "$B/inject.sh" "$pid" S8 >/dev/null 2>&1) &
ij=$!
sleep 1.2
early=$(grep -c stuff "$STUB_LOG" || true)
wait "$ij" || true
check "no key before AC_IDLE_STABLE seconds of idle" '[ "$early" = 0 ] && grep -q "/clear$" "$STUB_LOG"'

# Armed injector: a turn after idle, or a request that no longer ends the session, cancels with 7.
reg "$pid" S9 idle
: >"$STUB_LOG"
# A long idle wait means no key can go before the test turns the session busy.
idles=$(grep -c "pid=$pid: idle after the arm" "$T/state/auto-clear.log" || true)
(STUB_NEWSID=S10 AUTOCLEAR_IDLE_STABLE=30 AUTOCLEAR_IDLE_TIMEOUT=60 bash "$B/inject.sh" --tool-use tu1 --transcript "$TOK" "$pid" S9 >/dev/null 2>&1) &
ij=$!
pids+=("$ij")
wait_for '[ "$(grep -c "pid=$pid: idle after the arm" "$T/state/auto-clear.log")" -gt "$idles" ]' || true
reg "$pid" S9 busy
set +e
wait "$ij"
code=$?
set -e
check "a turn after the arm cancels with 7 and types nothing" '[ "$code" = 7 ] && ! grep -q /clear "$STUB_LOG"'
reg "$pid" S9 idle
: >"$STUB_LOG"
cp "$TOK" "$T/tr9.jsonl"
t_prompt "$T/tr9.jsonl"
inject --tool-use tu1 --transcript "$T/tr9.jsonl" "$pid" S9
check "input after the arm cancels before any key" '[ "$code" = 7 ] && ! grep -q /clear "$STUB_LOG"'
inject --tool-use tu1 "$pid" S9
check "an armed injector with no transcript cancels before any key" '[ "$code" = 7 ] && ! grep -q /clear "$STUB_LOG"'
cp "$TOK" "$T/tr9.jsonl"
STUB_NEWSID=S10 inject --tool-use tu1 --transcript "$T/tr9.jsonl" "$pid" S9
check "an armed injector whose request still holds clears" '[ "$code" = 0 ] && [ "$(jq -r .sessionId "$T/sess/$pid.json")" = S10 ]'
reg "$pid" S9 idle
# The terminal is gone when the clear is cancelled: no Backspace into it.
: >"$STUB_LOG"
STUB_NEWSID="" STUB_DIE_ON_TYPE=1 STUB_FLIP_ON_TYPE=S9x inject "$pid" S9
rm -f "$STUB_WINFILE.dead"
check "terminal gone when the clear is cancelled: no Backspace" '[ "$code" = 3 ] && grep -q "/clear$" "$STUB_LOG" && ! grep -q "stuff $BS6" "$STUB_LOG"'
setline ""
reg "$pid" S9 idle
# Another Stop hook blocks after the arm and the model replies: the fired clear is cancelled before any key.
ctx S9 90
out=$(rc "blocked stop")
ptu S9 "" "$out" | hook >/dev/null
reg "$pid" S9 busy
cp "$TOK" "$T/trb.jsonl"
: >"$STUB_LOG"
STUB_NEWSID=S10 bash -c 'CLAUDE_PID=$0 bash "$1/hook.sh" >/dev/null' "$pid" "$B" <<<"$(stopj S9 "$T/trb.jsonl")"
wait_for '[ "$(state)" = fired ]' || true
t_note "$T/trb.jsonl"
t_reply "$T/trb.jsonl"
reg "$pid" S9 idle
wait_for '[ "$(state)" = failed ]' || true
check "a reply after another Stop hook blocks: cancelled with 7, nothing typed" '[ "$(state)" = failed ] && [ "$(jq -r .rc "$reqf")" = 7 ] && [ -z "$(keys)" ] && [ "$(jq -r .sessionId "$T/sess/$pid.json")" = S9 ]'
rm -f "$reqf"
cp "$TOK" "$T/tr9.jsonl"
: >"$STUB_LOG"
STUB_NEWSID=S10 STUB_INPUT_ON_CLEAR=$T/tr9.jsonl inject --tool-use tu1 --transcript "$T/tr9.jsonl" "$pid" S9
check "input while /clear is typed: no Enter, /clear removed, exit 7" '[ "$code" = 7 ] && grep -q /clear "$STUB_LOG" && ! keys | grep -q "stuff $CR\$" && [ ! -s "$STUB_LINE" ]'

# A screen message drops whole commands: Enter only once the box reads /clear.
: >"$STUB_LOG"
setline ""
echo 1 >"$STUB_LINE.drop"
STUB_NEWSID=S10 inject "$pid" S9
check "dropped /clear: retried then entered" '[ "$code" = 0 ] && [ ! -e "$STUB_LINE.submitted" ] && keys | grep -qx "screen@dropped stuff /clear" && [ "$(jq -r .sessionId "$T/sess/$pid.json")" = S10 ]'
reg "$pid" S10 idle
: >"$STUB_LOG"
echo 99 >"$STUB_LINE.drop"
STUB_NEWSID=S11 inject "$pid" S10
rm -f "$STUB_LINE.drop"
check "box never reads /clear: exit 5, no Enter, no Backspace" '[ "$code" = 5 ] && ! grep -q "stuff $CR\$" "$STUB_LOG" && ! grep -q "stuff $BS6" "$STUB_LOG" && [ ! -e "$STUB_LINE.submitted" ]'
reg "$pid" S10 idle
: >"$STUB_LOG"
touch "$STUB_LINE.dropenter"
STUB_NEWSID=S11 inject "$pid" S10
check "dropped Enter: pressed again while the line reads /clear" '[ "$code" = 0 ] && [ "$(keys | grep -c "stuff $CR\$")" = 2 ] && [ "$(jq -r .sessionId "$T/sess/$pid.json")" = S11 ]'
reg "$pid" S11 idle
: >"$STUB_LOG"
echo $(($(date +%s%N) / 1000000 + 2000)) >"$STUB_LINE.msg"
STUB_MSG_RENEW=2000 AUTOCLEAR_SCREEN_BACKOFF=3 STUB_NEWSID=S12 inject "$pid" S11
check "a message renewed by each command: quiet backoff, then /clear entered" '[ "$code" = 0 ] && [ ! -e "$STUB_LINE.submitted" ] && grep -q "^screen@dropped" "$STUB_LOG" && [ "$(jq -r .sessionId "$T/sess/$pid.json")" = S12 ]'
reg "$pid" S12 idle
: >"$STUB_LOG"
echo 1 >"$STUB_LINE.drop"
STUB_MSG_ON_DROP=1 STUB_MSG_RENEW=2000 AUTOCLEAR_SCREEN_BACKOFF=3 STUB_NEWSID=S12b inject "$pid" S12
check "a message that drops /clear: quiet backoff, then /clear entered" '[ "$code" = 0 ] && keys | grep -qx "screen@dropped stuff /clear" && [ "$(jq -r .sessionId "$T/sess/$pid.json")" = S12b ]'
reg "$pid" S12 idle
m=$(LC_ALL=C grep -ao $'\ek[^\e]*' "$T/ts/$STY1" | cut -c3- | grep autoclear | tail -n 1)
check "screen marker is 20 characters, random letters first" '[[ $m =~ ^[a-p]{10}-autoclear$ ]]'

# A box that is not provably empty gets no key at all.
export AUTOCLEAR_DRAFT_TRIES=2 AUTOCLEAR_DRAFT_WAIT=0
reg "$pid" S12 idle
: >"$STUB_LOG"
setline "hello world" 6
STUB_NEWSID=S13 inject "$pid" S12
check "draft with the cursor mid-line: exit 8, no key, draft and cursor kept" '[ "$code" = 8 ] && [ -z "$(keys)" ] && [ "$(cat "$STUB_LINE")" = "hello world" ] && [ "$(cat "$STUB_LINE.cur")" = 6 ]'
(sleep 1.5 && setline "") &
AUTOCLEAR_DRAFT_TRIES=5 AUTOCLEAR_DRAFT_WAIT=1 STUB_NEWSID=S13 inject "$pid" S12
check "a draft deleted while waiting: /clear typed on a later look" '[ "$code" = 0 ] && [ "$(jq -r .sessionId "$T/sess/$pid.json")" = S13 ] && [ ! -e "$STUB_LINE.submitted" ]'
reg "$pid" S12 idle
: >"$STUB_LOG"
setline /clear
STUB_NEWSID=S13 inject "$pid" S12
check "a /clear the user typed is a draft too: no key" '[ "$code" = 8 ] && [ -z "$(keys)" ] && [ "$(jq -r .sessionId "$T/sess/$pid.json")" = S12 ]'
setline "
second line"
STUB_NEWSID=S13 inject "$pid" S12
check "a draft with an empty first line: no key" '[ "$code" = 8 ] && [ -z "$(keys)" ] && [ "$(jq -r .sessionId "$T/sess/$pid.json")" = S12 ]'
setline ""
touch "$STUB_LINE.nobottom"
STUB_NEWSID=S13 inject "$pid" S12
check "no bottom rule under the box: exit 5, no key" '[ "$code" = 5 ] && [ -z "$(keys)" ]'
setline ""
STUB_NEWSID=S13 STUB_NOBOTTOM_ON_TYPE=1 inject "$pid" S12
rm -f "$STUB_LINE.nobottom"
check "bottom rule gone after typing: no Enter" '[ "$code" = 5 ] && ! keys | grep -q "stuff $CR\$" && [ "$(jq -r .sessionId "$T/sess/$pid.json")" = S12 ]'
: >"$STUB_LOG"
setline ""
STUB_NEWSID=S13 STUB_APPEND_ON_TYPE=" more" inject "$pid" S12
check "text typed after our /clear: no Enter, no Backspace, text kept" '[ "$code" = 8 ] && [ "$(cat "$STUB_LINE")" = "/clear more" ] && ! keys | grep -q "stuff $CR\$" && ! keys | grep -q "$BS6"'
: >"$STUB_LOG"
setline ""
STUB_NEWSID=S13 STUB_PREPEND_ON_TYPE=abc inject "$pid" S12
check "text typed before our /clear: six Backspaces remove only ours" '[ "$code" = 8 ] && [ "$(cat "$STUB_LINE")" = abc ] && [ "$(keys | grep -c "$BS6")" = 1 ] && ! keys | grep -q "stuff $CR\$"'
setline ""
: >"$STUB_LOG"
cp "$TOK" "$T/tr12.jsonl"
touch "$STUB_LINE.dropenter"
STUB_NEWSID=S13 STUB_INPUT_ON_ENTER=$T/tr12.jsonl inject --tool-use tu1 --transcript "$T/tr12.jsonl" "$pid" S12
check "input at a dropped Enter: no second Enter, /clear removed, exit 7" '[ "$code" = 7 ] && [ "$(keys | grep -c "stuff $CR\$")" = 1 ] && [ "$(cat "$STUB_LINE")" = "" ] && [ "$(jq -r .sessionId "$T/sess/$pid.json")" = S12 ]'
unset AUTOCLEAR_DRAFT_TRIES AUTOCLEAR_DRAFT_WAIT
setline ""

# tmux: send-keys to the pane, literal text, bracketed paste for the continuation.
export STUB_PID=$tpid STUB_NEWSID=T2
reg "$tpid" T1 idle
: >"$STUB_LOG"
STUB_GHOST="run the tests" inject "$tpid" T1 "line one
line two$(printf '\033[201~')x"
check "tmux path ignores a dim suggestion, types /clear into the pane, then Enter" '[ "$(keys | head -n 2)" = "tmux -S $STUB_SOCK send-keys -t %3 -l /clear
tmux -S $STUB_SOCK send-keys -t %3 Enter" ]'
check "tmux continuation goes through a bracketed paste" 'grep -q "paste-buffer -p -d -b auto-clear -t %3" "$STUB_LOG" && grep -q "load-buffer -b auto-clear" "$STUB_LOG"'
check "continuation loses the paste-end marker" '[ "$(cat "$STUB_LOG.pasted")" = "line one
line twox" ]'
check "tmux registry moved to the new session" '[ "$(jq -r .sessionId "$T/sess/$tpid.json")" = T2 ] && [ "$code" = 0 ]'
reg "$tpid" T2 idle
: >"$STUB_LOG"
STUB_NEWSID=T3 STUB_NOECHO=1 inject "$tpid" T2
check "tmux box not reading /clear: exit 5, no Enter" '[ "$code" = 5 ] && ! grep -q " Enter$" "$STUB_LOG"'
reg "$tpid" T2 idle
: >"$STUB_LOG"
setline ""
STUB_NEWSID=T3 STUB_DIMTAIL=" hint" inject "$tpid" T2
check "tmux: dim text after our /clear: no Enter, /clear removed" '[ "$code" = 5 ] && ! grep -q " Enter$" "$STUB_LOG" && [ "$(cat "$STUB_LINE")" = "" ]'
reg "$tpid" T2 idle
: >"$STUB_LOG"
touch "$STUB_LINE.dropenter"
STUB_NEWSID=T3 STUB_DIM_ON_DROP=1 inject "$tpid" T2
rm -f "$STUB_LINE.dim"
check "tmux: dim text after a dropped Enter: no second Enter" '[ "$code" = 5 ] && [ "$(grep -c " Enter$" "$STUB_LOG")" = 1 ]'
setline ""
reg "$tpid" T2 idle
: >"$STUB_LOG"
setline "first
/clear"
AUTOCLEAR_DRAFT_TRIES=1 inject "$tpid" T2
check "tmux multi-line draft ending in /clear: exit 8, no key" '[ "$code" = 8 ] && [ -z "$(keys)" ] && [ "$(cat "$STUB_LINE")" = "first
/clear" ]'
setline ""
out=$(RC_PID=$tpid rc "x") || true
check "request-clear accepts a tmux pane" '[[ $out != *"not inside GNU screen or tmux"* ]]'
mv "$T/cfg/settings.json" "$T/cfg/settings.off"
reg "$tpid" T2 idle
ctx T2 90
echo "# cp" >"$T/cp/$(lib ac_key "$tpid").md"
out=$(RC_PID=$tpid rc "x") || true
mv "$T/cfg/settings.off" "$T/cfg/settings.json"
check "tmux needs no settings for suggestions" '[[ $out == *recorded* ]]'
reg "$tpid" T2 idle
out=$(RC_PID=$tpid STUB_SOCK=$T/other.sock rc "x") || true
check "request-clear refuses a dead tmux pane" '[[ $out == *"not inside GNU screen or tmux"* ]]'

# Only an allowlisted name is ever typed, checked by request-rename and again by the injector.
setline ""
export STUB_PID=$tpid
reg "$tpid" R1 idle
tkey=$(lib ac_key "$tpid")
treq=$T/state/req/$tkey.json
rr() { CLAUDE_PID=$tpid bash "$B/request-rename" "$@" 2>&1; }
thook() { CLAUDE_PID=$tpid bash "$B/hook.sh"; }
tstate() { jq -r .state "$treq" 2>/dev/null || echo none; }
rm -f "$treq" "$treq.last"
check "the nudge creates the stable request-rename link" '[ "$(readlink "$T/state/request-rename")" = "$B/request-rename" ]'
for bad in /permissions /clear "a b" a/b Upper -lead "" "$(printf 'a%.0s' $(seq 1 41))" "x;y" 'x$(id)' $'x\ny'; do
    : >"$STUB_LOG"
    inject --rename "$bad" "$tpid" R1
    check "injector refuses the name '${bad:0:12}': exit 2, no key" '[ "$code" = 2 ] && [ -z "$(keys)" ]'
    out=$(rr "$bad") || true
    check "request-rename refuses the name '${bad:0:12}'" '[[ $out == *"must match"* ]] && [ "$(tstate)" = none ]'
done
out=$(rr) || true
check "request-rename refuses no argument" '[[ $out == *"exactly one argument"* ]]'
out=$(rr /model x) || true
check "request-rename refuses a command with an argument" '[[ $out == *"exactly one argument"* ]] && [ "$(tstate)" = none ]'
check "a 40-character name is allowed" 'lib ac_valid_name "$(printf "a%.0s" $(seq 1 40))"'
inject --rename warden-x "$tpid" R1 "go on"
check "injector refuses a continuation after a rename" '[ "$code" = 2 ]'

: >"$STUB_LOG"
inject --rename warden-x "$tpid" R1
check "tmux rename: /rename typed, one Enter, registry name moved" '[ "$code" = 0 ] && [ "$(jq -r .name "$T/sess/$tpid.json")" = warden-x ] && grep -q -- "send-keys -t %3 -l /rename warden-x$" "$STUB_LOG" && [ "$(grep -c " Enter$" "$STUB_LOG")" = 1 ]'
jq -c '.nameSince = "5"' "$T/sess/$tpid.json" >"$T/r.json" && mv "$T/r.json" "$T/sess/$tpid.json"
STUB_NORENAME=1 AUTOCLEAR_CLEAR_TIMEOUT=1 inject --rename warden-x "$tpid" R1
check "the same name with an unchanged nameSince is no success: exit 5" '[ "$code" = 5 ]'
STUB_NORENAME=1 AUTOCLEAR_CLEAR_TIMEOUT=1 inject --rename warden-y "$tpid" R1
check "a rename that does not take: exit 5, name kept" '[ "$code" = 5 ] && [ "$(jq -r .name "$T/sess/$tpid.json")" = warden-x ]'
setline ""
: >"$STUB_LOG"
STUB_DIMTAIL=" hint" inject --rename warden-y "$tpid" R1
check "tmux: text after our /rename: no Enter, our 16 characters removed" '[ "$code" = 5 ] && ! grep -q " Enter$" "$STUB_LOG" && [ "$(cat "$STUB_LINE")" = "" ] && grep -q "send-keys -t %3$(printf " BSpace%.0s" $(seq 1 16))\$" "$STUB_LOG"'
setline "hello" 2
: >"$STUB_LOG"
AUTOCLEAR_DRAFT_TRIES=1 inject --rename warden-y "$tpid" R1
check "rename with a draft: exit 8, no key, draft kept" '[ "$code" = 8 ] && [ -z "$(keys)" ] && [ "$(cat "$STUB_LINE")" = hello ]'
setline ""
reg "$pid" RS idle
: >"$STUB_LOG"
STUB_PID=$pid inject --rename warden-s "$pid" RS
check "screen rename: /rename then Enter, registry name moved" '[ "$code" = 0 ] && [ "$(keys)" = "screen@claude stuff /rename warden-s
screen@claude stuff $CR" ] && [ "$(jq -r .name "$T/sess/$pid.json")" = warden-s ]'

# Only a live session can hold a name.
reg "$tpid" R1 idle
jq -c '.name = "warden-x"' "$T/sess/$tpid.json" >"$T/r.json" && mv "$T/r.json" "$T/sess/$tpid.json"
out=$(rr warden-x) || true
check "request-rename refuses the session's own name" '[[ $out == *"already named"* ]] && [ "$(tstate)" = none ]'
nk=$(lib ac_key "$nos")
jq -nc --arg s "${nk#*-}" '{kind: "interactive", sessionId: "N1", status: "idle", name: "taken-x", procStart: $s}' >"$T/sess/$nos.json"
out=$(rr taken-x) || true
check "request-rename refuses a name a live session holds" '[[ $out == *"live session $nos is already named taken-x"* ]] && [ "$(tstate)" = none ]'
jq -nc '{kind: "interactive", sessionId: "N1", status: "idle", name: "taken-x", procStart: "1"}' >"$T/sess/$nos.json"
out=$(rr taken-x) || true
rm -f "$treq"
check "a name held by a reused pid is free" '[[ $out == *recorded* ]]'
jq -nc '{kind: "interactive", sessionId: "N2", name: "dead-x", procStart: "1"}' >"$T/sess/999999999.json"
out=$(rr dead-x) || true
rm -f "$treq" "$T/sess/999999999.json" "$T/sess/$nos.json"
check "a name held by a dead session is free" '[[ $out == *recorded* ]]'
jq -nc --argjson t "$(date +%s)" '{state: "confirmed", confirmed_at: $t}' >"$treq"
out=$(rr warden-z) || true
check "a pending clear blocks a rename" '[[ $out == *"already confirmed"* ]]'
rm -f "$treq"

# The rename flow: confirm, then Stop arms it even when the request no longer ends the turn.
rpath=$(printf %q "$T/state/request-rename")
out=$(rr warden-z)
check "request-rename prints the command to run alone" '[[ $out == *"recorded (token="*"bash $rpath warden-z"* ]]'
o2=$(PTU_CMD="bash $rpath warden-z" ptu R1 sub1 "$out" | thook)
check "a subagent's rename is dropped" '[ "$(tstate)" = none ] && [[ $o2 == *"request-rename was cancelled"* ]]'
out=$(rr warden-z)
PTU_CMD="bash $rpath warden-z" ptu R1 "" "$out" | thook >/dev/null
check "rename request confirmed" '[ "$(tstate)" = confirmed ] && [ "$(jq -r .action "$treq")" = rename ]'
: >"$STUB_LOG"
o2=$(stopj R1 "$T/none.jsonl" | thook)
check "Stop arms a rename and tells the user" '[[ $(jq -r .systemMessage <<<"$o2") == *"/rename warden-z"* ]]'
wait_for '[ "$(jq -r .name "$T/sess/$tpid.json")" = warden-z ] && [ -e "$treq.last" ] && [ ! -e "$treq" ]' || true
check "fire.sh renames and closes the request" '[ "$(jq -r .name "$T/sess/$tpid.json")" = warden-z ] && [ "$(jq -r .state "$treq.last")" = done ] && [ ! -e "$treq" ]'
check "the rename typed no /clear" '! grep -q -- "-l /clear" "$STUB_LOG"'
out=$(rr warden-q)
PTU_CMD="cd /tmp && bash $rpath warden-q" ptu R1 "" "$out" | thook >/dev/null
o2=$(stopj R1 | thook)
check "an unconfirmed rename is dropped at Stop, with the command to run alone" '[ "$(tstate)" = none ] && [[ $(jq -r .reason <<<"$o2") == *"not confirmed"*"bash $rpath warden-q" ]]'
jq -nc '{action: "rename", name: "n1", state: "fired", fired_at: 1}' >"$treq"
touch "$treq.sent"
set +e
err=$(jq -nc '{hook_event_name: "SessionStart", source: "clear", session_id: "R2"}' | thook 2>&1 >/dev/null)
code=$?
set -e
check "a /clear by hand during a rename resumes nothing and leaves the rename" '[ "$code" = 0 ] && [ -z "$err" ] && [ "$(tstate)" = fired ]'
rm -f "$treq.sent"
jq -nc '{action: "rename", name: "n1", state: "failed", rc: 5}' >"$treq"
out=$(ptu R1 "" "" | thook)
check "a failed rename is reported once, with the name kept" '[[ $out == *"could not rename this session to n1"* ]] && [ "$(tstate)" = none ]'

jq -nc '{action: "rename", name: "n1", state: "failed", rc: 8}' >"$treq"
out=$(ptu R1 "" "" | thook)
check "a rename blocked by a draft asks the user to type it" '[[ $out == *"type /rename n1"* ]]'

# Other locales let [a-z] match letters such as é.
if locale -a 2>/dev/null | grep -qix 'fr_FR.utf8'; then
    : >"$STUB_LOG"
    LC_ALL=fr_FR.UTF-8 inject --rename café "$tpid" R1
    check "under fr_FR.UTF-8 the injector refuses café: exit 2, no key" '[ "$code" = 2 ] && [ -z "$(keys)" ]'
    out=$(LC_ALL=fr_FR.UTF-8 rr café) || true
    check "under fr_FR.UTF-8 request-rename refuses café" '[[ $out == *"must match"* ]] && [ "$(tstate)" = none ]'
else
    echo "skip locale checks: no fr_FR.utf8 locale"
fi
check "nocasematch in the caller does not let ABC through" '! (shopt -s nocasematch && lib ac_valid_name ABC)'

# A registry entry without procStart counts while its pid lives.
jq -nc '{kind: "interactive", sessionId: "N1", status: "idle", name: "old-x"}' >"$T/sess/$nos.json"
out=$(rr old-x) || true
rm -f "$T/sess/$nos.json"
check "a live session without procStart still holds its name" '[[ $out == *"live session $nos is already named old-x"* ]]'

# The registry must show NAME itself, not any new name.
reg "$tpid" R1 idle
STUB_RENAME_TO=other AUTOCLEAR_CLEAR_TIMEOUT=1 inject --rename warden-n "$tpid" R1
check "a rename to another name is no success: exit 5" '[ "$code" = 5 ] && [ "$(jq -r .name "$T/sess/$tpid.json")" = other ]'
# Once the box leaves our command, the text in it is the user's.
reg "$tpid" R1 idle
setline ""
: >"$STUB_LOG"
STUB_NORENAME=1 STUB_AFTER_ENTER="why /rename warden-n" AUTOCLEAR_CLEAR_TIMEOUT=2 AUTOCLEAR_SCREEN_BACKOFF=0 inject --rename warden-n "$tpid" R1
check "user text after the Enter: exit 5, no Backspace, no second Enter" '[ "$code" = 5 ] && [ "$(cat "$STUB_LINE")" = "why /rename warden-n" ] && ! grep -q BSpace "$STUB_LOG" && [ "$(grep -c " Enter$" "$STUB_LOG")" = 1 ]'
setline ""
: >"$STUB_LOG"
touch "$STUB_LINE.dropenter"
inject --rename warden-d "$tpid" R1
check "a dropped Enter on a rename: Enter again, renamed" '[ "$code" = 0 ] && [ "$(grep -c " Enter$" "$STUB_LOG")" = 2 ] && [ "$(jq -r .name "$T/sess/$tpid.json")" = warden-d ]'
setline ""
reg "$pid" RS idle
: >"$STUB_LOG"
STUB_PID=$pid STUB_PREPEND_ON_TYPE=abc AUTOCLEAR_DRAFT_TRIES=1 inject --rename warden-s "$pid" RS
check "screen: text before our /rename: 16 Backspaces remove only ours" '[ "$(cat "$STUB_LINE")" = abc ] && keys | grep -q "stuff $(printf "\177%.0s" $(seq 1 16))\$" && ! keys | grep -q "stuff $CR\$"'
setline ""

# An expired rename is not armed, and a hand-typed /clear drops a pending one.
reg "$tpid" R1 idle
out=$(rr warden-e)
PTU_CMD="bash $rpath warden-e" ptu R1 "" "$out" | thook >/dev/null
jq -c '.confirmed_at -= 1000' "$treq" >"$treq.t" && mv -f "$treq.t" "$treq"
o2=$(stopj R1 "$T/none.jsonl" | thook)
check "an expired rename is dropped at Stop, not armed" '[ "$(tstate)" = none ] && [[ $(jq -r .reason <<<"$o2") == *"Run request-rename again"* ]]'
out=$(rr warden-e)
PTU_CMD="bash $rpath warden-e" ptu R1 "" "$out" | thook >/dev/null
jq -nc '{hook_event_name: "SessionStart", source: "clear", session_id: "R9"}' | thook >/dev/null 2>&1 || true
check "a /clear by hand drops a confirmed rename" '[ "$(tstate)" = none ]'

# fire.sh: a failed rename is recorded as failed, and no rename counts in the clear loop guard.
rm -f "$T/state/req/$tkey.history"
out=$(rr warden-f)
PTU_CMD="bash $rpath warden-f" ptu R1 "" "$out" | thook >/dev/null
setline "draft"
AUTOCLEAR_DRAFT_TRIES=1 thook <<<"$(stopj R1 "$T/none.jsonl")" >/dev/null
wait_for '[ "$(tstate)" = failed ]' || true
check "a rename that meets a draft ends failed with exit 8" '[ "$(tstate)" = failed ] && [ "$(jq -r .rc "$treq")" = 8 ] && [ "$(cat "$STUB_LINE")" = draft ]'
setline ""
rm -f "$treq"
out=$(rr warden-g)
PTU_CMD="bash $rpath warden-g" ptu R1 "" "$out" | thook >/dev/null
stopj R1 "$T/none.jsonl" | thook >/dev/null
wait_for '[ "$(jq -r .name "$T/sess/$tpid.json")" = warden-g ] && [ -e "$treq.last" ] && [ ! -e "$treq" ]' || true
check "a successful rename adds nothing to the clear loop guard" '[ "$(jq -r .name "$T/sess/$tpid.json")" = warden-g ] && [ ! -e "$T/state/req/$tkey.history" ]'

echo "$n checks, $fails failure(s)"
[ "$fails" -eq 0 ]
