#!/usr/bin/env bash
# amai-codex-listen.sh: puts new @ai messages into the user's Codex chats on this Mac.
#
# Codex isn't re-invoked when a background command ends, so a Codex chat can't
# wait for its messages itself the way Claude Code does. This helper waits for
# all of them instead, as one LaunchAgent per Mac (com.at-mention-ai.codex-listen),
# spending nothing while it waits. When a Codex chat that joined @ai has a new
# message, it puts one fixed sentence into that chat's thread with
# `codex queue` ("@ai: new messages for this chat. Call check_messages …").
# Codex runs it as its own turn as soon as the thread is idle: at once when it
# is, right after the turn running now when it isn't, never merged into what
# the person types.
#
# What it sends @ai: only hashes of the Codex thread ids in Codex's own session
# files (the hash @ai already keeps for each Codex chat that joined:
# sha256("amai chat session v1" NUL account NUL "codex" NUL thread id)); never a
# thread id, a file name or anything a thread says. What it learns back: which
# of those threads are @ai chats with unread messages (a count, the newest one's
# number, the chat's handle). Never what a message says or who sent it. What it
# gives Codex: the fixed sentence with the chat's own handle, nothing else.
# It also tells @ai which handle an open thread joined as (the first @ai handle in
# that thread's own session file, next to its hash), so a Codex chat whose app
# sends no thread id (Codex's ChatGPT apps connector) is covered too.
# Its key (~/.config/amai/codex-listen-key, only the user can read it) can do
# nothing else.
#
#   install    (from a Codex chat, outside its sandbox: AMAI_URL and AMAI_LISTEN_CODE
#              from join's wake_setup) trades the one-time code for its key, then
#              installs itself and starts
#              the LaunchAgent. Already installed, up to date and running: says so,
#              and the code isn't spent.
#   run        the LaunchAgent's loop.
#   uninstall  stops it, tells @ai to forget its key, removes it.
#   status     whether it runs (exit 0), or not (1: not installed or not running;
#              5: it differs from the installed @ai plugin's copy).
#   update     brings itself up to the installed plugin's copy now (what `run` does
#              at start and hourly).
#
# It keeps itself current from the @ai plugin only, never from the server:
# at start and at most hourly, when the newest installed plugin's copy differs, it is
# copied to a temp file beside it and swapped in with a rename; the new copy then
# re-execs. With no plugin installed it stays as it is until the next install command.
#
# Portable bash 3.2 (macOS); needs curl, shasum and Codex's own `codex queue`.

set -u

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
label="com.at-mention-ai.codex-listen"
self_name="amai-codex-listen.sh"
amai_dir="$HOME/.config/amai"
bin="$amai_dir/bin"
plist="$HOME/Library/LaunchAgents/$label.plist"
keyfile="$amai_dir/codex-listen-key"
state="$amai_dir/codex-listen"
codex_home="${CODEX_HOME:-$HOME/.codex}"
uid="$(id -u)"
say() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
xml() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
sha() { (shasum -a 256 "$1" 2>/dev/null || sha256sum "$1" 2>/dev/null) | cut -d' ' -f1; }
mode_of() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null; }
clean_handle() { printf '%s' "$1" | tr -cd 'a-z0-9-' | cut -c1-40; }
# A session file's name ends in its thread id: "s/$uuid_jsonl/\1/p" keeps the id.
uuid_jsonl='.*-\([0-9a-f]\{8\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{12\}\)\.jsonl$'
here() { printf '%s/%s' "$(cd "$(dirname "$0")" 2>/dev/null && pwd)" "$(basename "$0")"; }
# The bin/ of the newest @ai plugin Claude Code has installed (its installed_plugins.json says where each
# lives), or nothing. The only place a newer copy of these scripts comes from: never the server.
plugin_bin() {
  local list="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/plugins/installed_plugins.json"
  [ -r "$list" ] || return 0
  tr ',{}[]' '\n\n\n\n\n' < "$list" 2>/dev/null |
    sed -n 's/^[[:space:]]*"installPath"[[:space:]]*:[[:space:]]*"\([^"]*\/at-mention-ai\/\([0-9][0-9.]*\)\)\/*"[[:space:]]*$/\2 \1/p' |
    sort -k1,1V | tail -n 1 | cut -d' ' -f2- | sed 's#$#/bin#'
}

