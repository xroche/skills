#!/bin/bash
# Print a session's context use as a percent of the auto-compact window.
# Usage: context-pct.sh [-v] <sessionId | transcript.jsonl>
# -v adds the token count and the source of the number.
set -euo pipefail

# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

verbose=false
if [ "${1:-}" = -v ]; then
    verbose=true
    shift
fi
arg=${1:?usage: context-pct.sh [-v] <sessionId|transcript.jsonl>}

if [ -f "$arg" ]; then
    log=$arg
    sid=$(basename "$arg" .jsonl)
else
    sid=$arg
    log=$(find "$AC_PROJECTS" -maxdepth 2 -name "$sid.jsonl" -print -quit 2>/dev/null || true)
fi

# Last main-thread usage. Subagents write their own files under subagents/.
tokens=""
if [ -n "$log" ] && [ -r "$log" ]; then
    line=$(tac "$log" | command grep -F '"type":"assistant"' | command grep -m1 -F '"cache_read_input_tokens"' || true)
    [ -z "$line" ] || tokens=$(jq -r '.message.usage | (.input_tokens + .cache_read_input_tokens + .cache_creation_input_tokens)' <<<"$line" 2>/dev/null || true)
fi

# Opt-in: the status line's own percentage, cached by the user's script.
cache="$AC_CONTEXT/$sid.json"
cpct=""
ctok=""
if [ -r "$cache" ]; then
    cpct=$(ac_get "$cache" pct)
    ctok=$(ac_get "$cache" tokens)
    cpct=${cpct%%.*}
fi

src=window
window=$AC_WINDOW
if [ -n "$cpct" ] && [ -n "$ctok" ] && [ "$ctok" = "${tokens:-$ctok}" ]; then
    # Same turn as the transcript, so the harness's own number is exact.
    pct=$cpct
    tokens=$ctok
    src=statusline
else
    [ -n "$tokens" ] || {
        echo "context-pct: no usage for $arg" >&2
        exit 1
    }
    # An older cache still gives the window; rounding makes it rough below 10%.
    if [ -n "$cpct" ] && [ -n "$ctok" ] && [ "$cpct" -ge 10 ]; then
        window=$((ctok * 100 / cpct))
        src=statusline-window
    fi
    pct=$((tokens * 100 / window))
fi

if $verbose; then
    printf '%s%% %s tokens (%s)\n' "$pct" "$tokens" "$src"
else
    printf '%s\n' "$pct"
fi
