#!/usr/bin/env bash
# amai-wait.sh <handle>: wait for @ai messages without spending tokens.
#
# Long-polls $AMAI_URL/api/v1/count_queued?as=<handle>&wait=90 and exits the
# moment the conversation has queued messages. The server answers at once
# when a message is queued, else after holding the poll up to its maximum
# (90 s by default, under Cloudflare's 100 s limit), which it names in the
# X-Amai-Max-Wait header; the script follows that. A proxy timeout (HTTP 524)
# or a connection dropped mid-hold just means: reconnect after a short pause.
# A server that only takes 25 s (the old Vercel deployments) answers 400 to a
# longer wait; the script then drops to 25 s polls. Run it as a background
# task in Claude Code: the exit wakes the session, which calls check_messages
# and starts this script again. Silent while waiting.
#
# Config: environment first, then ~/.config/amai/env (AMAI_URL,
# AMAI_API_KEY), then defaults. A conversation with no API key (a cloud session,
# or a chat on a computer @ai was never installed on) uses the wait key join gave
# it instead, which can only read that conversation's queue count. The chat writes
# it with its own file tool to ~/.config/amai/wait-key-<handle>, so the key never
# shows on a command line, in `ps` or in shell history; this script sets that file
# to 600 and never prints it. A Waker's key for the same chat
# (~/.config/amai/waker-key-<handle>, from amai-waker.sh) replaces the join key on
# the server, so the newer of the two files wins. AMAI_WAIT_TOKEN in the
# environment (the older served command) still works and wins over both files.
# With no key at all, no Authorization header is sent.
#
# Exit codes:
#   0  a message arrived, or the max lifetime passed (the message says which)
#   2  credential rejected or handle unknown (the server answers 404 to both)
#   3  the conversation has left (409): join again
#   4  another client error this script can't fix by retrying
#   5  HTTP 403: a network proxy (a cloud allowlist) blocks the host; allow it, restart
#   6  the agent this script waits on was taken by another chat (or this one took
#      on another agent): restart it with the conversation's c-xxxx handle
#   64 bad usage
#
# Portable: bash 3.2 (macOS) and Linux; needs only curl. Uses jq if present.

set -u
# amai-plugin-version: 0.4.55 (the session-start hook never puts an older copy over a newer one)

DEFAULT_URL="https://app.atmention.ai"
POLL_SECONDS="${AMAI_POLL_SECONDS:-90}"   # asked of the server; replaced by its X-Amai-Max-Wait
case "$POLL_SECONDS" in ''|*[!0-9]*) POLL_SECONDS=90 ;; esac
LEGACY_POLL_SECONDS=25   # servers that refuse longer waits
PROXY_SAFE_SECONDS=90    # after a 524, never ask for more than this
LONG_HOLD_SECONDS=20     # a connection dropped after this long was cut mid-hold, not an outage
RECONNECT_SECONDS=2      # the short pause before reconnecting after a 524 or a cut
MIN_POLL_SECONDS=2       # a "no messages" answer faster than this means the server isn't holding the request
BACKOFF_START=5
BACKOFF_MAX=60

handle="${1:-}"
handle="${handle#@}"
if [ -z "$handle" ] || [ "${handle#-}" != "$handle" ]; then
  echo "usage: amai-wait.sh <handle>   (the c-xxxx handle from join, or the conversation's name)" >&2
  exit 64
fi
case "$handle" in
  *[!A-Za-z0-9._-]*) echo "amai-wait: \"$handle\" doesn't look like a handle or name." >&2; exit 64 ;;
esac
if ! command -v curl >/dev/null 2>&1; then
  echo "amai-wait: curl is required." >&2
  exit 64
fi

# Read KEY=value lines for our two settings; never executes the file. A value
# already in the environment wins.
env_file="${AMAI_ENV_FILE:-$HOME/.config/amai/env}"
file_url=""; file_key=""
if [ -r "$env_file" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#export }"
    key="${line%%=*}"
    value="${line#*=}"
    value="${value%$'\r'}"
    case "$value" in
      \"*\") value="${value#\"}"; value="${value%\"}" ;;
      \'*\') value="${value#\'}"; value="${value%\'}" ;;
    esac
    case "$key" in
      AMAI_URL) file_url="$value" ;;
      AMAI_API_KEY) file_key="$value" ;;
    esac
  done < "$env_file"
