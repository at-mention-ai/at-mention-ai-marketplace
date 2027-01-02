#!/usr/bin/env bash
# amai-wait.sh [own-key] <handle>: wait for @ai messages without spending tokens.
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
# shows on a command line, in `ps` or in shell history; this script sets that
# folder to 700 and the file to 600, and never prints it. A Waker's key for the same chat
# (~/.config/amai/waker-key-<handle>, from amai-waker.sh) replaces the join key on
# the server, so the newer of the two files wins. AMAI_WAIT_TOKEN in the
# environment (the older served command) still works and wins over both files.
# With no key at all, no Authorization header is sent.
#
# Started with AMAI_URL in the environment, a wait key the chat wrote for this
# handle wins over a key saved for that server in env or env.<host>: it is that
# chat's own (a chat that joined through a connector sign-in, maybe as another
# account on the same server). Started with no server named (the plugin's own
# command), the saved key is used as before.
#
# A second @ai server (say a personal one beside work's): its key goes in
# ~/.config/amai/env.<host> (AMAI_URL and AMAI_API_KEY of that server), beside
# the first server's env. AMAI_URL=<that server> picks that file; with no server
# named, a handle the first server doesn't know is tried on each server saved in
# an env.<host> file, each with its own key. AMAI_ENV_FILE names one file instead.
#
# own-key (for an app that shows what its file tool writes, such as Devin): with no
# API key here, the script makes the wait key itself, so it's never shown. It keeps
# the key in ~/.config/amai/own-wait-key-<handle>, readable only by this user from
# the moment it exists, with the server it's for on the second line, and prints only
# its SHA-256. The chat passes that to check_messages as wait_key_hash, over its own
# signed-in connection; until then the server doesn't know the key, so the script
# keeps trying for OWN_KEY_SECONDS. The hash can't be turned back into the key.
# The files above aren't used. With an API key here, own-key changes nothing.
# It comes before the handle, which differs in every chat: an app that remembers a yes
# by how a command starts can then remember one that fits them all.
#
# Exit codes:
#   0  a message arrived, or (only for a listener started with no app to watch, or
#      with AMAI_WAIT_MAX_SECONDS set) its lifetime passed; the message says which.
#      A listener whose app it watches never stops just because nothing came in:
#      the parent watch (exit 7) ends it when the app goes away.
#   2  credential rejected or handle unknown (the server answers 404 to both)
#   3  the conversation has left (409): join again with the same handle, then restart
#   4  another client error this script can't fix by retrying, including @ai's
#      own 403 (a JSON body with "error": this chat may not wait on that handle)
#      and an AMAI_URL on plain http:// for a host that isn't this computer
#   5  any other HTTP 403 (HTML or empty): a network proxy (a cloud allowlist)
#      blocks the host; allow it, restart
#   6  the agent this script waits on was taken by another chat (or this one took
#      on another agent): restart it with the conversation's c-xxxx handle
#   7  the app that started it (Claude Code, Devin, droid, a terminal...) has
#      ended (closed, crashed or killed): nobody is listening, so the chat must
#      stop showing as Awake
#   8  can't run from here: ~/.config/amai/env (or its folder) exists but can't
#      be read, or, in a sandbox, the server was never reached.
#      Not in a sandbox (the usual case), a listener that can't reach the server
#      never gives up: it keeps trying quietly, backing off 5, 10, 20, 40, 60, 60…
#      seconds, and ends only when a message comes in, so a network that's down
#      for a while wakes nobody.
#      In a sandbox it gives up instead, so the chat can start it outside the
#      sandbox. A sandbox is: Antigravity (its language server or its `agy` CLI
#      started the listener), Codex's sandbox with the network off (it sets
#      CODEX_SANDBOX_NETWORK_DISABLED=1), a bwrap between the app and the
#      listener, or AMAI_WAIT_SANDBOXED=1 (AMAI_WAIT_SANDBOXED=0 says it never is). A sandbox fails every try at
#      once (the name doesn't resolve, or the connection is refused or denied:
#      curl 5, 6 or 7 within a couple of seconds), so when every try fails that
#      way it stops after AMAI_WAIT_CONNECT_SECONDS (15 s). If any try was slow
#      or timed out (a busy computer, a network that's coming back), it keeps
#      trying for AMAI_WAIT_SLOW_CONNECT_SECONDS (60 s) first. Once a poll has
#      reached the server, outages are retried as before. Time the computer spent
#      asleep doesn't count: a try or pause that took far longer than it can (a Mac
#      that slept mid-wait) starts the first-connection clock again, with the
#      longer budget, so a listener started just before sleep connects after.
#   64 bad usage
#
# Parent watch: at launch the script notes the app that started it: the first
# process above it that isn't a shell or a wrapper (sh, bash, zsh, env,
# timeout...), so Claude Code's `claude`, Devin's `devin`, Factory's `droid`,
# Antigravity's language server, Copilot's VS Code, or a terminal. It stops with
# exit 7 within 5 s of that process ending (or its PID being reused by
# another process), so a closed terminal, crash or kill stops the chat showing as
# Awake. So a watched listener has no lifetime limit: it waits until a message
# comes in or its app ends, and never wakes its chat just to be restarted.
# Started detached (nothing but shells between it and PID 1, as with a helper
# script run by launchd or `nohup ... &` from a shell that has since exited),
# there's no app to watch: it then stops after 12 h (AMAI_WAIT_MAX_SECONDS), so a
# listener left behind still ends.
# AMAI_WAIT_WATCH_PARENT=0 turns the watch off (and with it, finding a sandbox by
# the app's name).
#
# Portable: bash 3.2 (macOS) and Linux; needs only curl. Uses jq if present.

