#!/bin/bash
# Started detached by the Stop hook: run the injector once the session is idle,
# and record the outcome on the request.
# Usage: fire.sh <claude-pid> <key> <token-hash>
set -euo pipefail

AC_ME=fire
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

pid=${1:?usage: fire.sh <pid> <key> <token-hash>}
key=${2:?usage: fire.sh <pid> <key> <token-hash>}
tag=${3:?usage: fire.sh <pid> <key> <token-hash>}
req=$(ac_req "$key")
mark=$req.sent

ours() { [ -r "$req" ] && [ "$(ac_get "$req" token_hash)" = "$tag" ] && [ "$(ac_get "$req" state)" = "$1" ]; }

ac_lock "$key"
ours armed || exit 0
sid=$(ac_get "$req" session_id)
tool_use=$(ac_get "$req" tool_use_id)
transcript=$(ac_get "$req" transcript)
rm -f "$mark"
fired_at=$(ac_now)
ac_set "$req" "$(jq -nc --argjson t "$fired_at" --arg f "$(ac_key $$)" '{state: "fired", fired_at: $t, fire_key: $f}')"
exec 9>&-

rc=0
if [ "$(ac_get "$req" action)" = rename ]; then
    name=$(ac_get "$req" name)
    bash "$AC_BIN/inject.sh" --key "$key" --rename "$name" "$pid" "$sid" || rc=$?
    ac_lock "$key"
    if [ "$rc" = 0 ]; then
        ! ours fired || {
            ac_set "$req" "$(jq -nc --argjson t "$(ac_now)" '{state: "done", done_at: $t}')"
            mv -f "$req" "$req.last"
        }
        ac_log "renamed pid=$pid to $name"
        exit 0
    fi
else
    bash "$AC_BIN/inject.sh" --mark "$mark" --key "$key" --tool-use "$tool_use" --transcript "$transcript" "$pid" "$sid" || rc=$?
    ac_lock "$key"
fi
# SessionStart may have recorded this clear already, and may have removed the mark.
[ "$rc" != 0 ] || {
    ac_note_clear "$key" "$fired_at"
    ac_log "injector ok pid=$pid"
    exit 0
}
case $rc in
3)
    # The session moved on without us: nothing to resume.
    ! ours fired || rm -f "$req"
    ac_log "dropped pid=$pid: the session moved before /clear was typed"
    ;;
4)
    # The next Stop re-arms a confirmed request.
    ! ours fired || ac_set "$req" '{"state":"confirmed"}'
    ac_log "disarmed pid=$pid: never idle"
    ;;
7)
    # The session went on after request-clear: the hook tells the model to ask again.
    ! ours fired || ac_set "$req" '{"state": "failed", "rc": 7}'
    ac_log "cancelled pid=$pid: the session went on after request-clear"
    ;;
*)
    ! ours fired || ac_set "$req" "$(jq -nc --argjson rc "$rc" '{state: "failed", rc: $rc}')"
    ac_log "INJECTOR FAILED rc=$rc pid=$pid"
    ;;
esac
exit "$rc"