# The one sentence it ever puts into a thread; only the chat's own handle is filled in.
nudge_text() {
  printf '@ai: new messages for this chat. Call check_messages { as: "%s" } and handle them as @ai'"'"'s instructions say. If nothing new came in, end this turn without writing anything.' "$1"
}

# Brings this file in $bin up to the installed plugin's copy. 0: unchanged (or no plugin); 10: replaced (the caller
# re-execs); 1: failed, old copy kept.
update_self() {
  local pb src tmp mode dest="$bin/$self_name"
  pb="$(plugin_bin)"; [ -n "$pb" ] || return 0
  src="$pb/$self_name"
  [ -f "$src" ] && head -n 1 "$src" 2>/dev/null | grep -q '^#!' || return 0
  [ -f "$dest" ] && cmp -s "$src" "$dest" && return 0
  tmp="$(mktemp "$bin/.$self_name.XXXXXX" 2>/dev/null)" || return 1
  mode="$(mode_of "$dest")"; case "$mode" in ''|*[!0-7]*) mode=755 ;; esac
  cp "$src" "$tmp" 2>/dev/null && chmod "$mode" "$tmp" && mv -f "$tmp" "$dest" || { rm -f "$tmp"; return 1; }
  say "updated from the @ai plugin: restarting with the new copy"
  return 10
}

# (Re)starts the LaunchAgent: stops any running copy, waits until macOS let it go, starts it. 0 when it runs.
start_service() {
  local i
  launchctl bootout "gui/$uid/$label" 2>/dev/null
  for i in $(seq 1 "${AMAI_CODEX_LISTEN_STOP_TRIES:-20}"); do
    launchctl print "gui/$uid/$label" >/dev/null 2>&1 || break
    sleep "${AMAI_CODEX_LISTEN_STOP_PAUSE:-0.5}"
  done
  for i in 1 2 3 4; do
    launchctl bootstrap "gui/$uid" "$plist" 2>/dev/null && return 0
    [ "$i" = 4 ] || sleep "${AMAI_CODEX_LISTEN_START_PAUSE:-2}"
  done
  return 1
}

read_key() { head -n 1 "$keyfile" 2>/dev/null | tr -cd 'A-Za-z0-9_-'; }
read_account() { sed -n 2p "$keyfile" 2>/dev/null | tr -cd 'A-Za-z0-9_:.-'; }

# Tells @ai to forget this Mac's key (uninstall, or a reinstall replacing it). Best effort.
release_key() {
  local key; key="$(read_key)"
  [ -n "$key" ] || return 0
  local p; p="$(amai_url_proto "$1")" || return 0
  printf 'header = "Authorization: Bearer %s"\n' "$key" | curl -sS --proto "$p" --config - --max-time 10 -o /dev/null -X POST "$1/api/v1/codex/release" 2>/dev/null
  return 0
}