set -u
# amai-plugin-version: 0.4.96 (the session-start hook never puts an older copy over a newer one)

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
REFRESH_SECONDS="${AMAI_WAIT_REFRESH_SECONDS:-60}"   # how often it looks for a newer copy while waiting
case "$REFRESH_SECONDS" in ''|*[!0-9]*) REFRESH_SECONDS=60 ;; esac
CONNECT_TIMEOUT=20       # curl's limit on connecting (not on the held poll)
CONNECT_GRACE="${AMAI_WAIT_CONNECT_SECONDS:-15}"   # never reached the server by then, every try refused at once: exit 8
case "$CONNECT_GRACE" in ''|*[!0-9]*) CONNECT_GRACE=15 ;; esac
SLOW_CONNECT_GRACE="${AMAI_WAIT_SLOW_CONNECT_SECONDS:-60}"   # the same, when any try was slow or timed out
case "$SLOW_CONNECT_GRACE" in ''|*[!0-9]*) SLOW_CONNECT_GRACE=60 ;; esac
[ "$SLOW_CONNECT_GRACE" -lt "$CONNECT_GRACE" ] && SLOW_CONNECT_GRACE=$CONNECT_GRACE
OWN_KEY_SECONDS="${AMAI_WAIT_OWN_KEY_SECONDS:-180}"   # own-key: how long the server may not know the key yet
case "$OWN_KEY_SECONDS" in ''|*[!0-9]*) OWN_KEY_SECONDS=180 ;; esac
OWN_KEY_RETRY_SECONDS=3
FAST_FAIL_SECONDS=3      # a refusal that came back sooner than this is a sandbox's (or no network's), not a slow one
SLEEP_SLACK="${AMAI_WAIT_SLEEP_SLACK_SECONDS:-30}"   # a try or pause this much past its own limit means the computer slept
case "$SLEEP_SLACK" in ''|*[!0-9]*) SLEEP_SLACK=30 ;; esac

own_key=""; if [ "${1:-}" = own-key ]; then own_key=1; shift; fi
handle="${1:-}"
handle="${handle#@}"
if [ -z "$handle" ] || [ "${handle#-}" != "$handle" ]; then
  echo "usage: amai-wait.sh [own-key] <handle>   (the c-xxxx handle from join, or the conversation's name)" >&2
  exit 64
fi
case "$handle" in
  *[!A-Za-z0-9._-]*) echo "amai-wait: \"$handle\" doesn't look like a handle or name." >&2; exit 64 ;;
esac
if ! command -v curl >/dev/null 2>&1; then
  echo "amai-wait: curl is required." >&2
  exit 64
fi

# Staying current. Run as ~/.config/amai/bin/amai-wait.sh (the stable copy the
# plugin's session-start hook makes), the script looks for a newer copy: one a
# newer installed @ai plugin bundles (Claude Code's installed_plugins.json says
# where each installed plugin lives), or a newer stable copy another listener
# already put in place. Then it installs it as the stable copy and switches to
# it in place (exec: same process, same app watched, the rest of its lifetime
# carried over), without waking the chat. It looks at launch and about once a
# minute while waiting, so after `claude plugin update` and /reload-plugins
# (which doesn't run the session-start hook) every listener on the computer,
# whichever app started it, moves to the new script within a poll or two.
# Never moves to an older or equal version ("amai-plugin-version" line).
# A copy run from anywhere else (the plugin's own folder, a downloaded copy)
# never does this. AMAI_WAIT_REFRESH=0 turns it off.
version_line() { sed -n 's/^# amai-plugin-version: \([0-9.]*\).*/\1/p' "$1" 2>/dev/null | head -n 1; }
# Whether dotted version $1 is newer than $2.
version_gt() { awk -v a="$1" -v b="$2" 'BEGIN { n = split(a, x, "."); m = split(b, y, "."); k = n > m ? n : m; for (i = 1; i <= k; i++) { if (x[i] + 0 > y[i] + 0) exit 0; if (x[i] + 0 < y[i] + 0) exit 1 } exit 1 }'; }
running_version="$(version_line "$0")"
stable_dir="$(cd "${AMAI_CONFIG_DIR:-$HOME/.config/amai}/bin" 2>/dev/null && pwd -P)"
self_path="$(cd "$(dirname "$0")" 2>/dev/null && pwd -P)/$(basename "$0")"
refresh_on=0
if [ "${AMAI_WAIT_REFRESH:-1}" != 0 ] && [ -n "$running_version" ] && [ -n "$stable_dir" ] && [ "$self_path" = "$stable_dir/amai-wait.sh" ]; then
  refresh_on=1
fi
# The bundled amai-wait.sh of each installed at-mention-ai plugin, one per line.
plugin_copies() {
  local list="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/plugins/installed_plugins.json"
  [ -r "$list" ] || return 0
  tr ',{}[]' '\n\n\n\n\n' < "$list" 2>/dev/null |
    sed -n 's/^[[:space:]]*"installPath"[[:space:]]*:[[:space:]]*"\([^"]*\/at-mention-ai\/[0-9][0-9.]*\)\/*"[[:space:]]*$/\1\/bin\/amai-wait.sh/p'
}
# Switch to a newer copy, if there is one. $1: seconds of lifetime left, if known.
refresh_listener() {
  [ "$refresh_on" = 1 ] || return 0
  local stable="$stable_dir/amai-wait.sh" best="" best_v="$running_version" f v tmp
  v="$(version_line "$stable")"
  if [ -n "$v" ] && version_gt "$v" "$best_v"; then best="$stable"; best_v="$v"; fi
  while IFS= read -r f; do
    [ -f "$f" ] && head -n 1 "$f" 2>/dev/null | grep -qx '#!/usr/bin/env bash' || continue
    v="$(version_line "$f")"
    if [ -n "$v" ] && version_gt "$v" "$best_v"; then best="$f"; best_v="$v"; fi
  done <<EOF
$(plugin_copies)
EOF
  [ -n "$best" ] || return 0
  if [ "$best" != "$stable" ]; then
    tmp="$(mktemp "$stable_dir/.amai-wait.sh.XXXXXX" 2>/dev/null)" &&
      if cp "$best" "$tmp" 2>/dev/null && chmod 755 "$tmp" && mv -f "$tmp" "$stable" 2>/dev/null; then best="$stable"; else rm -f "$tmp" 2>/dev/null; fi
  fi
  [ -r "$best" ] || return 0
  stop_watchdog
  # Carried over: the lifetime left (if it has one), whether it's in a sandbox, the app being watched (the new copy can't find it again once the shell that
  # started this script has exited), and whether a poll ever reached the server (so an outage stays retried).
  [ -n "${1:-}" ] && export AMAI_WAIT_MAX_SECONDS="$1"
  if [ -n "${app_pid:-}" ]; then export AMAI_WAIT_APP_PID="$app_pid" AMAI_WAIT_APP_NAME="$app_name" AMAI_WAIT_APP_START="$app_start"; fi
  [ -n "${sandboxed:-}" ] && export AMAI_WAIT_SANDBOXED="$sandboxed"
  [ -n "${reached:-}" ] && export AMAI_WAIT_REACHED=1
  shopt -s execfail
  exec bash "$best" ${own_key:+own-key} "$handle"
  refresh_on=0   # couldn't start it: carry on as this version
}
stop_watchdog() { :; }
refresh_listener

