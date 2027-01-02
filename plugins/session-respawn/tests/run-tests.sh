#!/bin/bash
# shellcheck disable=SC2016,SC2034,SC2317 # check() conditions are single-quoted and read their variables in an eval
# Offline test of claude-respawn: a fake session registry backed by sleep processes,
# a fake claude that logs and registers itself, a real GNU screen and a stub tmux.
# Usage: bash tests/run-tests.sh
set -euo pipefail

B=$(cd "$(dirname "${BASH_SOURCE[0]}")/../bin" && pwd)/claude-respawn
T=$(mktemp -d "${TMPDIR:-/tmp}/respawn test.XXXXXX")
SCR=respawn-test-$$
pids=()
quit_screens() {
    local s
    for s in $(screen -ls 2>/dev/null | grep -o "[0-9]*\.$SCR\b" || true); do screen -S "$s" -X quit >/dev/null 2>&1; done
}
cleanup() {
    set +e
    [ "${#pids[@]}" -eq 0 ] || kill "${pids[@]}" 2>/dev/null
    quit_screens
    rm -rf "$T"
}
trap 'cleanup' EXIT

unset CLAUDE_PID
export RESPAWN_SESSIONS=$T/sess RESPAWN_PROJECTS=$T/proj RESPAWN_DIR=$T/state
export RESPAWN_CLAUDE=$T/bin/claude RESPAWN_DELAY=0 RESPAWN_POLL=0.2 RESPAWN_WAIT=0 SHELL=/bin/bash
mkdir -p "$T/sess" "$T/proj/p" "$T/bin" "$T/work a" "$T/work b"
sq="'"
TAB=$'\t'
NL=$'\n'
start_of() {
    local s
    s=$(cat "/proc/$1/stat")
    awk '{print $20}' <<<"${s##*) }"
}

# The fake claude logs its folder and arguments, then registers its shell, renaming repo-101.
cat >"$T/bin/claude" <<EOF
#!/bin/bash
echo "\$PWD|\$*" >>"$T/claude.log"
name=\${3#--name=}
[ "\$name" != repo-101 ] || name=repo-999
s=\$(cat /proc/\$PPID/stat)
st=\$(awk '{print \$20}' <<<"\${s##*) }")
jq -n --argjson pid \$PPID --arg s "\$2" --arg n "\$name" --arg st "\$st" \
    '{pid:\$pid, sessionId:\$s, cwd:"/", name:\$n, procStart:\$st, kind:"interactive"}' >"$T/sess/\$PPID.json"
EOF
# The stub tmux knows one pane, remembers whether its session exists, and logs every other call.
cat >"$T/bin/tmux" <<EOF
#!/bin/bash
case "\$*" in *display-message*-t\ %1\ *) echo main:3; exit ;; *display-message*) exit 1 ;; esac
[ "\$1" != has-session ] || exec test -e "$T/tmux.has"
[ "\$1" != new-session ] || touch "$T/tmux.has"
printf "%s|" "\$@" >>"$T/tmux.log"; echo >>"$T/tmux.log"
EOF
chmod 755 "$T/bin/claude" "$T/bin/tmux"

fail=0
check() {
    if eval "$2"; then echo "ok   $1"; else
        echo "FAIL $1"
        fail=1
    fi
}

