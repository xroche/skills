#!/bin/bash
# shellcheck disable=SC2016,SC2034,SC2317 # check() conditions are single-quoted and read their variables in an eval
# Offline test of claude-respawn: a fake session registry backed by sleep processes,
# a fake claude that logs its folder and arguments, a real GNU screen and a stub tmux.
# Usage: bash tests/run-tests.sh
set -euo pipefail

B=$(cd "$(dirname "${BASH_SOURCE[0]}")/../bin" && pwd)/claude-respawn
T=$(mktemp -d "${TMPDIR:-/tmp}/respawn test.XXXXXX")
SCR=respawn-test-$$
pids=()
cleanup() {
    set +e
    [ "${#pids[@]}" -eq 0 ] || kill "${pids[@]}" 2>/dev/null
    screen -S "$SCR" -X quit >/dev/null 2>&1
    rm -rf "$T"
}
trap 'cleanup' EXIT

export RESPAWN_SESSIONS=$T/sess RESPAWN_PROJECTS=$T/proj RESPAWN_DIR=$T/state
export RESPAWN_CLAUDE=$T/bin/claude RESPAWN_DELAY=0 RESPAWN_POLL=0.2 SHELL=/bin/bash
mkdir -p "$T/sess" "$T/proj/p" "$T/bin" "$T/work a" "$T/work b"
printf '#!/bin/bash\necho "$PWD|$*" >>"%s/claude.log"\n' "$T" >"$T/bin/claude"
chmod 755 "$T/bin/claude"

fail=0
check() {
    if eval "$2"; then echo "ok   $1"; else
        echo "FAIL $1"
        fail=1
    fi
}

# fake SID CWD NAME STATUS [ENV...]: a live process registered as a session.
fake() {
    local sid=$1 cwd=$2 name=$3 status=$4
    shift 4
    env -u STY -u WINDOW -u TMUX -u TMUX_PANE "$@" sleep 300 &
    pids+=($!)
    jq -n --argjson pid $! --arg s "$sid" --arg c "$cwd" --arg n "$name" --arg st "$status" \
        '{pid:$pid, sessionId:$s, cwd:$c, name:$n, status:$st, kind:"interactive"}' >"$T/sess/$!.json"
    : >"$T/proj/p/$sid.jsonl"
}
S1=11111111-1111-1111-1111-111111111111
S2=22222222-2222-2222-2222-222222222222
S3=33333333-3333-3333-3333-333333333333
fake $S1 "$T/work a" repo-101 idle STY=1.x WINDOW=10
fake $S2 "$T/work b" warden-repo busy STY=1.x WINDOW=2
fake $S3 "$T/work b" repo-303 idle
# A dead session and a non-interactive one are not saved.
echo '{"pid":999999,"sessionId":"44444444-4444-4444-4444-444444444444","cwd":"/","kind":"interactive"}' >"$T/sess/999999.json"
sleep 300 &
pids+=($!)
echo "{\"pid\":$!,\"sessionId\":\"55555555-5555-5555-5555-555555555555\",\"cwd\":\"/\",\"kind\":\"sdk\"}" >"$T/sess/$!.json"

out=$(bash "$B" save 2>&1)
M=$T/state/manifest.tsv
check "save counts the three live interactive sessions" '[[ $out == *"saved 3 sessions"* ]]'
check "save warns about the busy session" '[[ $out == *"busy now"*warden-repo* ]]'
check "screen windows sort by number, unknown last" '[ "$(grep -v "^#" "$M" | cut -f6 | tr "\n" " ")" = "warden-repo repo-101 repo-303 " ]'
check "the window and folder are recorded" 'grep -qP "^screen\t10\tidle\t$T/work a\t$S1\trepo-101$" "$M"'