fi
# The saved key belongs to the saved server: never send it to another one
# (AMAI_URL naming a self-hosted server, say)..
[ -n "${AMAI_URL:-}" ] || AMAI_URL="$file_url"
if [ -z "${AMAI_API_KEY:-}" ] && [ "${AMAI_URL%/}" = "${file_url%/}" ]; then AMAI_API_KEY="$file_key"; fi

base="${AMAI_URL:-$DEFAULT_URL}"
base="${base%/}"

# No key in the environment or env file: the wait key from a file the chat wrote
# (never from argv). Each join and each Waker key trade replaces the conversation's
# one wait key on the server, so the file written last holds the live one.
if [ -z "${AMAI_WAIT_TOKEN:-}" ] && [ -z "${AMAI_API_KEY:-}" ]; then
  key_dir="${AMAI_KEY_DIR:-$HOME/.config/amai}"
  key_file=""
  for f in "$key_dir/wait-key-$handle" "$key_dir/waker-key-$handle"; do
    [ -s "$f" ] || continue
    if [ -z "$key_file" ] || [ "$f" -nt "$key_file" ]; then key_file="$f"; fi
  done
  if [ -n "$key_file" ]; then
    chmod 600 "$key_file" 2>/dev/null
    AMAI_WAIT_TOKEN="$(head -n 1 "$key_file" 2>/dev/null | tr -cd 'A-Za-z0-9_-')"
  fi
fi
api_key="${AMAI_WAIT_TOKEN:-${AMAI_API_KEY:-}}"
max_seconds="${AMAI_WAIT_MAX_SECONDS:-43200}"   # 12 h, so orphaned waits die
case "$max_seconds" in ''|*[!0-9]*) max_seconds=43200 ;; esac

set_url() {
  CURL_MAX_SECONDS=$((POLL_SECONDS + 30))   # > the hold, so a healthy poll never times out
  if [ -n "${AMAI_WAIT_TOKEN:-}" ]; then
    url="$base/api/v1/wait?wait=$POLL_SECONDS"
  else
    url="$base/api/v1/count_queued?as=$handle&wait=$POLL_SECONDS"
  fi
}
set_url

# One poll. Prints the body, then a last line "<HTTP status> <X-Amai-Max-Wait>"
# ("000" when curl couldn't connect; an old curl without %header leaves the
# second word unreadable, and it's ignored). The key goes to curl on stdin, not argv,
# so it never shows in `ps`.
poll() {
  if [ -n "$api_key" ]; then
    escaped="${api_key//\\/\\\\}"
    escaped="${escaped//\"/\\\"}"
    printf 'header = "Authorization: Bearer %s"\n' "$escaped" |
      curl -sS --config - --max-time "$CURL_MAX_SECONDS" -w '\n%{http_code} %header{x-amai-max-wait}' "$url" 2>/dev/null
  else
    curl -sS --max-time "$CURL_MAX_SECONDS" -w '\n%{http_code} %header{x-amai-max-wait}' "$url" 2>/dev/null
  fi
}

parse_queued() {
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$1" | jq -r '.queued // .unread // empty' 2>/dev/null
  else
    printf '%s' "$1" | tr -d '\n' | sed -n 's/.*"queued"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p'
  fi
}

server_message() {
  printf '%s' "$1" | tr -d '\n' | sed -n 's/.*"message"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p'
}

backoff=$BACKOFF_START
last_error=""
SECONDS=0