# register PID SID CWD NAME STATUS: record PID as a session.
register() {
    jq -n --argjson pid "$1" --arg s "$2" --arg c "$3" --arg n "$4" --arg st "$5" --arg ps "$(start_of "$1")" \
        '{pid:$pid, sessionId:$s, cwd:$c, name:$n, status:$st, procStart:$ps, kind:"interactive"}' >"$T/sess/$1.json"
    : >"$T/proj/p/$2.jsonl"
}
# fake SID CWD NAME STATUS [ENV...]: a live process registered as a session.
fake() {
    local sid=$1 cwd=$2 name=$3 status=$4
    shift 4
    env -u STY -u WINDOW -u TMUX -u TMUX_PANE "$@" sleep 300 &
    pids+=($!)
    register $! "$sid" "$cwd" "$name" "$status"
}
S1=11111111-1111-1111-1111-111111111111
S2=22222222-2222-2222-2222-222222222222
S3=33333333-3333-3333-3333-333333333333
S4=44444444-4444-4444-4444-444444444444
S5=55555555-5555-5555-5555-555555555555
S6=66666666-6666-6666-6666-666666666666
S7=77777777-7777-7777-7777-777777777777
fake $S1 "$T/work a" repo-101 idle STY=$$.x WINDOW=10
fake $S2 "$T/work b" warden-repo busy STY=$$.x WINDOW=2
# A screen that is not an ancestor does not count. A screen or tmux without a window number saves "-".
fake $S3 "$T/work b" repo-303 idle STY=99999.x WINDOW=5
fake $S6 "$T/work b" no-window idle STY=$$.x
p6=${pids[-1]}
fake $S7 "$T/work b" "" idle "TMUX=$T/sock,$$,0" TMUX_PANE=%9
p7=${pids[-1]}
# tm-404 runs in a tmux inside screen, and the nearer tmux wins.
bash -c 'TMUX="$1,$$,0" TMUX_PANE=%1 STY=$2.x WINDOW=7 sleep 300 & echo $! >"$3"; wait' _ "$T/sock" $$ "$T/p4" &
pids+=($!)
until [ -s "$T/p4" ]; do sleep 0.1; done
pids+=("$(cat "$T/p4")")
register "${pids[-1]}" $S4 "$T/work a" tm-404 idle
# Not saved: a dead pid, a reused pid that started at another time, a non-interactive session.
echo "{\"pid\":999999,\"sessionId\":\"$S5\",\"cwd\":\"/\",\"kind\":\"interactive\"}" >"$T/sess/999999.json"
sleep 300 &
pids+=($!)
echo "{\"pid\":$!,\"sessionId\":\"$S5\",\"cwd\":\"/\",\"procStart\":\"1\",\"kind\":\"interactive\"}" >"$T/sess/$!.json"
sleep 300 &
pids+=($!)
echo "{\"pid\":$!,\"sessionId\":\"$S5\",\"cwd\":\"/\",\"kind\":\"sdk\"}" >"$T/sess/$!.json"

out=$(PATH=$T/bin:$PATH bash "$B" save 2>&1)
M=$T/state/manifest.tsv
check "save warns about the busy session only" '[[ $out == *"busy now, will come back idle: warden-repo" ]]'
check "the window and folder are recorded" 'grep -qP "^screen\t10\tidle\t$T/work a\t$S1\trepo-101$" "$M" && grep -qP "^tmux\tmain:3\t" "$M"'
check "a screen that is not an ancestor, and a missing window, are recorded as -" 'grep -qP "^-\t-\tidle\t$T/work b\t$S3\t" "$M" && grep -qP "^screen\t-\tidle\t$T/work b\t$S6\t" "$M" && grep -qP "^tmux\t-\tidle\t$T/work b\t$S7\t$" "$M"'
kill "$p6" "$p7"
rm "$T/sess/$p6.json" "$T/sess/$p7.json"
sed -i "/$S6/d; /$S7/d" "$M"
check "save keeps the four live sessions, in window order" '[ "$(grep -v "^#" "$M" | cut -f6 | tr "\n" " ")" = "warden-repo repo-101 tm-404 repo-303 " ]'

# Each broken registry entry stops save and keeps the old manifest.
cp "$M" "$T/m.before"
sleep 300 &
pids+=($!)
bad=$T/sess/$!.json
for entry in '' '{"cwd":"/","kind":"interactive"}' '{"sessionId":"'$S5'","cwd":"/' \
    '{"sessionId":"'$S5'","cwd":"/a\tb","kind":"interactive"}' '{"sessionId":"'$S1'","cwd":"/","kind":"interactive"}' \
    '{"sessionId":"'$S5'","cwd":"/","kind":"interactive"} {}'; do
    printf '%s' "$entry" >"$bad"
    check "save refuses $entry and keeps the old manifest" '! bash "$B" save >/dev/null 2>&1 && cmp -s "$M" "$T/m.before" && [ "$(ls "$T/state")" = manifest.tsv ]'
done
rm "$bad"

out=$(bash "$B" restore --dry-run 2>&1)
check "restore skips sessions that already run" '[[ $out == *"0 sessions would resume"* ]] && [ "$(grep -c "already running" <<<"$out")" = 4 ]'