# A registry entry without sessionId must stop save and keep the old manifest.
cp "$M" "$T/m.before"
sleep 300 &
pids+=($!)
echo "{\"pid\":$!,\"cwd\":\"/\",\"kind\":\"interactive\"}" >"$T/sess/$!.json"
bad=$!
check "save refuses an entry with no sessionId" '! bash "$B" save >/dev/null 2>&1'
check "the refused save keeps the old manifest" 'cmp -s "$M" "$T/m.before"'
check "no temporary file is left behind" '[ "$(ls "$T/state")" = manifest.tsv ]'
rm "$T/sess/$bad.json"

# The sessions still run, so restore skips them all.
out=$(bash "$B" restore --dry-run 2>&1)
check "restore skips sessions that already run" '[[ $out == *"0 sessions would resume"* ]] && [ "$(grep -c "already running" <<<"$out")" = 3 ]'

kill "${pids[@]}" 2>/dev/null
wait 2>/dev/null || true
pids=()
rm -f "$T/proj/p/$S3.jsonl"
out=$(bash "$B" restore --dry-run --rename-re '-[0-9]+$' 2>&1)
check "restore skips a session with no transcript" '[[ $out == *"skip repo-303: no transcript"* ]]'
check "a name matching --rename-re gets no -n" '[[ $out == *"repo-101: cd '"'"'$T/work a'"'"' && '"'"'$RESPAWN_CLAUDE'"'"' --resume $S1"$'"'"'\n'"'"'* ]]'
check "another name is kept with -n" '[[ $out == *"--resume $S2 -n '"'"'warden-repo'"'"'"* ]]'
check "restore picks screen from the manifest" '[[ $out == *"in screen session"* ]]'

if command -v screen >/dev/null; then
    bash "$B" restore --session "$SCR" >/dev/null 2>&1
    for _ in $(seq 50); do
        [ -e "$T/claude.log" ] && [ "$(wc -l <"$T/claude.log")" -ge 2 ] && break
        sleep 0.1
    done
    check "screen: each claude starts in its folder with its arguments" 'grep -qxF "$T/work b|--resume $S2 -n warden-repo" "$T/claude.log" && grep -qxF "$T/work a|--resume $S1 -n repo-101" "$T/claude.log"'
    check "screen: windows carry the session names" '[[ $(screen -S "$SCR" -Q windows) == *warden-repo*repo-101* ]]'
else
    echo "skip screen is not installed"
fi

# tmux is a stub that logs its arguments.
printf '#!/bin/bash\n[ "$1" = has-session ] && exit 1\nprintf "%%s|" "$@" >>"%s/tmux.log"; echo >>"%s/tmux.log"\n' "$T" "$T" >"$T/bin/tmux"
chmod 755 "$T/bin/tmux"
PATH=$T/bin:$PATH bash "$B" restore --mux tmux --session s >/dev/null 2>&1
want1="new-session|-d|-s|s|-n|warden-repo|/bin/sh '$T/state/launch/$S2.sh'|"
want2="new-window|-t|s:|-n|repo-101|/bin/sh '$T/state/launch/$S1.sh'|"
check "tmux: the first window creates the session" '[ "$(head -1 "$T/tmux.log")" = "$want1" ]'
check "tmux: later windows are added to it" '[ "$(sed -n 2p "$T/tmux.log")" = "$want2" ]'

# Drain: wait ends when every listed session is ready or gone.
fake $S1 "$T/work a" repo-101 idle
p1=${pids[-1]}
fake $S2 "$T/work b" warden-repo idle
check "drain-start lists the live sessions" '[ "$(bash "$B" drain-start | sort | tr "\n" " ")" = "repo-101 warden-repo " ]'
check "wait times out and names who is missing" '[[ $(bash "$B" wait 0 || true) == *"not ready: repo-101 warden-repo"* ]]'
bash "$B" ready warden-repo
kill "$p1"
wait "$p1" 2>/dev/null || true
check "wait ends once the rest are ready or gone" '[[ $(bash "$B" wait 5) == "all sessions ready" ]]'
check "ready refuses a name with a slash" '! bash "$B" ready ../x 2>/dev/null'

exit $fail