# Read KEY=value lines for our two settings; never executes the file. A value
# already in the environment wins.
env_file="${AMAI_ENV_FILE:-$HOME/.config/amai/env}"
file_url=""; file_key=""
# There but unreadable (a sandbox, usually): say so now, rather than carry on
# without the key and retry a network the same sandbox blocks.
if [ -e "$env_file" ] && ! { : < "$env_file"; } 2>/dev/null; then
  echo "amai-wait: can't read $env_file (sandboxed?). Run this outside the sandbox."
  exit 8
fi
# Antigravity's sandbox hides the file itself (it doesn't even exist, as far as
# this script can tell) but not its folder, which then can't be listed.
env_dir="$(dirname "$env_file")"
if [ -d "$env_dir" ] && ! ls -A "$env_dir" >/dev/null 2>&1; then
  echo "amai-wait: can't read $env_dir (sandboxed?). Run this outside the sandbox."
  exit 8
fi
# Sets file_url and file_key from env file $1 (both empty if it can't be read).
read_env() {
  local line key value
  file_url=""; file_key=""
  [ -r "$1" ] || return 0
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
  done < "$1"
}
read_env "$env_file"

# A second @ai server (a personal one beside work's, say): its key is saved
# beside the first, in ~/.config/amai/env.<host> (env.atmention.example.com, or
# env.localhost:3400), with that server's AMAI_URL in it. A file whose AMAI_URL
# isn't that server's is never used for it. Not when AMAI_ENV_FILE names the file.
# Prints the host[:port] of URL $1.
url_host() { local h="${1#*://}"; h="${h%%/*}"; printf '%s' "${h##*@}"; }
env_url_given="${AMAI_URL:-}"
key_given="${AMAI_API_KEY:-}"
if [ -z "${AMAI_ENV_FILE:-}" ] && [ -z "$key_given" ] && [ -n "$env_url_given" ] && [ "${env_url_given%/}" != "${file_url%/}" ]; then
  server_env="$env_dir/env.$(url_host "$env_url_given")"
  saved_url="$file_url"; saved_key="$file_key"
  read_env "$server_env"
  if [ -n "$file_key" ] && [ "${file_url%/}" = "${env_url_given%/}" ]; then
    env_file="$server_env"
  else
    file_url="$saved_url"; file_key="$saved_key"
  fi
fi
# Started with the server named, by a chat that wrote a wait key for this handle
# (a chat that joined through a connector sign-in, perhaps as another account
# than the one saved for that same server): that key is this chat's own, so it
# wins over any key saved for the server. Not with own-key, and not when the
# environment gives a key itself.
chat_key_file=""
if [ -z "$own_key" ] && [ -n "$env_url_given" ] && [ -z "$key_given" ] && [ -z "${AMAI_WAIT_TOKEN:-}" ]; then
  for f in "${AMAI_KEY_DIR:-$HOME/.config/amai}/wait-key-$handle" "${AMAI_KEY_DIR:-$HOME/.config/amai}/waker-key-$handle"; do
    [ -s "$f" ] && chat_key_file="$f"
  done
fi
# The saved key belongs to the saved server: never send it to another one
# (AMAI_URL naming a self-hosted server, say)..
[ -n "${AMAI_URL:-}" ] || AMAI_URL="$file_url"
if [ -z "${AMAI_API_KEY:-}" ] && [ -z "$chat_key_file" ] && [ "${AMAI_URL%/}" = "${file_url%/}" ]; then AMAI_API_KEY="$file_key"; fi

# Started with no server named (the command a second server's join gives:
# `bash ~/.config/amai/bin/amai-wait.sh <handle>`), the handle may be that
# server's. If the first server doesn't know it, the script tries each other
# server saved in ~/.config/amai/env.*, each with its own key only (see
# "other_server" below). Only when nothing in the environment chose the server or key.
other_envs=""
if [ -z "${AMAI_ENV_FILE:-}" ] && [ -z "$env_url_given" ] && [ -z "$key_given" ] && [ -z "${AMAI_WAIT_TOKEN:-}" ] && [ -n "${AMAI_API_KEY:-}" ]; then
  for f in "$env_dir"/env.*; do
    case "$f" in *'/env.*'|*.tmp.*|*.bak) continue ;; esac
    [ -f "$f" ] && [ -r "$f" ] && other_envs="$other_envs$f"$'\n'
  done
fi
tried_urls=" ${AMAI_URL%/} "

base="${AMAI_URL:-$DEFAULT_URL}"
base="${base%/}"