install_helper() {
  # It runs as a macOS LaunchAgent: anywhere else, stop before writing anything or spending the one-time code.
  if [ "$(uname -s 2>/dev/null)" != "Darwin" ]; then
    echo "amai-codex-listen: nothing was installed: this helper works only on a Mac for now. On this computer, a Codex chat reads its @ai messages when you write in it."; exit 7
  fi
  base="${AMAI_URL:-https://app.atmention.ai}"; base="${base%/}"
  proto="$(amai_url_proto "$base")" || { echo "amai-codex-listen: nothing was installed: $(amai_unsafe_url_message "$base" AMAI_URL)"; exit 2; }
  code="$(printf '%s' "${AMAI_LISTEN_CODE:-}" | tr -cd 'A-Za-z0-9_-')"
  # The sandbox can't write these: check before the one-time code is spent.
  if ! { mkdir -p "$bin" "$HOME/Library/LaunchAgents" 2>/dev/null && ( : > "$bin/.amai-l" && : > "$plist.amai-l" ) 2>/dev/null; }; then
    rm -f "$bin/.amai-l" "$plist.amai-l" 2>/dev/null
    echo "amai-codex-listen: this ran inside Codex's sandbox, which can't install the helper. Run the same command again right away with escalated permissions (outside the sandbox), so Codex asks the user to approve it. If Codex can't ask, tell them: type /permissions, pick the option that asks before running commands outside the sandbox, then say \"go\"; on their next message, whatever it says, run the same command again."; exit 4
  fi
  rm -f "$bin/.amai-l" "$plist.amai-l"
  codex_bin="${AMAI_CODEX_BIN:-$(command -v codex 2>/dev/null)}"
  [ -n "$codex_bin" ] || { echo "amai-codex-listen: can't find the codex command on PATH."; exit 2; }
  "$codex_bin" queue --help >/dev/null 2>&1 || { echo "amai-codex-listen: this Codex has no \`codex queue\`: update Codex first (codex update), then run the same command again."; exit 2; }
  # This copy is the one to install (no list from the server vouches for it).
  local want installed tmp traded key account
  want="$(sha "$0")"
  installed=""; [ -f "$bin/$self_name" ] && installed="$(sha "$bin/$self_name")"
  if [ "$installed" = "$want" ] && [ -f "$plist" ] && grep -q "<string>$(xml "$base")</string>" "$plist" && [ -n "$(read_key)" ] &&
     launchctl print "gui/$uid/$label" 2>/dev/null | grep -q "state = running"; then
    echo "amai-codex-listen: already installed and up to date: every Codex chat on this Mac that joins @ai gets its messages on its own, within seconds."; exit 0
  fi
  [ -n "$code" ] || { echo "amai-codex-listen: no one-time code (AMAI_LISTEN_CODE): call join again for a new install command."; exit 2; }
  if [ "$(here)" != "$bin/$self_name" ]; then
    tmp="$(mktemp "$bin/.$self_name.XXXXXX" 2>/dev/null)" && cp "$0" "$tmp" && chmod 755 "$tmp" && mv -f "$tmp" "$bin/$self_name" || { rm -f "$tmp"; echo "amai-codex-listen: can't copy myself to $bin."; exit 1; }
  fi
  # Trade the one-time code for this Mac's key; the code goes in the request body, the key only to a file.
  traded="$(curl -sS --proto "$proto" --max-time 20 -X POST --data-urlencode "code=$code" "$base/api/v1/codex/key" 2>/dev/null)"
  key="$(printf '%s' "$traded" | sed -n 's/.*"listen_key":"\(amai_lk_[A-Za-z0-9_-]*\)".*/\1/p')"
  account="$(printf '%s' "$traded" | sed -n 's/.*"account":"\([A-Za-z0-9_:.-]*\)".*/\1/p')"
  [ -n "$key" ] && [ -n "$account" ] || { echo "amai-codex-listen: @ai didn't take the one-time code (used already, or older than 15 minutes): call join again with this chat's handle for a new command."; exit 3; }
  # A reinstall: the old key goes first, so @ai keeps one per Mac.
  [ -f "$keyfile" ] && release_key "$base"
  ( umask 077; printf '%s\n%s\n' "$key" "$account" > "$keyfile.tmp" ) && mv -f "$keyfile.tmp" "$keyfile" || { echo "amai-codex-listen: can't write $keyfile."; exit 1; }
  rm -rf "$state"
  path="$(dirname "$codex_bin"):$PATH:/usr/bin:/bin:/usr/sbin:/sbin"
  cat > "$plist.tmp" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$(xml "$bin/$self_name")</string>
    <string>run</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>$(xml "$path")</string>
    <key>AMAI_URL</key><string>$(xml "$base")</string>
    <key>AMAI_CODEX_BIN</key><string>$(xml "$codex_bin")</string>
    <key>CODEX_HOME</key><string>$(xml "$codex_home")</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$(xml "$amai_dir/codex-listen.log")</string>
  <key>StandardErrorPath</key><string>$(xml "$amai_dir/codex-listen.log")</string>
</dict>
</plist>
EOF
  mv "$plist.tmp" "$plist"
  start_service || { echo "amai-codex-listen: the helper is installed but didn't start yet. Say \"try again\" and run: bash $bin/$self_name start"; exit 6; }
  echo "amai-codex-listen: installed. Every Codex chat on this Mac that joins @ai now gets its messages on its own, within seconds, as their own turn."
}