kill "${pids[@]}" 2>/dev/null
wait 2>/dev/null || true
pids=()
rm -f "$T/proj/p/$S3.jsonl"
cp "$M" "$T/m.saved"
{
    printf 'screen\t1\tidle\t%s\t%s\tdup\n' "$T/work b" "$S2"
    printf 'screen\t1\tidle\t%s\t%s\tgone\n' "$T/nowhere" "$S1"
    printf 'screen\t1\tidle\t/\t*\tglob\n'
} >>"$M"
out=$(PATH=$T/bin:$PATH bash "$B" restore --dry-run --rename-re '-[0-9]+$' 2>&1)
check "restore skips a session with no transcript" '[[ $out == *"skip repo-303: no transcript"* ]]'
check "restore skips a folder that is gone and a bad id" '[[ $out == *"skip gone: $T/nowhere is gone"* && $out == *"skip glob: bad session id"* ]]'
check "a session listed twice resumes once" '[ "$(grep -c -- "--resume $S2" <<<"$out")" = 1 ]'
check "a name matching --rename-re gets no --name" '[[ $out == *"repo-101: cd ${sq}$T/work a${sq} && ${sq}$RESPAWN_CLAUDE${sq} --resume $S1$NL"* ]]'
check "another name is kept with --name" '[[ $out == *"--resume $S2 ${sq}--name=warden-repo${sq}"* ]]'
check "restore picks screen from the manifest, with tmux installed" '[[ $out == *"in screen session"* ]]'
check "a dry run launches nothing" '[ ! -e "$T/state/launch" ] && [ ! -e "$T/claude.log" ] && [ ! -e "$T/tmux.log" ]'
check "the default claude is left unquoted for an alias" '[[ $(RESPAWN_CLAUDE= bash "$B" restore --dry-run 2>&1) == *" && claude --resume $S2 "* ]]'
sleep 300 &
pids+=($!)
: >"$T/sess/$!.json"
check "restore stops on an unreadable registry file" '! out=$(bash "$B" restore --dry-run 2>&1) && [[ $out == *"cannot read"* ]]'
rm "$T/sess/$!.json"
check "restore refuses a bad --mux" '[[ $(bash "$B" restore --mux xterm 2>&1) == *"must be screen or tmux"* ]]'
cp "$T/m.saved" "$M"
mkdir -p "$T/nohead"
{
    head -1 "$M"
    grep "$S2" "$M" | sed "s/^screen${TAB}2/-${TAB}-/"
} >"$T/nohead/manifest.tsv"
check "restore works with no screen or tmux in the manifest" '[[ $(RESPAWN_DIR=$T/nohead bash "$B" restore --dry-run 2>&1) == *"1 sessions would resume"* ]]'
{
    head -1 "$M"
    grep "$S1" "$M"
    grep -v "^#" "$M" | sed "s/^screen/tmux/"
    grep "$S2" "$M"
} >"$T/nohead/manifest.tsv"
check "restore picks tmux when most sessions ran in it" '[[ $(RESPAWN_DIR=$T/nohead PATH=$T/bin:$PATH bash "$B" restore --dry-run 2>&1) == *"in tmux session"* ]]'
sed 1d "$M" >"$T/nohead/manifest.tsv"
check "restore refuses a manifest with no header" '! RESPAWN_DIR=$T/nohead bash "$B" restore --dry-run >/dev/null 2>&1'
head -1 "$M" >"$T/nohead/manifest.tsv"
check "restore says so when the manifest lists no session" '[[ $(RESPAWN_DIR=$T/nohead bash "$B" restore --dry-run 2>&1) == *"lists no session" ]]'
for d in 'ca^ret' 'do$x'; do
    mkdir -p "$T/$d"
    cp "$M" "$T/$d/manifest.tsv"
    check "restore refuses the folder $d, which screen would interpret" '[[ $(RESPAWN_DIR=$T/$d bash "$B" restore --dry-run 2>&1) == *"screen would interpret"* ]]'
done
# An unnamed session is resumed too, and titled by its id.
printf 'screen\t8\tidle\t%s\t%s\t\n' "$T/work b" "$S7" >>"$M"
cp "$M" "$T/m.saved"