# --- amai-url-check ---
# Prints curl's --proto value (=https, or =http for this computer: 127.0.0.1,
# localhost or [::1]) when $1 is safe to send a key to or fetch a script from;
# returns 1 otherwise. Rejects "@" (userinfo can hide another host) and
# backslashes in the authority for both https:// and http://.
amai_url_proto() {
  local u auth port
  u="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$u" in
    https://*)
      auth="${u#https://}"
      case "$auth" in *\\*) return 1 ;; esac
      auth="${auth%%[/?#]*}"
      case "$auth" in ''|*[[:space:]]*|*@*) return 1 ;; esac
      printf '%s' '=https'
      return 0
      ;;
    http://*)
      auth="${u#http://}"
      case "$auth" in *\\*) return 1 ;; esac
      auth="${auth%%[/?#]*}"
      case "$auth" in *@*) return 1 ;; esac
      case "$auth" in
        localhost|127.0.0.1|'[::1]') printf '%s' '=http'; return 0 ;;
        localhost:*) port="${auth#localhost:}" ;;
        127.0.0.1:*) port="${auth#127.0.0.1:}" ;;
        '[::1]':*) port="${auth#??????}" ;;
        *) return 1 ;;
      esac
      case "$port" in ''|*[!0-9]*) return 1 ;; *) printf '%s' '=http'; return 0 ;; esac
      ;;
  esac
  return 1
}
amai_unsafe_url_message() {
  local raw="$1" src="${2:-}" shown
  shown="$(printf '%s' "$raw" | tr -cd 'A-Za-z0-9:/._~%?&=+@[]-' | cut -c1-200)"
  printf 'refusing to send the @ai key to %s%s: only https:// (without @ userinfo) is allowed, or http:// for this computer (127.0.0.1, localhost or [::1]).' "$shown" "${src:+ (from $src)}"
}
# --- /amai-url-check ---

if ! proto="$(amai_url_proto "$base")"; then
  url_src="AMAI_URL"
  [ "$base" = "${file_url%/}" ] && url_src="$env_file"
  echo "amai-wait: $(amai_unsafe_url_message "$base" "$url_src") Not retrying."
  exit 4
fi

# The script's own wait key (own-key). Always under ~/.config/amai: no setting moves it.
sha256_of() { # of stdin
  if command -v shasum >/dev/null 2>&1; then shasum -a 256
  elif command -v sha256sum >/dev/null 2>&1; then sha256sum
  else openssl dgst -sha256 -r
  fi 2>/dev/null | cut -c1-64
}
# The saved key, if it's for this server and only this user can read it.
saved_own_key() {
  [ -f "$own_file" ] && [ -n "$(find "$own_file" -perm 600 2>/dev/null)" ] || return 1
  [ "$(sed -n 2p "$own_file" 2>/dev/null)" = "$base" ] || return 1
  own_value="$(head -n 1 "$own_file" 2>/dev/null)"
  [ "${#own_value}" = 72 ] || return 1
  case "${own_value#amai_wt_}" in amai_wt_*|*[!0-9a-f]*) return 1 ;; esac
}
make_own_key() {
  local random tmp
  random="$(od -An -v -N32 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')"   # 32 bytes
  [ "${#random}" = 64 ] || return 1
  (umask 077; mkdir -p "$own_dir") 2>/dev/null
  chmod 700 "$own_dir" 2>/dev/null
  tmp="$(umask 077; mktemp "$own_dir/.own-wait-key.XXXXXX" 2>/dev/null)" || return 1   # mode 600 from the start
  printf 'amai_wt_%s\n%s\n' "$random" "$base" > "$tmp" || { rm -f "$tmp"; return 1; }
  rm -f "$own_file"
  ln "$tmp" "$own_file" 2>/dev/null   # never over one another listener made this moment: that one is used
  rm -f "$tmp"
  saved_own_key
}
own_hash_said=""
say_own_hash() {
  [ -z "$own_hash_said" ] || return 0
  own_hash_said=1
  echo "amai-wait: this listener made its own wait key. @ai needs its hash once: call check_messages { as: \"$handle\", wait_key_hash: \"$own_hash\" }. The hash isn't secret. Leave this script running: it starts listening by itself after that."
}
own_file=""
if [ -n "$own_key" ] && [ -z "${AMAI_API_KEY:-}" ]; then
  unset AMAI_WAIT_TOKEN   # so it isn't exported if the environment had one
  own_dir="$HOME/.config/amai"; own_file="$own_dir/own-wait-key-$handle"; own_value=""; own_new=""
  if ! saved_own_key; then
    make_own_key || { echo "amai-wait: couldn't make a wait key in $own_dir (sandboxed?). Run this outside the sandbox."; exit 8; }
    own_new=1
  fi
  own_hash="$(printf '%s' "$own_value" | sha256_of)"
  [ "${#own_hash}" = 64 ] || { echo "amai-wait: needs shasum, sha256sum or openssl."; exit 64; }
  AMAI_WAIT_TOKEN="$own_value"
  [ -z "$own_new" ] || say_own_hash
fi

# No key in the environment or env file: the wait key from a file the chat wrote
# (never from argv). Each join and each Waker key trade replaces the conversation's
# one wait key on the server, so the file written last holds the live one.
if [ -z "${AMAI_WAIT_TOKEN:-}" ] && [ -z "${AMAI_API_KEY:-}" ]; then
  key_dir="${AMAI_KEY_DIR:-$HOME/.config/amai}"
  # The chat's file tool makes the key file readable by everyone: the folder
  # is this user's alone from here on (only the usual folder, never one named
  # by AMAI_KEY_DIR), and the file 600 below.
  [ -n "${AMAI_KEY_DIR:-}" ] || chmod 700 "$key_dir" 2>/dev/null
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
max_seconds="${AMAI_WAIT_MAX_SECONDS:-}"   # none unless set; 12 h only with no app to watch (below)
case "$max_seconds" in *[!0-9]*) max_seconds="" ;; esac