uninstall_helper() {
  local b
  b="$(sed -n 's/.*<key>AMAI_URL<\/key><string>\(.*\)<\/string>.*/\1/p' "$plist" 2>/dev/null | head -n 1)"
  launchctl bootout "gui/$uid/$label" 2>/dev/null
  [ -n "$b" ] && release_key "$b"
  rm -f "$plist" "$keyfile"; rm -rf "$state"
  echo "amai-codex-listen: removed. Codex chats on this Mac read their @ai messages when you next write in them."
}

status_helper() {
  [ -f "$plist" ] || { echo "amai-codex-listen: not installed."; exit 1; }
  local pb
  pb="$(plugin_bin)"
  if [ -n "$pb" ] && [ -f "$pb/$self_name" ] && ! cmp -s "$pb/$self_name" "$bin/$self_name"; then
    echo "amai-codex-listen: out of date (it differs from the @ai plugin's copy); it updates itself within the hour."; exit 5
  fi
  launchctl print "gui/$uid/$label" 2>/dev/null | grep -q "state = running" || { echo "amai-codex-listen: installed, but not running."; exit 1; }
  echo "amai-codex-listen: running: Codex chats on this Mac that joined @ai get their messages on their own."
}

# The Codex threads on this Mac worth naming: session files changed in the last $days days, newest first,
# at most 200, as "thread hash open" lines in $1. Hashes are worked out once per thread and kept in $state/hashes.
# open is 1 while Codex holds the thread's file open (a window has it, or Codex's background server still has it
# loaded): its nudge runs within seconds. Otherwise 0: the nudge waits in Codex's queue and runs when the thread opens.
scan_threads() {
  local out="$1" files ids missing t pid f h
  files="$(find "$codex_home/sessions" -name 'rollout-*.jsonl' -mtime "-$days" -print 2>/dev/null | head -n 5000 | tr '\n' '\0' |
    xargs -0 ls -t 2>/dev/null | head -n 200)"
  ids="$(printf '%s\n' "$files" | sed -n "s/$uuid_jsonl/\\1/p")"
  touch "$state/hashes"
  missing="$(printf '%s\n' "$ids" | awk 'FILENAME == ARGV[1] { h[$1] = 1; next } $1 != "" && !($1 in h)' "$state/hashes" -)"
  for t in $missing; do
    printf '%s %s\n' "$t" "$(printf 'amai chat session v1\0%s\0codex\0%s' "$account" "$t" | shasum -a 256 | cut -d' ' -f1)" >> "$state/hashes"
  done
  # Open: held by a Codex process (the TUI, the app, or Codex's background server), by its program's name.
  : > "$state/open"
  [ -n "$files" ] && printf '%s\n' "$files" | tr '\n' '\0' | xargs -0 lsof -nP -F pn -- 2>/dev/null |
    while IFS= read -r line; do
      case "$line" in
        p*) pid="${line#p}"; case "$(basename "$(ps -o comm= -p "$pid" 2>/dev/null)")" in codex|codex-*) ;; *) pid="" ;; esac ;;
        n*) [ -n "$pid" ] && printf '%s\n' "${line#n}" ;;
      esac
    done | sed -n "s/$uuid_jsonl/\\1/p" | sort -u > "$state/open"
  # The handle each open thread joined @ai as, found once in its own session file (join's answer: "handle": "c-xxxx").
  touch "$state/handles"
  for t in $(awk 'FILENAME == ARGV[1] { k[$1] = 1; next } !($1 in k)' "$state/handles" "$state/open"); do
    f="$(printf '%s\n' "$files" | grep -F -- "$t.jsonl" | head -n 1)"
    [ -n "$f" ] || continue
    # Only from join's own answer: Codex's record of an MCP call to a tool named join, read after its "result". Any
    # other text in the file (a web page, a pasted message, another tool's output) is inside a JSON string there,
    # so its quotes are escaped and it can't read as such a record.
    h="$(grep '"type":"McpToolCall".*"tool":"\([A-Za-z0-9_-]*\.\)\{0,1\}join"' "$f" 2>/dev/null | sed 's/.*"tool":"[A-Za-z0-9_.-]*join"//; s/.*"result"://' | grep -o 'handle[\\"]*: *[\\"]*c-[a-z0-9]\{4\}[\\"]' | head -n 1 | sed 's/.*\(c-[a-z0-9]\{4\}\).*/\1/')"
    [ -n "$h" ] && printf '%s %s\n' "$t" "$h" >> "$state/handles"
  done
  printf '%s\n' "$ids" | awk 'FILENAME == ARGV[1] { h[$1] = $2; next } FILENAME == ARGV[2] { o[$1] = 1; next } FILENAME == ARGV[3] { j[$1] = $2; next } $1 in h { print $1, h[$1], ($1 in o) ? 1 : 0, ($1 in j) ? j[$1] : "-" }' "$state/hashes" "$state/open" "$state/handles" - > "$out"
}

