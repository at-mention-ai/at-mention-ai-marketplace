#!/usr/bin/env bash
# amai-session-wake.sh: the @ai plugin's second SessionStart hook.
#
# A new session joins at once (amai-session-start.sh), but the model only
# starts its wait script (and whatever the server's extensions ask it to
# start) on its first turn. Until the person types something, messages to it
# wait.
# Claude Code runs this hook in the background with asyncRewake: when it
# exits 2, its stderr wakes the idle session as a system reminder. So it:
#   1. Waits (up to 20 s) for the join hook's note for this session
#      (~/.config/amai/conversations/<session_id>.start: "<handle> <first>",
#      then what to start first). No note (not joined: a scripted run,
#      AMAI_AUTOJOIN=0, no key, join failed): exits 0, silent.
#   2. Something to start first (the server's `start_first`): exits 2 at
#      once, so the session starts its wait script and that without waiting
#      for the person.
#   3. Otherwise waits for messages (amai-wait.sh from the plugin) and exits 2
#      when one arrives, so the session reads it. It steps aside (exit 0,
#      silent) once the session runs its own wait script, on any error, and
#      before the hook's timeout (7200 s in hooks.json).
#   With the plugin's hooks module listening (opt-in with AMAI_WAKE=hooks: a
#   fresh conversations/<session_id>.listen note, Claude Code 2.1.301+), step 2 leaves
#   out the wait script and step 3 is skipped: the module wakes the session.
# Never fails the session: every path but a wake exits 0.

set -u
input="$(cat 2>/dev/null || true)"
. "$(dirname "$0")/amai-hook-app.sh" && amai_other_app "$input" && exit 0   # Grok Build runs these hooks too
field() { printf '%s' "$input" | tr -d '\n' | sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n 1; }

config_dir="${AMAI_CONFIG_DIR:-$HOME/.config/amai}"
export AMAI_ENV_FILE="${AMAI_ENV_FILE:-$config_dir/env}"   # amai-wait.sh reads the key from it
here="$(cd "$(dirname "$0")" && pwd)"
budget="${AMAI_EARLY_WAIT_SECONDS:-7000}"   # under the hook's 7200 s timeout
case "$budget" in ''|*[!0-9]*) budget=7000 ;; esac
chunk="${AMAI_EARLY_WAIT_CHUNK:-300}"       # how often to look for the session's own wait
case "$chunk" in ''|*[!0-9]*) chunk=300 ;; esac

session_id="$(field session_id)"
case "$session_id" in ''|*[!A-Za-z0-9_-]*) exit 0 ;; esac
note="$config_dir/conversations/$session_id.start"
# Only a note written in the last minute is this start's: one left from an
# earlier start is stale.
fresh() { [ -s "$note" ] && [ -n "$(find "$note" -mmin -1 2>/dev/null)" ]; }

SECONDS=0
until fresh; do
  [ "$SECONDS" -ge 20 ] && exit 0
  sleep 1
done
read -r handle first < "$note" 2>/dev/null || exit 0
first_text="$(sed -n '2,$p' "$note" 2>/dev/null)"
rm -f "$note" 2>/dev/null
case "$handle" in c-*) ;; *) exit 0 ;; esac
case "$handle" in *[!a-z0-9-]*) exit 0 ;; esac

wait_cmd="bash ~/.config/amai/bin/amai-wait.sh $handle"
bg="in the background with the Bash tool (run_in_background: true, timeout: 7200000)"

# The plugin's hooks module (hooks/wake.ts, Claude Code 2.1.301+, opt-in with
# AMAI_WAKE=hooks) wakes this session itself: no wait script to start, nothing to wait for here.
listen_note="$config_dir/conversations/$session_id.listen"
listening=0
[ -s "$listen_note" ] && [ -n "$(find "$listen_note" -mmin -1 2>/dev/null)" ] && listening=1

if [ "$first" = "first" ] && [ -n "$first_text" ]; then
  if [ "$listening" = 1 ]; then
    echo "@ai: start now, without waiting for the user: $first_text Then stop; say only what the start context asks you to tell the user, if anything." >&2
  else
    echo "@ai: start now, without waiting for the user: \`$wait_cmd\` $bg, and $first_text Then stop; say only what the start context asks you to tell the user, if anything." >&2
  fi
  exit 2
fi
[ "$listening" = 1 ] && exit 0

# The session's own wait script runs: it wakes the session itself.
own_wait() { pgrep -f "\.config/amai/bin/amai-wait\.sh $handle\$" >/dev/null 2>&1; }

while [ "$SECONDS" -lt "$budget" ]; do
  own_wait && exit 0
  left=$((budget - SECONDS)); [ "$left" -gt "$chunk" ] && left=$chunk
  out="$(AMAI_WAIT_MAX_SECONDS="$left" bash "$here/amai-wait.sh" "$handle" 2>/dev/null)" || exit 0
  case "$out" in
    *"new message"*)
      own_wait && exit 0
      echo "@ai: $out Also start \`$wait_cmd\` $bg first, as this session's start context says, so later messages wake you too." >&2
      exit 2
      ;;
  esac
done
exit 0