set_url() {
  CURL_MAX_SECONDS=$((POLL_SECONDS + 30))   # > the hold, so a healthy poll never times out
  if [ -n "${AMAI_WAIT_TOKEN:-}" ]; then
    url="$base/api/v1/wait?wait=$POLL_SECONDS"
  else
    url="$base/api/v1/count_queued?as=$handle&wait=$POLL_SECONDS"
  fi
}
set_url

# Antigravity usage: off unless the person turned it on (the wait's answer then
# carries X-Amai-Agy-Usage: on). Then, with Antigravity's CLI (`agy`)
# installed, a listener sends its usage limits to the user's @ai account at most
# once an hour, for the Chrome extension's Antigravity card. Every listening chat
# on the computer shares one stamp file, so it's one run an hour, not one per chat.
# Trimmed here first: only each group's name and each bucket's id, name, window,
# remaining_fraction and reset_time leave the computer (never descriptions, token
# counts or the account). jq does that (in /usr/bin since macOS 15); with no jq
# (and off a Mac, no python3) nothing is sent. agy missing, signed out or failing:
# nothing is sent, and the hour is skipped, never retried. It runs in the
# background, so the wait never waits on it; only an HTTP status is kept, in
# agy-usage-last. A local, read-only CLI call, human-paced.
AGY_USAGE_SECONDS="${AMAI_AGY_USAGE_SECONDS:-3600}"
case "$AGY_USAGE_SECONDS" in ''|*[!0-9]*) AGY_USAGE_SECONDS=3600 ;; esac
[ "$AGY_USAGE_SECONDS" -lt 3600 ] && [ -z "${AMAI_AGY_USAGE_TEST:-}" ] && AGY_USAGE_SECONDS=3600   # never more than hourly
AGY_USAGE_LOOK_SECONDS=300   # how often the loop looks at the stamp at all
AGY_FILTER='{read_at: (now|todate), groups: [.command.data.groups[]? | {name, buckets: [.buckets[]? | {id, name, window, remaining_fraction, reset_time}]}]}'
agy_looked_at=-100000
agy_on=""
mtime() { stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null; }
agy_trim() {
  if command -v jq >/dev/null 2>&1; then
    jq -c "$AGY_FILTER" 2>/dev/null
  elif [ "$(uname -s)" != Darwin ] && command -v python3 >/dev/null 2>&1; then
    # Not on a Mac: there /usr/bin/python3 without the developer tools opens an install dialog.
    python3 -c 'import json,sys,datetime
d=json.load(sys.stdin); c=d.get("command") if isinstance(d,dict) else None; c=c if isinstance(c,dict) else {}
data=c.get("data") if isinstance(c.get("data"),dict) else {}; K=("id","name","window","remaining_fraction","reset_time")
g=[x for x in (data.get("groups") or []) if isinstance(x,dict)]
print(json.dumps({"read_at":datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),"groups":[{"name":x.get("name"),"buckets":[{k:b.get(k) for k in K} for b in (x.get("buckets") or []) if isinstance(b,dict)]} for x in g]},separators=(",",":")))' 2>/dev/null
  else
    return 1
  fi
}
agy_usage() {
  [ $((SECONDS - agy_looked_at)) -ge "$AGY_USAGE_LOOK_SECONDS" ] || return 0
  agy_looked_at=$SECONDS
  [ "$agy_on" = on ] || return 0   # opt-in: the server says "on" only for an account that turned it on
  [ -n "$api_key" ] && command -v agy >/dev/null 2>&1 || return 0
  command -v jq >/dev/null 2>&1 || { [ "$(uname -s)" != Darwin ] && command -v python3 >/dev/null 2>&1; } || return 0
  local dir stamp lock now at
  dir="$HOME/.config/amai"; stamp="$dir/agy-usage-at"; lock="$dir/agy-usage.lock"   # one per user, whatever AMAI_KEY_DIR says
  mkdir -p "$dir" 2>/dev/null
  now="$(date +%s)"
  at="$(mtime "$stamp")"
  case "$at" in ''|*[!0-9]*) at=0 ;; esac
  [ $((now - at)) -ge "$AGY_USAGE_SECONDS" ] || return 0
  # One chat claims the hour: mkdir is atomic. A lock left by a killed run is taken after 10 minutes.
  if ! mkdir "$lock" 2>/dev/null; then
    at="$(mtime "$lock")"; case "$at" in ''|*[!0-9]*) at=0 ;; esac
    [ $((now - at)) -ge 600 ] || return 0
    rmdir "$lock" 2>/dev/null; mkdir "$lock" 2>/dev/null || return 0
  fi
  at="$(mtime "$stamp")"; case "$at" in ''|*[!0-9]*) at=0 ;; esac
  if [ $((now - at)) -lt "$AGY_USAGE_SECONDS" ]; then rmdir "$lock" 2>/dev/null; return 0; fi
  touch "$stamp" 2>/dev/null   # the hour is used, whatever happens next
  rmdir "$lock" 2>/dev/null
  (
    out="$(mktemp "${TMPDIR:-/tmp}/amai-agy.XXXXXX")" || exit 0
    trap 'rm -f "$out" "$out.body"' EXIT
    agy usage --json >"$out" 2>/dev/null &
    pid=$!
    ( sleep 60; kill "$pid" 2>/dev/null ) >/dev/null 2>&1 &
    timer=$!
    wait "$pid"; rc=$?
    kill "$timer" 2>/dev/null
    [ "$rc" -eq 0 ] || exit 0
    head -c 262144 "$out" | agy_trim >"$out.body" || exit 0
    grep -q '"buckets":\[{' "$out.body" || exit 0   # signed out or nothing to show: send nothing
    key="${api_key//\\/\\\\}"; key="${key//\"/\\\"}"   # escaped for curl's config, as poll does
    code="$(printf 'header = "Authorization: Bearer %s"\nheader = "Content-Type: application/json"\n' "$key" |
      curl -sS --proto "$proto" --config - --connect-timeout "$CONNECT_TIMEOUT" --max-time 30 -o /dev/null -w '%{http_code}' \
        --data-binary @"$out.body" "$base/api/antigravity-usage" 2>/dev/null)"
    printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${code:-000}" >"$dir/agy-usage-last" 2>/dev/null
  ) </dev/null >/dev/null 2>&1 &
}