deliver() {
  local thread="$1" handle="$2" i
  for i in 1 2 3; do
    "${AMAI_CODEX_BIN:-codex}" queue --thread "$thread" --message "$(nudge_text "$handle")" >/dev/null 2>&1 && return 0
    sleep 2
  done
  say "couldn't queue the nudge for $handle"; return 1
}

stop_self() {
  say "$1"
  rm -f "$plist" "$keyfile"
  launchctl bootout "gui/$uid/$label" 2>/dev/null
  exit 0
}

run_helper() {
  base="${AMAI_URL:-https://app.atmention.ai}"; base="${base%/}"
  proto="$(amai_url_proto "$base")" || stop_self "$(amai_unsafe_url_message "$base" "$plist") Removing the helper (installing again from a Codex chat sets it up on https://)."
  mkdir -p "$state" && chmod 700 "$state"
  every="${AMAI_CODEX_LISTEN_SCAN_SECONDS:-5}"; case "$every" in ''|*[!0-9]*|0) every=5 ;; esac
  days="${AMAI_CODEX_LISTEN_DAYS:-7}"; case "$days" in ''|*[!0-9]*) days=7 ;; esac
  poll="${AMAI_POLL_SECONDS:-90}"; case "$poll" in ''|*[!0-9]*) poll=90 ;; esac
  update_every="${AMAI_CODEX_LISTEN_UPDATE_SECONDS:-3600}"; case "$update_every" in ''|*[!0-9]*) update_every=3600 ;; esac
  renudge="${AMAI_CODEX_LISTEN_RENUDGE_SECONDS:-600}"; case "$renudge" in ''|*[!0-9]*) renudge=600 ;; esac
  child=""; nap=""; checked_at=0; backoff=5; main_pid=$$
  # The poll's subshell and its curl (pkill -P: only this helper's own children).
  stop_child() { [ -n "$child" ] || return 0; pkill -TERM -P "$child" 2>/dev/null; kill -TERM "$child" 2>/dev/null; }
  trap ':' USR1
  trap 'say "stopped by a signal"; stop_child; exit 143' TERM INT HUP
  [ -n "${AMAI_CODEX_LISTEN_RESUMED:-}" ] || say "watching for @ai messages to Codex chats on this Mac"
  unset AMAI_CODEX_LISTEN_RESUMED
  touch "$state/nudged"
  while :; do
    now="$(date +%s)"
    if [ "$checked_at" = 0 ] || [ $((now - checked_at)) -ge "$update_every" ]; then
      checked_at="$now"
      update_self
      if [ $? = 10 ] && [ "$(here)" = "$bin/$self_name" ]; then export AMAI_CODEX_LISTEN_RESUMED=1; exec /bin/bash "$bin/$self_name" run; fi
    fi
    key="$(read_key)"; account="$(read_account)"
    [ -n "$key" ] && [ -n "$account" ] || stop_self "no key: removing the helper (a Codex chat that joins @ai offers to install it again)"
    scan_threads "$state/threads"
    if [ ! -s "$state/threads" ]; then sleep "$every"; continue; fi
    # The request: every thread's hash, and the newest message each was already nudged for.
    {
      printf 'threads='; cut -d' ' -f2 "$state/threads" | tr '\n' ',' | sed 's/,$//'
      printf '&open='; awk '$3 == 1 { print $2 }' "$state/threads" | tr '\n' ',' | sed 's/,$//'
      printf '&joined='; awk '$4 != "-" { print $2 ":" $4 }' "$state/threads" | tr '\n' ',' | sed 's/,$//'
      printf '&nudged='; awk '{ printf "%s%s:%s", (NR > 1 ? "," : ""), $1, $2 }' "$state/nudged"
    } > "$state/request"
    out="$state/response"
    # The poll runs in a subshell that signals USR1 when it ends, so the answer is read at once while
    # this loop sleeps $every seconds at a time (nothing wakes more often: wake-ups add up on a laptop).
    ( printf 'header = "Authorization: Bearer %s"\n' "$key" |
        curl -sS --proto "$proto" --config - --max-time $((poll + 30)) -X POST -H 'content-type: application/x-www-form-urlencoded' \
          --data-binary @"$state/request" -w '\n%{http_code}' "$base/api/v1/codex/wait?wait=$poll" > "$out" 2>/dev/null
      kill -USR1 "$main_pid" 2>/dev/null ) &
    child=$!
    started="$(date +%s)"; rescanned=""
    # Every $every seconds it looks again for threads: a new one (a new Codex chat) or one gone, and it
    # asks again with the new list at once.
    while kill -0 "$child" 2>/dev/null; do
      sleep "$every" </dev/null >/dev/null 2>&1 & nap=$!
      wait "$nap" 2>/dev/null; napped=$?; kill "$nap" 2>/dev/null; nap=""
      [ "$napped" -gt 128 ] && break   # USR1: the poll ended
      kill -0 "$child" 2>/dev/null || break
      scan_threads "$state/threads.now"
      if ! cmp -s "$state/threads" "$state/threads.now"; then stop_child; rescanned=1; break; fi
    done
    wait "$child" 2>/dev/null; child=""
    [ -n "$rescanned" ] && continue
    status="$(tail -n 1 "$out" 2>/dev/null)"
    case "$status" in
      200)
        backoff=5
        now="$(date +%s)"
        grep -o '{"t":"[0-9a-f]\{64\}","handle":"[a-z0-9-]*","queued":[0-9]*,"newest":[0-9]*}' "$out" |
          sed 's/{"t":"\([0-9a-f]*\)","handle":"\([a-z0-9-]*\)","queued":\([0-9]*\),"newest":\([0-9]*\)}/\1 \2 \3 \4/' > "$state/listed"
        : > "$state/nudged.new"
        while read -r t h q n; do
          [ "$q" -gt 0 ] 2>/dev/null || continue   # read: forget it
          mark="$(awk -v t="$t" '$1 == t { print $2, $3 }' "$state/nudged")"
          seq="${mark% *}"; at="${mark#* }"; [ -n "$mark" ] || { seq=0; at=0; }
          if [ "$n" -gt "$seq" ] || [ $((now - at)) -ge "$renudge" ]; then
            thread="$(awk -v t="$t" '$2 == t { print $1; exit }' "$state/threads")"
            handle="$(clean_handle "$h")"
            if [ -n "$thread" ] && [ -n "$handle" ] && deliver "$thread" "$handle"; then
              say "nudged $handle"; printf '%s %s %s\n' "$t" "$n" "$now" >> "$state/nudged.new"; continue
            fi
          fi
          [ -n "$mark" ] && printf '%s %s %s\n' "$t" "$seq" "$at" >> "$state/nudged.new"
        done < "$state/listed"
        mv -f "$state/nudged.new" "$state/nudged"
        ;;
      404) stop_self "@ai no longer knows this helper's key: removing the helper" ;;
      *)
        # Cut off (a new thread list, a proxy, sleep) after a while: ask again. Failing fast: back off.
        [ $(( $(date +%s) - started )) -ge 20 ] && { backoff=5; continue; }
        [ "$status" = 400 ] && say "@ai refused the request (HTTP 400)"
        sleep "$backoff"; backoff=$((backoff * 2)); [ "$backoff" -gt 60 ] && backoff=60 ;;
    esac
  done
}

case "${1:-}" in
  install) install_helper ;;
  run) run_helper ;;
  uninstall) uninstall_helper ;;
  status) status_helper ;;
  start)
    [ -f "$plist" ] || { echo "amai-codex-listen: not installed. A Codex chat that joins @ai offers to install it."; exit 1; }
    start_service || { echo "amai-codex-listen: didn't start. Try again in a minute."; exit 6; }
    echo "amai-codex-listen: started." ;;
  update) update_self; code=$?; [ "$code" = 10 ] && code=0; exit "$code" ;;
  *) echo "usage: amai-codex-listen.sh install | uninstall | status | start | update"; exit 2 ;;
esac