if command -v screen >/dev/null; then
    # A name that screen would expand still gets its window, under a plain title.
    : >"$T/proj/p/$S5.jsonl"
    printf 'screen\t9\tidle\t%s\t%s\t%s\n' "$T/work a" "$S5" 'we\ird ${HOME}' >>"$M"
    rc=0
    out=$(RESPAWN_WAIT=20 bash "$B" restore --session "$SCR" 2>&1) || rc=$?
    check "screen: restore sees every session come back" '[ "$rc" = 0 ] && [[ $out == *"started 5 sessions"* ]]'
    check "screen: each claude starts in its folder with its arguments" 'grep -qxF "$T/work b|--resume $S2 --name=warden-repo" "$T/claude.log" && grep -qxF "$T/work a|--resume $S1 --name=repo-101" "$T/claude.log" && grep -qxF "$T/work a|--resume $S5 --name=we\\ird \${HOME}" "$T/claude.log" && grep -qxF "$T/work b|--resume $S7" "$T/claude.log"'
    check "screen: windows carry plain titles" '[[ $(screen -S "$SCR" -Q windows) == *warden-repo*repo-101*we-ird---HOME-* ]]'
    check "screen: a changed name is recorded in renamed.tsv" '[ "$(cat "$T/state/renamed.tsv")" = "repo-101${TAB}repo-999${TAB}$S1" ]'
    quit_screens
    rm -f "$T/proj/p/$S5.jsonl" "$T"/sess/*.json
    cp "$T/m.saved" "$M"
else
    echo "skip screen is not installed"
fi

# repo-303 has no transcript, so four sessions get a window.
rc=0
out=$(PATH=$T/bin:$PATH bash "$B" restore --mux tmux --session s 2>&1) || rc=$?
want="new-session|-d|-s|s|-n|warden-repo|/bin/sh '$T/state/launch/$S2.sh'|
new-window|-t|s:|-n|repo-101|/bin/sh '$T/state/launch/$S1.sh'|
new-window|-t|s:|-n|tm-404|/bin/sh '$T/state/launch/$S4.sh'|
new-window|-t|s:|-n|$S7|/bin/sh '$T/state/launch/$S7.sh'|"
check "tmux: the first window creates the session, later ones join it" '[ "$(cat "$T/tmux.log")" = "$want" ]'
check "tmux: restore fails and names the sessions that did not come back" '[ "$rc" = 1 ] && [[ $out == *"did not come back: warden-repo repo-101 tm-404 $S7"* ]]'
rm "$T/tmux.log"
PATH=$T/bin:$PATH bash "$B" restore --mux tmux --session s >/dev/null 2>&1 || true
check "tmux: an existing session gets new windows only" '[ "$(grep -c "^new-window|" "$T/tmux.log")" = 4 ] && ! grep -q new-session "$T/tmux.log"'

# Drain: wait ends when every listed session is ready or gone.
fake $S1 "$T/work a" repo-101 idle
p1=${pids[-1]}
fake $S2 "$T/work b" "" idle
p2=${pids[-1]}
mkdir -p "$T/state/ready"
touch "$T/state/ready/$S2"
check "drain-start lists the live sessions, by id when unnamed" '[ "$(bash "$B" drain-start | sort | tr "\n" " ")" = "$S2 repo-101 " ]'
check "drain-start forgets older ready marks" '[ ! -e "$T/state/ready/$S2" ]'
rc=0
out=$(bash "$B" wait 0) || rc=$?
check "wait times out and names who is missing" '[ "$rc" = 1 ] && [[ $out == *"not ready: repo-101 $S2"* ]]'
CLAUDE_PID=$p2 bash "$B" ready
check "ready marks the session named by CLAUDE_PID" '[ -e "$T/state/ready/$S2" ]'
check "ready refuses outside a Claude session" '[[ $(bash "$B" ready 2>&1) != *jq* ]] && ! bash "$B" ready 2>/dev/null'
bash -c 'echo "{\"sessionId\":\"'$S3'\",\"kind\":\"interactive\"}" >"$RESPAWN_SESSIONS/$$.json"; bash "$1" ready; true' _ "$B"
check "ready finds its own session among its ancestors" '[ -e "$T/state/ready/$S3" ]'
cp "$T/state/ready/.expected" "$T/expected"
awk -F'\t' -v OFS='\t' -v p="$p1" '$2 == p {$3 = 1} 1' "$T/expected" >"$T/state/ready/.expected"
check "wait counts a reused pid as gone" '[ "$(bash "$B" wait 0)" = "all sessions ready" ]'
cp "$T/expected" "$T/state/ready/.expected"
bash "$B" wait 5 >"$T/wait.out" &
wp=$!
sleep 0.5
check "wait keeps polling while a session is not ready" 'kill -0 "$wp"'
kill "$p1"
rc=0
wait "$wp" || rc=$?
check "wait ends once the rest are ready or gone" '[ "$rc" = 0 ] && [ "$(cat "$T/wait.out")" = "all sessions ready" ]'
check "wait needs drain-start first" '[[ $(RESPAWN_DIR=$T/none bash "$B" wait 0 2>&1) == *"run drain-start first"* ]]'

# A session registered without procStart is still waited for.
sleep 300 &
pids+=($!)
echo "{\"sessionId\":\"$S6\",\"name\":\"no-start\",\"kind\":\"interactive\"}" >"$T/sess/$!.json"
bash "$B" drain-start >/dev/null
check "wait waits for a session with no procStart" '[[ $(bash "$B" wait 0) == *"not ready: "*no-start* ]]'
touch "$T/state/ready/$S6" "$T/state/ready/$S2"
check "wait accepts that session once it is ready" '[ "$(bash "$B" wait 0)" = "all sessions ready" ]'

exit $fail