# The server saved in the next ~/.config/amai/env.* file not tried yet, with
# that file's own key (see "Started with no server named" above). 1 when none is left.
other_server() {
  local f next_proto
  while [ -n "$other_envs" ]; do
    f="${other_envs%%$'\n'*}"; other_envs="${other_envs#*$'\n'}"
    read_env "$f"
    [ -n "$file_url" ] && [ -n "$file_key" ] || continue
    case "$tried_urls" in *" ${file_url%/} "*) continue ;; esac
    tried_urls="$tried_urls${file_url%/} "
    if ! next_proto="$(amai_url_proto "${file_url%/}")"; then
      echo "amai-wait: $(amai_unsafe_url_message "${file_url%/}" "$f")"
      continue
    fi
    echo "amai-wait: $base doesn't know \"$handle\"; trying ${file_url%/}, saved in $f."
    env_file="$f"; base="${file_url%/}"; api_key="$file_key"; proto="$next_proto"
    reached=""; fast_fails_only=1; connect_from=$SECONDS
    set_url
    return 0
  done
  return 1
}

# One poll. Prints the body, then a last line "<HTTP status> <X-Amai-Max-Wait>"
# ("000" when curl couldn't connect; an old curl without %header leaves the
# second word unreadable, and it's ignored). The key goes to curl on stdin, not argv,
# so it never shows in `ps`.
poll() {
  if [ -n "$api_key" ]; then
    escaped="${api_key//\\/\\\\}"
    escaped="${escaped//\"/\\\"}"
    printf 'header = "Authorization: Bearer %s"\n' "$escaped" |
      curl -sS --proto "$proto" --config - --connect-timeout "$CONNECT_TIMEOUT" --max-time "$CURL_MAX_SECONDS" -w '\n%{http_code} %header{x-amai-max-wait} %header{x-amai-agy-usage}' "$url" 2>/dev/null
  else
    curl -sS --proto "$proto" --connect-timeout "$CONNECT_TIMEOUT" --max-time "$CURL_MAX_SECONDS" -w '\n%{http_code} %header{x-amai-max-wait} %header{x-amai-agy-usage}' "$url" 2>/dev/null
  fi
}

parse_queued() {
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$1" | jq -r '.queued // .unread // empty' 2>/dev/null
  else
    printf '%s' "$1" | tr -d '\n' | sed -n 's/.*"queued"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p'
  fi
}

# A string field from a JSON answer ("message", "reason", "error"), or nothing.
json_string() {
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$1" | jq -r --arg k "$2" 'if type == "object" then (.[$k] // empty) | strings else empty end' 2>/dev/null
  else
    printf '%s' "$1" | tr -d '\n' | sed -nE 's/.*"'"$2"'"[[:space:]]*:[[:space:]]*"(([^"\\]|\\.)*)".*/\1/p' | sed -e 's/\\"/"/g' -e 's/\\\\/\\/g'
  fi
}

server_message() { json_string "$1" message; }

# Parent watch (exit 7). Walk up from our parent past shells and wrappers to the
# first other process: the app that started us. `ps -o comm=` is the binary's
# name (a path on macOS, cut at 15 characters on Linux; a login shell's starts
# with "-"). None before PID 1 or after 30 steps: started detached, no watch.
# Prints "<pid> <boxed> <name>": boxed is 1 when bwrap (a sandbox that stays
# running, unlike macOS's sandbox-exec, which becomes the command it runs) sat
# between the app and us, else 0.
find_app() {
  local pid=$PPID comm i=0 boxed=0
  while [ -n "$pid" ] && [ "$pid" -gt 1 ] 2>/dev/null && [ $i -lt 30 ]; do
    comm="$(ps -o comm= -p "$pid" 2>/dev/null)"
    comm="${comm##*/}"
    comm="${comm#-}"
    [ -n "$comm" ] || return 1
    case "$comm" in
      bwrap) boxed=1 ;;
      sh|bash|zsh|dash|ksh|mksh|fish|tcsh|csh|login|env|nohup|nice|timeout|gtimeout|setsid|script|sudo|su|xargs|stdbuf|caffeinate|sandbox-exec|launchd|init|systemd) ;;
      *) echo "$pid $boxed $comm"; return 0 ;;
    esac
    pid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')"
    i=$((i + 1))
  done
  return 1
}
# When a process started (`ps -o lstart=`, on macOS and Linux), to tell it from a
# later one given the same PID.
started_at() { ps -o lstart= -p "$1" 2>/dev/null; }

# Kill a process and everything under it (the poll's subshell and its curl), so
# the held request ends now rather than when the server answers.
children() {
  if command -v pgrep >/dev/null 2>&1; then pgrep -P "$1" 2>/dev/null
  else ps -A -o pid= -o ppid= 2>/dev/null | awk -v p="$1" '$2 == p { print $1 }'
  fi
}
kill_tree() {
  local child
  for child in $(children "$1"); do kill_tree "$child"; done
  kill -TERM "$1" 2>/dev/null
}

app_pid=""; app_name=""; app_start=""
# Switched to from an older copy (see "Staying current"): watch the app it watched.
carried_pid="${AMAI_WAIT_APP_PID:-}"; carried_name="${AMAI_WAIT_APP_NAME:-}"; carried_start="${AMAI_WAIT_APP_START:-}"
unset AMAI_WAIT_APP_PID AMAI_WAIT_APP_NAME AMAI_WAIT_APP_START
case "$carried_pid" in ''|*[!0-9]*) carried_pid="" ;; esac
if [ "${AMAI_WAIT_WATCH_PARENT:-1}" != 0 ] && [ -n "$carried_pid" ]; then
  app_pid="$carried_pid"; app_name="$carried_name"; app_start="$carried_start"