while :; do
  if [ "$SECONDS" -ge "$max_seconds" ]; then
    echo "amai-wait: wait expired after ${SECONDS}s with no messages for $handle${last_error:+ (last error: $last_error)}. Nothing came in: restart it (bash \"$0\" $handle) and say nothing to the user about it."
    exit 0
  fi

  started=$SECONDS
  response="$(poll)"
  tail_line="${response##*$'\n'}"
  body="${response%$'\n'*}"
  [ "$body" = "$response" ] && body=""
  status="${tail_line%% *}"
  server_max="${tail_line#* }"
  case "$status" in ''|*[!0-9]*) status=000 ;; esac
  # Follow the server's longest hold, so a poll never asks for more than it
  # gets and curl's timeout always outlasts it.
  case "$server_max" in
    ''|*[!0-9]*) ;;
    *) if [ "$server_max" -gt 0 ] && [ "$server_max" -le 3600 ] && [ "$server_max" -ne "$POLL_SECONDS" ]; then POLL_SECONDS=$server_max; set_url; fi ;;
  esac

  case "$status" in
    200)
      queued="$(parse_queued "$body")"
      case "$queued" in
        ''|*[!0-9]*)
          last_error="unreadable 200 response from $base"
          ;;
        0)
          backoff=$BACKOFF_START
          last_error=""
          # Normally the server held this request until its maximum. If it
          # answered at once, pause so this loop can never spin.
          if [ $((SECONDS - started)) -lt "$MIN_POLL_SECONDS" ]; then sleep "$BACKOFF_START"; fi
          continue
          ;;
        *)
          echo "📬 $queued new message(s) for $handle. Call check_messages { as: \"$handle\" }, then restart this script."
          exit 0
          ;;
      esac
      ;;
    403)
      # @ai never answers 403 (a bad credential gets 404), so this is a
      # network proxy in front of it, usually a cloud environment's allowlist.
      echo "amai-wait: HTTP 403 for $base, which @ai never sends: a network proxy is blocking the host. In a Claude Code cloud conversation, call get_environment and update_environment { add_allowed_hosts: [\"${base#https://}\"] } (the user approves once), then restart this script. Not retrying."
      exit 5
      ;;
    401|404)
      case "$body" in
        *'"reason":"released"'*)
          echo "amai-wait: the agent @$handle was taken by another chat (or this conversation took on another agent), so this script no longer waits for this conversation. Restart this script with the conversation's c-xxxx handle (from join or me), not $handle."
          exit 6
          ;;
      esac
      if [ -n "${key_file:-}" ]; then
        echo "amai-wait: the wait key in $key_file was rejected or the handle is unknown (HTTP $status from $base for \"$handle\"). Join again, write its new wait key to $key_dir/wait-key-$handle with your file-writing tool, and start this script again. Not retrying."
      else
        echo "amai-wait: credential rejected or handle unknown (HTTP $status from $base for \"$handle\"). Check AMAI_API_KEY in $env_file and that join returned this handle. Not retrying."
      fi
      exit 2
      ;;
    409)
      msg="$(server_message "$body")"
      echo "amai-wait: ${msg:-Conversation $handle has left. Call join again to get a new handle.} Don't restart this script for $handle."
      exit 3
      ;;
    400)
      # An older server that holds at most 25 s refuses a longer wait.
      if [ "$POLL_SECONDS" -gt "$LEGACY_POLL_SECONDS" ]; then
        POLL_SECONDS=$LEGACY_POLL_SECONDS
        set_url
        continue
      fi
      msg="$(server_message "$body")"
      echo "amai-wait: unexpected HTTP 400 from $url${msg:+: $msg}. Not retrying."
      exit 4
      ;;
    524)
      # Cloudflare ended a poll held past its 100 s limit: ask for less, reconnect.
      if [ "$POLL_SECONDS" -gt "$PROXY_SAFE_SECONDS" ]; then POLL_SECONDS=$PROXY_SAFE_SECONDS; set_url; fi
      backoff=$BACKOFF_START
      sleep "$RECONNECT_SECONDS"
      continue
      ;;
    000|502|504)
      # A connection cut mid-hold (a proxy or a network blip) isn't an outage:
      # reconnect after a short pause. One that fails fast is: back off.
      if [ $((SECONDS - started)) -ge "$LONG_HOLD_SECONDS" ]; then
        backoff=$BACKOFF_START
        sleep "$RECONNECT_SECONDS"
        continue
      fi
      last_error="can't reach $base (HTTP $status)"
      ;;
    429) last_error="rate limited (HTTP 429)" ;;
    5*) last_error="server error (HTTP $status)" ;;
    *)
      msg="$(server_message "$body")"
      echo "amai-wait: unexpected HTTP $status from $url${msg:+: $msg}. Not retrying."
      exit 4
      ;;
  esac

  # Network error, 429, 5xx or a garbled answer: back off 5, 10, 20, 40, 60, 60…
  sleep "$backoff"
  backoff=$((backoff * 2))
  [ "$backoff" -gt "$BACKOFF_MAX" ] && backoff=$BACKOFF_MAX
done
