#!/usr/bin/env bash
# amai-session-end.sh: the @ai plugin's SessionEnd hook.
#
# Leaves @ai for the conversation that is ending (`leave { as }`), so
# it stops being listed as live and lets go of the agent it holds; messages are kept.
# The handle file (~/.config/amai/conversations/<session_id>) stays, so a
# resumed conversation rejoins with the same handle.
#
# Claude Code gives SessionEnd hooks a 1.5-second budget, so the call runs
# in the background (with its own 5-second limit) and the hook returns at
# once. It runs in a session of its own (setsid, or perl's on macOS, which
# has no setsid command), so it isn't stopped along with the hook's process
# group when Claude Code quits. Never fails: every path exits 0.

set -u
input="$(cat 2>/dev/null || true)"
session_id="$(printf '%s' "$input" | tr -d '\n' | sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([A-Za-z0-9_-]*\)".*/\1/p' | head -n 1)"
[ -n "$session_id" ] || exit 0
config_dir="${AMAI_CONFIG_DIR:-$HOME/.config/amai}"
handle_file="$config_dir/conversations/$session_id"
rm -f "$handle_file.listen" 2>/dev/null   # the hooks module's note (hooks/wake.ts)
[ -r "$handle_file" ] || exit 0
handle="$(head -n 1 "$handle_file" | tr -cd 'a-z0-9-')"
[ -n "$handle" ] || exit 0

env_file="${AMAI_ENV_FILE:-$config_dir/env}"
if [ -r "$env_file" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#export }"; k="${line%%=*}"; v="${line#*=}"; v="${v%$'\r'}"
    v="${v#\"}"; v="${v%\"}"; v="${v#\'}"; v="${v%\'}"
    case "$k" in
      AMAI_URL) [ -n "${AMAI_URL:-}" ] || AMAI_URL="$v" ;;
      AMAI_API_KEY) [ -n "${AMAI_API_KEY:-}" ] || AMAI_API_KEY="$v" ;;
    esac
  done < "$env_file"
fi
base="${AMAI_URL:-}"; base="${base%/}"
key="${AMAI_API_KEY:-}"
[ -n "$base" ] && [ -n "$key" ] || exit 0

escaped="${key//\\/\\\\}"; escaped="${escaped//\"/\\\"}"
detached() {
  if command -v setsid >/dev/null 2>&1; then setsid "$@"
  elif command -v perl >/dev/null 2>&1; then perl -MPOSIX=setsid -e 'setsid(); exec @ARGV' -- "$@"
  else "$@"
  fi
}
(
  printf 'header = "Authorization: Bearer %s"\n' "$escaped" |
    detached curl -sS --config - --max-time 5 -X POST -H 'Content-Type: application/json' \
      --data-binary "{\"as\":\"$handle\"}" "$base/api/v1/leave" >/dev/null 2>&1
) </dev/null >/dev/null 2>&1 &
exit 0