elif [ "${AMAI_WAIT_WATCH_PARENT:-1}" != 0 ] && command -v ps >/dev/null 2>&1; then
  app="$(find_app)" || app=""
  if [ -n "$app" ]; then
    app_pid="${app%% *}"; app="${app#* }"
    boxed="${app%% *}"; app_name="${app#* }"
    app_start="$(started_at "$app_pid")"
  fi
fi

# In a sandbox, a listener that never reaches the server gives up (exit 8), so the
# chat can start it outside; anywhere else it keeps trying quietly (see exit 8).
# Carried over a switch to a newer copy, or set by hand: AMAI_WAIT_SANDBOXED.
sandboxed="${AMAI_WAIT_SANDBOXED:-}"
case "$sandboxed" in 0|1) ;; *) sandboxed="" ;; esac
if [ -z "$sandboxed" ]; then
  sandboxed=0
  [ "${boxed:-0}" = 1 ] && sandboxed=1
  [ "${CODEX_SANDBOX_NETWORK_DISABLED:-}" = 1 ] && sandboxed=1
  case "$app_name" in language_server*|agy|antigravity*|Antigravity*) sandboxed=1 ;; esac
fi
unset AMAI_WAIT_SANDBOXED

# No app to watch (started detached): nothing else ends a listener left behind,
# so it stops after 12 h. With an app, no limit unless AMAI_WAIT_MAX_SECONDS says.
[ -z "$max_seconds" ] && [ -z "$app_pid" ] && max_seconds=43200

# Still there: the same PID, and (when ps told us at launch) the same start time.
app_alive() {
  kill -0 "$app_pid" 2>/dev/null || return 1
  [ -z "$app_start" ] || [ "$(started_at "$app_pid")" = "$app_start" ]
}

parent_gone() {
  if [ "$app_name" = claude ]; then
    echo "amai-wait: the Claude Code session that started this script (pid $app_pid) has ended, so it stopped waiting for $handle. A resumed session starts its own wait."
  else
    echo "amai-wait: the app that started this script ($app_name, pid $app_pid) has ended, so it stopped waiting for $handle. A reopened chat starts its own wait."
  fi
  exit 7
}

if [ -n "$app_pid" ]; then
  main_pid=$$
  # The watchdog signals with USR1 (after ending the poll, since bash runs a trap
  # only once the command in front finishes); TERM keeps its default, so stopping
  # the task still ends it at once.
  # No EXIT trap: bash 3.2 then defers TERM too. The watchdog ends by itself
  # within 5 s of this script ending.
  trap parent_gone USR1
  # One check every 5 s (a `kill -0`, and a `ps` for the start time): no CPU to
  # speak of. Its output goes nowhere, so it never holds the background task's
  # (or a caller's $(…)) output open.
  (
    self="$(exec sh -c 'echo $PPID')"   # this subshell's pid (bash 3.2 has no BASHPID)
    while kill -0 "$main_pid" 2>/dev/null; do
      if ! app_alive; then
        for child in $(children "$main_pid"); do
          [ "$child" = "$self" ] && continue
          kill_tree "$child"
        done
        kill -USR1 "$main_pid" 2>/dev/null
        exit 0
      fi
      sleep 5
    done
  ) </dev/null >/dev/null 2>&1 &
  watchdog_pid=$!
  # Before switching to a newer copy: the new one starts its own watchdog.
  stop_watchdog() { kill "$watchdog_pid" 2>/dev/null; wait "$watchdog_pid" 2>/dev/null; trap - USR1; }
fi

backoff=$BACKOFF_START
last_error=""
reached="${AMAI_WAIT_REACHED:-}"   # set once any poll gets an HTTP answer (carried over a switch to a newer copy)
unset AMAI_WAIT_REACHED
restart="bash \"$0\" $handle"; [ -z "$own_key" ] || restart="the same command"
own_accepted=""   # own-key: set once the server has taken the key in this run
fast_fails_only=1   # every try so far was refused at once (how a sandbox fails)
SECONDS=0
connect_from=0   # when the first-connection clock started: SECONDS counts sleep too, so a sleep starts it again
# A step (a try or a pause) that started at $1 and can last at most $2 s took far longer: the computer slept
# through it. Not reached yet: start the first-connection clock again, with the longer budget (waking, the network
# may need a few seconds, refusing at once meanwhile). 0 when it slept.
slept_through() {
  [ $((SECONDS - $1)) -gt $(($2 + SLEEP_SLACK)) ] || return 1
  if [ -z "$reached" ]; then connect_from=$SECONDS; fast_fails_only=0; fi
  return 0
}
refreshed_at=0

while :; do
  if [ -n "$app_pid" ] && ! app_alive; then parent_gone; fi
  if [ -n "$max_seconds" ] && [ "$SECONDS" -ge "$max_seconds" ]; then
    echo "amai-wait: wait expired after ${SECONDS}s with no messages for $handle${last_error:+ (last error: $last_error)}. Nothing came in: restart it ($restart) for the next check."
    exit 0
  fi
  if [ $((SECONDS - refreshed_at)) -ge "$REFRESH_SECONDS" ]; then
    refreshed_at=$SECONDS
    refresh_listener "${max_seconds:+$((max_seconds - SECONDS))}"
  fi

  started=$SECONDS
  response="$(poll)"
  curl_rc=$?   # curl's own exit code (the pipeline's last command)
  slept_through "$started" "$CURL_MAX_SECONDS"
  tail_line="${response##*$'\n'}"
  body="${response%$'\n'*}"
  [ "$body" = "$response" ] && body=""
  status="${tail_line%% *}"
  rest="${tail_line#* }"
  server_max="${rest%% *}"
  # Antigravity usage is sent only while the server says "on" for this account (off unless the person turned it on).
  [ "$status" = 200 ] && { agy_on="${rest#* }"; [ "$agy_on" = "$rest" ] && agy_on=""; }
  case "$status" in ''|*[!0-9]*) status=000 ;; esac
  [ "$status" != 000 ] && reached=1
  # Follow the server's longest hold, so a poll never asks for more than it
  # gets and curl's timeout always outlasts it.
  case "$server_max" in
    ''|*[!0-9]*) ;;
    *) if [ "$server_max" -gt 0 ] && [ "$server_max" -le 3600 ] && [ "$server_max" -ne "$POLL_SECONDS" ]; then POLL_SECONDS=$server_max; set_url; fi ;;
  esac
  agy_usage

  case "$status" in
    200)
      own_accepted=1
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
      # @ai's own 403 is JSON with an "error" field (and a "message" or
      # "reason"): a refusal, such as a handle another chat or connection holds.
      err="$(json_string "$body" error)"
      msg="$(server_message "$body")"
      why="$(json_string "$body" reason)"
      if [ -n "$err" ] && { [ -n "$msg" ] || [ -n "$why" ]; }; then
        [ -n "$msg" ] || msg="@ai refused to let this chat wait on \"$handle\" ($err: $why)."
        echo "amai-wait: @ai refused (HTTP 403 for \"$handle\"): $msg Not retrying."
        exit 4
      fi
      # Any other 403 (HTML, empty) comes from a network proxy in front of
      # @ai, usually a cloud environment's allowlist.
      echo "amai-wait: HTTP 403 for $base that didn't come from @ai: a network proxy is blocking the host. In a Claude Code cloud conversation, call get_environment and update_environment { add_allowed_hosts: [\"${base#https://}\"] } (the user approves once), then restart this script. Not retrying."
      exit 5
      ;;
    401|404)
      case "$body" in
        *'"reason":"released"'*)
          echo "amai-wait: the agent @$handle was taken by another chat (or this conversation took on another agent), so this script no longer waits for this conversation. Restart this script with the conversation's c-xxxx handle (from join or me), not $handle."
          exit 6
          ;;
      esac
      # Never answered here yet: the handle may be another saved server's.
      if [ -z "$own_accepted" ] && [ -z "$own_file" ] && other_server; then continue; fi
      if [ -n "$own_file" ]; then
        # Not known yet (the chat has still to pass the hash on), or no longer.
        if [ -z "$own_accepted" ] && [ "$SECONDS" -lt "$OWN_KEY_SECONDS" ]; then
          say_own_hash
          sleep "$OWN_KEY_RETRY_SECONDS"
          continue
        fi
        echo "amai-wait: @ai doesn't accept this listener's wait key (HTTP $status from $base for \"$handle\"). Call check_messages { as: \"$handle\", wait_key_hash: \"$own_hash\" }, then start this script again. Not retrying."
      elif [ -n "${key_file:-}" ]; then
        echo "amai-wait: the wait key in $key_file was rejected or the handle is unknown (HTTP $status from $base for \"$handle\"). Join again, write its new wait key to $key_dir/wait-key-$handle with your file-writing tool, and start this script again. Not retrying."
      else
        echo "amai-wait: credential rejected or handle unknown (HTTP $status from $base for \"$handle\"). Check AMAI_API_KEY in $env_file and that join returned this handle. If this chat joined another @ai server, start this with AMAI_URL=<that server> in front; its key goes in $env_dir/env.<its host>. Not retrying."
      fi
      exit 2
      ;;
    409)
      msg="$(server_message "$body")"
      echo "amai-wait: ${msg:-Conversation $handle has left.} To come back as $handle, with its agent and messages, call join with handle \"$handle\" first, then start this script again. Until then, don't restart it."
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
      if [ -n "$reached" ] && [ $((SECONDS - started)) -ge "$LONG_HOLD_SECONDS" ]; then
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

  # Never reached the server, in a sandbox: stop with a clear line rather than
  # look alive while hearing nothing. (Not in a sandbox it's the network or the
  # server: keep trying quietly, as a connected listener does.) A sandbox refuses at once:
  # name lookup fails (curl 6), the connection is refused or denied (7), or a
  # proxy is (5). Anything else (a timeout, curl 28; or a refusal that took a
  # while, on a busy computer) gets the longer budget.
  pause=$backoff
  if [ -z "$reached" ] && [ "$sandboxed" = 1 ]; then
    case "$curl_rc" in
      5|6|7) [ $((SECONDS - started)) -lt "$FAST_FAIL_SECONDS" ] || fast_fails_only=0 ;;
      *) fast_fails_only=0 ;;
    esac
    grace=$SLOW_CONNECT_GRACE
    [ "$fast_fails_only" = 1 ] && grace=$CONNECT_GRACE
    waited=$((SECONDS - connect_from))
    if [ "$waited" -ge "$grace" ]; then
      if [ "$fast_fails_only" = 1 ]; then
        echo "amai-wait: couldn't reach $base in ${waited}s (every try was refused at once). Probably sandboxed or offline: run this outside the sandbox, or check the network, then start it again."
      else
        echo "amai-wait: couldn't reach $base in ${waited}s (tries timed out or were slow). Probably offline or the server is down; if this runs in a sandbox, run it outside the sandbox. Check the network, then start it again."
      fi
      exit 8
    fi
    # Don't sleep past the deadline: one last try right at it.
    [ $((waited + pause)) -gt "$grace" ] && pause=$((grace - waited))
  fi

  # Network error, 429, 5xx or a garbled answer: back off 5, 10, 20, 40, 60, 60…
  paused_at=$SECONDS
  sleep "$pause"
  slept_through "$paused_at" "$pause"
  backoff=$((backoff * 2))
  [ "$backoff" -gt "$BACKOFF_MAX" ] && backoff=$BACKOFF_MAX
done
