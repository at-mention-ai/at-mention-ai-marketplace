#!/usr/bin/env bash
# amai-codex-waker.sh: the Codex Waker's helper on the user's computer (a Mac, or Linux).
#
# Codex isn't re-invoked when a background command ends, so it can't wait for
# wakes itself without tying the session up. This helper waits instead, as a
# LaunchAgent (com.at-mention-ai.codex-waker) on a Mac, or a systemd user service
# (at-mention-ai-codex-waker.service) on Linux, spending nothing: it runs
# amai-waker.sh, and when a sleeping chat has @ai messages it puts one fixed
# message into the Waker's Codex thread with `codex queue` ("chats to wake:
# … call claim_wake …"). Codex runs it as its own turn as soon as the thread is
# idle (after the turn running now, never merged into what the person types),
# then goes back to idle, so the person can keep using that Codex window.
#
# Codex installs it for the person when they say "be the waker" (become_waker's
# steps); they only approve the command. It waits only while the Waker thread
# is open in a Codex window (some process holds its session file open): with
# the window closed it gives the Waker role up, so another Codex can take it,
# and takes it back when the window opens again.
#
#   install <handle>  (from Codex, outside its sandbox; AMAI_URL, AMAI_WAIT_CODE
#                      from become_waker, CODEX_THREAD_ID from Codex itself)
#                     trades the one-time code for the wait key, then installs itself
#                     and amai-waker.sh (the installed @ai plugin's copy, else the
#                     server's) and starts the LaunchAgent (Linux: the user service) for this thread. An installed
#                     copy that differs from this one is replaced and restarted:
#                     "Updated the @ai Waker helper". Only the same copy, running for this
#                     thread, is left as it is: "already installed and up to date".
#   run <handle> <thread>  the LaunchAgent's (or user service's) loop.
#   uninstall         stops it, gives the Waker role up, removes it, and disconnects the thread's
#                     Playwright from Chrome (stops its connected Playwright MCP server).
#   start             starts the installed helper again (what "try again" runs when
#                     install couldn't start it: exit 6).
#   status            whether it runs, and whether it is waking chats now (exit 0),
#                     or not (exit 1: not running; exit 3: the thread is closed or gone;
#                     exit 5: it differs from the installed @ai plugin's copy).
#   update            brings itself and amai-waker.sh up to the installed plugin's copies now
#                     (what `run` does itself).
#
# It keeps itself current from the @ai plugin only, never from the server: at start
# and at a check-in at most hourly, a file that differs from the newest installed plugin's copy
# is copied to a temp file beside it and swapped in with a rename (same mode); a new copy of
# itself then re-execs with the same handle, thread and state. With no plugin installed it stays
# as it is until the next install command. Each wait tells the server its own SHA-256
# (AMAI_HELPER_SHA): Settings and become_waker say when it's out of date, and the server answers
# an outdated one with an update signal (the wait script exits 5), so it checks again at once
# rather than within the hour.
#
# Nothing it sends Codex comes from a message: only chat handles from the
# server's wait, and fixed text.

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
label="com.at-mention-ai.codex-waker"
bin="$HOME/.config/amai/bin"
# A Mac runs the helper with launchd; Linux (no launchctl) with a systemd user service, or, with no systemd user
# session (many containers and WSL setups), as a plain background process ("proc") it watches over itself, which
# lasts until the computer restarts. $plist is the file that starts it: the LaunchAgent's plist, the service's
# unit file, or (proc) a file of the same shape as the unit's. AMAI_CODEX_WAKER_SERVICE (launchd, systemd or proc)
# picks one, for tests of another on this computer.
case "${AMAI_CODEX_WAKER_SERVICE:-}" in
  launchd|systemd|proc) svc="$AMAI_CODEX_WAKER_SERVICE" ;;
  *) if command -v launchctl >/dev/null 2>&1; then svc=launchd
     elif command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then svc=systemd
     else svc=proc; fi ;;
esac
unit="at-mention-ai-codex-waker.service"
pidfile="$HOME/.config/amai/codex-waker.pid"
log="$HOME/.config/amai/codex-waker.log"
if [ "$svc" = launchd ]; then
  where="this Mac"
  plist="$HOME/Library/LaunchAgents/$label.plist"
elif [ "$svc" = systemd ]; then
  where="this computer"
  plist="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/$unit"
else
  where="this computer"
  plist="$HOME/.config/amai/codex-waker.service"
fi
codex_home="${CODEX_HOME:-$HOME/.codex}"
uid="$(id -u)"
say() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
xml() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
clean_handle() { printf '%s' "$1" | tr -cd 'a-z0-9-' | cut -c1-40; }
clean_thread() { printf '%s' "$1" | tr -cd 'A-Za-z0-9-' | cut -c1-64; }
sha() { (shasum -a 256 "$1" 2>/dev/null || sha256sum "$1" 2>/dev/null) | cut -d' ' -f1; }
mode_of() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null; }
# The bin/ of the newest @ai plugin Claude Code has installed (its installed_plugins.json says where each
# lives), or nothing. The only place a newer copy of these scripts comes from: never the server.
plugin_bin() {
  local list="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/plugins/installed_plugins.json"
  [ -r "$list" ] || return 0
  tr ',{}[]' '\n\n\n\n\n' < "$list" 2>/dev/null |
    sed -n 's/^[[:space:]]*"installPath"[[:space:]]*:[[:space:]]*"\([^"]*\/at-mention-ai\/\([0-9][0-9.]*\)\)\/*"[[:space:]]*$/\2 \1/p' |
    sort -k1,1V | tail -n 1 | cut -d' ' -f2- | sed 's#$#/bin#'
}
# The plist's (or unit's) run arguments: its handle (field 1) or thread (field 2).
plist_arg() {
  if [ "$svc" != launchd ]; then
    sed -n 's/^ExecStart=.* run \([a-z0-9-]*\) \([A-Za-z0-9-]*\)$/\1 \2/p' "$plist" 2>/dev/null | head -n 1 | cut -d' ' -f"$1"
    return 0
  fi
  awk -v n="$1" '/<string>run<\/string>/{for (i = 0; i < n; i++) getline; gsub(/.*<string>|<\/string>.*/,""); print; exit}' "$plist" 2>/dev/null
}
# proc: the pid of the helper's watcher (amai-codex-waker.sh supervise), if it runs; nothing otherwise.
proc_pid() {
  local p args
  p="$(head -n 1 "$pidfile" 2>/dev/null | tr -cd '0-9')"
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null || return 0
  # Never another program that got the same pid after the watcher was gone.
  args="$( { tr '\0' ' ' < "/proc/$p/cmdline"; } 2>/dev/null)"; [ -n "$args" ] || args="$(ps -o args= -p "$p" 2>/dev/null)"
  case "$args" in *amai-codex-waker.sh\ supervise*) echo "$p" ;; esac
}
# Whether the helper's service runs now, and stopping it (which gives its Waker role up).
svc_running() {
  if [ "$svc" = proc ]; then [ -n "$(proc_pid)" ]; return; fi
  if [ "$svc" = systemd ]; then systemctl --user is-active --quiet "$unit" 2>/dev/null; return; fi
  launchctl print "gui/$uid/$label" 2>/dev/null | grep -q "state = running"
}
svc_loaded() {
  if [ "$svc" = proc ]; then [ -n "$(proc_pid)" ]; return; fi
  if [ "$svc" = systemd ]; then
    case "$(systemctl --user is-active "$unit" 2>/dev/null)" in active|activating|deactivating|reloading) return 0 ;; esac
    return 1
  fi
  launchctl print "gui/$uid/$label" >/dev/null 2>&1
}
svc_stop() {
  local p
  # proc: only the watcher, by its own pid; it stops the helper under it, whose wait gives the role up.
  if [ "$svc" = proc ]; then p="$(proc_pid)"; [ -n "$p" ] && kill -TERM "$p" 2>/dev/null; return 0; fi
  if [ "$svc" = systemd ]; then systemctl --user stop "$unit" 2>/dev/null; return 0; fi
  launchctl bootout "gui/$uid/$label" 2>/dev/null
}
# systemd's unit-file quoting: a value in double quotes, with \, " escaped and % and $ doubled.
unit_q() { printf '"%s"' "$(printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/%/%%/g' -e 's/\$/$$/g')"; }

# Brings amai-codex-waker.sh and amai-waker.sh in $bin up to the installed plugin's copies.
# Returns 0 when nothing changed (or no plugin is installed), 10 when this helper's own file changed
# (the caller re-execs), 1 on any failure: the old copies stay. Logs one line when it swaps something.
update_scripts() {
  local pb f src dest tmp mode changed="" self=0
  pb="$(plugin_bin)"; [ -n "$pb" ] || return 0
  # Its own file last, so a re-exec comes only after the rest is in place.
  for f in amai-waker.sh amai-codex-waker.sh; do
    src="$pb/$f"; dest="$bin/$f"
    [ -f "$src" ] && head -n 1 "$src" 2>/dev/null | grep -q '^#!' || continue
    [ -f "$dest" ] && cmp -s "$src" "$dest" && continue
    # On Linux, never swap in a plugin copy of this helper from before it could run there (it only knew launchd).
    [ "$svc" != launchd ] && [ "$f" = amai-codex-waker.sh ] && ! grep -q 'AMAI_CODEX_WAKER_SERVICE' "$src" 2>/dev/null && continue
    tmp="$(mktemp "$bin/.$f.XXXXXX" 2>/dev/null)" || return 1
    mode="$(mode_of "$dest")"; case "$mode" in ''|*[!0-7]*) mode=644 ;; esac
    cp "$src" "$tmp" 2>/dev/null && chmod "$mode" "$tmp" && mv -f "$tmp" "$dest" || { rm -f "$tmp"; return 1; }
    changed="$changed $f"
    [ "$f" = amai-codex-waker.sh ] && self=1
  done
  [ -n "$changed" ] && say "updated$changed from the @ai plugin$([ "$self" = 1 ] && printf ': restarting with the new copy')"
  [ "$self" = 1 ] && return 10
  return 0
}

# Every line a person may see is one plain sentence (what Codex tells them): no file names or tool words.
START_FAILED='The @ai Waker helper on your computer didn'"'"'t start yet. Say "try again" and I'"'"'ll start it.'
PROC_RESTART='On this computer the helper stops when the computer restarts. After a restart, say "be the waker" here again.'

# (Re)starts the helper: stops any running copy, waits until macOS has really let it go (bootstrap
# straight after bootout fails while the old one is still being torn down), then starts it, a few
# tries with a short pause. 0 when it runs.
start_service() {
  local i
  svc_stop   # stopping it gives its Waker role up
  for i in $(seq 1 "${AMAI_CODEX_WAKER_STOP_TRIES:-20}"); do
    svc_loaded || break
    sleep "${AMAI_CODEX_WAKER_STOP_PAUSE:-0.5}"
  done
  # proc: started in a session of its own (setsid), so it outlives the Codex command that started it.
  if [ "$svc" = proc ]; then
    rm -f "$pidfile"
    if command -v setsid >/dev/null 2>&1; then
      setsid nohup /bin/bash "$bin/amai-codex-waker.sh" supervise >>"$log" 2>&1 </dev/null &
    else
      nohup /bin/bash "$bin/amai-codex-waker.sh" supervise >>"$log" 2>&1 </dev/null &
    fi
    for i in $(seq 1 40); do
      [ -n "$(proc_pid)" ] && return 0
      sleep 0.25
    done
    return 1
  fi
  # systemd: read the unit file again, and start it at each login (enable) as launchd's RunAtLoad does.
  [ "$svc" = systemd ] && { systemctl --user daemon-reload 2>/dev/null; systemctl --user enable "$unit" >/dev/null 2>&1; }
  for i in 1 2 3 4; do
    if [ "$svc" = systemd ]; then
      systemctl --user start "$unit" 2>/dev/null && return 0
    else
      launchctl bootstrap "gui/$uid" "$plist" 2>/dev/null && return 0
    fi
    [ "$i" = 4 ] || sleep "${AMAI_CODEX_WAKER_START_PAUSE:-2}"
  done
  return 1
}

# This Waker's wait key (amai-waker.sh saves it, with the server it was traded at as the file's second line), only
# for that server: never sent to another one. A file from before the server was kept is the hosted server's.
wait_key() {
  local file="$HOME/.config/amai/waker-key-$handle" at
  at="$(sed -n 2p "$file" 2>/dev/null)"; at="${at%/}"
  [ "${at:-https://app.atmention.ai}" = "${base%/}" ] || return 0
  head -n 1 "$file" 2>/dev/null | tr -cd 'A-Za-z0-9_-'
}

install_helper() {
  handle="$(clean_handle "${1:-}")"
  thread="$(clean_thread "${AMAI_CODEX_THREAD:-${CODEX_THREAD_ID:-}}")"
  base="${AMAI_URL:-https://app.atmention.ai}"; base="${base%/}"
  [ -n "$handle" ] || { echo "amai-codex-waker: usage: install <your @ai handle>"; exit 2; }
  proto="$(amai_url_proto "$base")" || { echo "amai-codex-waker: $(amai_unsafe_url_message "$base" AMAI_URL)"; exit 2; }
  [ -n "$thread" ] || { echo "amai-codex-waker: no CODEX_THREAD_ID: run this from the Codex session that is to be the Waker."; exit 2; }
  # The sandbox can't write these: check before the one-time code is spent.
  if ! { mkdir -p "$bin" "$(dirname "$plist")" 2>/dev/null && ( : > "$bin/.amai-w" && : > "$plist.amai-w" ) 2>/dev/null; }; then
    rm -f "$bin/.amai-w" "$plist.amai-w" 2>/dev/null
    echo "amai-codex-waker: this ran inside Codex's sandbox, which can't install the helper. Run the same command again right away with escalated permissions (outside the sandbox), so Codex asks the user to approve it. If Codex can't ask, tell them: type /permissions, pick the option that asks before running commands outside the sandbox, then say \"go\"; on their next message, whatever it says, run the same command again."; exit 4
  fi
  rm -f "$bin/.amai-w" "$plist.amai-w"
  codex_bin="$(command -v codex 2>/dev/null)"
  [ -n "$codex_bin" ] || { echo "amai-codex-waker: can't find the codex command on PATH."; exit 2; }
  "$codex_bin" queue --help >/dev/null 2>&1 || { echo "amai-codex-waker: this Codex has no \`codex queue\`: update Codex first (codex update)."; exit 2; }
  # This copy is the one to install. amai-waker.sh: the installed @ai plugin's copy, else the server's (no
  # list from the server vouches for either; the server's copy is trusted as this command itself is).
  local want_self installed tmp waker pb
  want_self="$(sha "$0")"
  installed=""; [ -f "$bin/amai-codex-waker.sh" ] && installed="$(sha "$bin/amai-codex-waker.sh")"
  waker="$(mktemp "$bin/.amai-waker.sh.XXXXXX" 2>/dev/null)" || { echo "amai-codex-waker: can't write $bin."; exit 1; }
  pb="$(plugin_bin)"
  if [ -n "$pb" ] && [ -f "$pb/amai-waker.sh" ]; then
    cp "$pb/amai-waker.sh" "$waker" || { rm -f "$waker"; echo "amai-codex-waker: can't copy $pb/amai-waker.sh."; exit 1; }
  elif ! curl -fsSL --proto "$proto" --max-time 30 "$base/amai-waker.sh" -o "$waker"; then
    rm -f "$waker"; echo "amai-codex-waker: can't download $base/amai-waker.sh. Try again in a minute."; exit 1
  fi
  head -n 1 "$waker" | grep -q '^#!' || { rm -f "$waker"; echo "amai-codex-waker: $base/amai-waker.sh isn't a script. Try again in a minute."; exit 1; }
  # Already this copy, running for this thread and handle, with its key: nothing to do, and the code isn't spent.
  # Anything else (an old copy above all) is replaced and restarted.
  if [ "$installed" = "$want_self" ] && [ -f "$bin/amai-waker.sh" ] && cmp -s "$waker" "$bin/amai-waker.sh" &&
     [ "$(plist_arg 1)" = "$handle" ] && [ "$(plist_arg 2)" = "$thread" ] && [ -n "$(wait_key)" ] &&
     svc_running; then
    rm -f "$waker"; echo "amai-codex-waker: already installed and up to date, running for this Codex thread ($thread)."; exit 0
  fi
  # Itself and the wait script, in ~/.config/amai/bin: each to a temp file beside it, checked, then swapped in with a rename.
  if [ "$(cd "$(dirname "$0")" 2>/dev/null && pwd)/$(basename "$0")" != "$bin/amai-codex-waker.sh" ]; then
    tmp="$(mktemp "$bin/.amai-codex-waker.sh.XXXXXX" 2>/dev/null)" && cp "$0" "$tmp" && chmod 755 "$tmp" && mv -f "$tmp" "$bin/amai-codex-waker.sh" || { rm -f "$tmp" "$waker"; echo "amai-codex-waker: can't copy myself to $bin."; exit 1; }
  fi
  chmod 644 "$waker" && mv -f "$waker" "$bin/amai-waker.sh" || { rm -f "$waker"; echo "amai-codex-waker: can't write $bin/amai-waker.sh."; exit 1; }
  # Trade the one-time code for this Waker's wait key (kept in ~/.config/amai, only the user can read it).
  AMAI_URL="$base" AMAI_TRADE_ONLY=1 bash "$bin/amai-waker.sh" "$handle" || exit $?
  # Replace any earlier helper (one Waker per computer): start_service stops it first, which gives its role up.
  path="$PATH:/usr/bin:/bin:/usr/sbin:/sbin"
  if [ "$svc" = proc ]; then
    # What the watcher runs, and with what: read by it (never sourced), one value a line.
    cat > "$plist.tmp" <<EOF
ExecStart=/bin/bash "$bin/amai-codex-waker.sh" run $handle $thread
PATH=$path
AMAI_URL=$base
AMAI_CODEX_BIN=$codex_bin
CODEX_HOME=$codex_home
EOF
  elif [ "$svc" = systemd ]; then
    # Restart only on failure: the helper exits 0 only when it removed itself (stop_self), and then stays stopped.
    cat > "$plist.tmp" <<EOF
[Unit]
Description=@ai Waker helper for Codex

[Service]
ExecStart=/bin/bash $(unit_q "$bin/amai-codex-waker.sh") run $handle $thread
Environment=$(unit_q "PATH=$path") $(unit_q "AMAI_URL=$base") $(unit_q "AMAI_CODEX_BIN=$codex_bin") $(unit_q "CODEX_HOME=$codex_home")
Restart=on-failure
RestartSec=30
StandardOutput=append:$log
StandardError=append:$log

[Install]
WantedBy=default.target
EOF
  else
  cat > "$plist.tmp" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$(xml "$bin/amai-codex-waker.sh")</string>
    <string>run</string>
    <string>$handle</string>
    <string>$thread</string>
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
  <key>StandardOutPath</key><string>$(xml "$HOME/.config/amai/codex-waker.log")</string>
  <key>StandardErrorPath</key><string>$(xml "$HOME/.config/amai/codex-waker.log")</string>
</dict>
</plist>
EOF
  fi
  mv "$plist.tmp" "$plist"
  start_service || { echo "amai-codex-waker: $START_FAILED"; exit 6; }
  if [ -n "$installed" ] && [ "$installed" != "$want_self" ]; then
    echo "amai-codex-waker: Updated the @ai Waker helper. The copy on $where was out of date; the new one now runs in the background and wakes chats through this Codex thread ($thread) while it's open."
  else
    echo "amai-codex-waker: installed. The @ai Waker helper runs in the background on $where and wakes chats through this Codex thread ($thread) while it's open."
  fi
  [ "$svc" = proc ] && echo "amai-codex-waker: $PROC_RESTART"
  return 0
}

uninstall_helper() {
  handle="$(plist_arg 1)"; thread="$(clean_thread "$(plist_arg 2)")"
  svc_stop   # its wait gives the Waker role up as it stops
  [ "$svc" = systemd ] && systemctl --user disable "$unit" >/dev/null 2>&1
  rm -f "$plist"
  [ "$svc" = systemd ] && systemctl --user daemon-reload 2>/dev/null
  [ -n "$handle" ] && rm -f "$HOME/.config/amai/waker-key-$(clean_handle "$handle")"
  rm -f "$HOME/.config/amai/codex-waker-seq"
  # Stopping the Waker ends Playwright's hold on Chrome too, with nothing to approve.
  if [ -n "$thread" ] && playwright_off && [ "$pw_stopped" -gt 0 ]; then
    echo "amai-codex-waker: removed. $( [ "$svc" = launchd ] && echo "This Mac" || echo "This computer") has no @ai Waker helper now, and Playwright disconnected from Chrome (Chrome isn't being debugged any more)."
  else
    echo "amai-codex-waker: removed. $( [ "$svc" = launchd ] && echo "This Mac" || echo "This computer") has no @ai Waker helper now."
  fi
}

# Whether the helper runs, and whether it's waking chats now: it holds the Waker role only while the
# thread is open in a Codex window ("running" alone would read as waking after /quit).
status_helper() {
  if [ ! -f "$plist" ]; then echo "amai-codex-waker: not installed."; exit 1; fi
  thread="$(plist_arg 2)"
  # Out of date (it differs from the installed @ai plugin's copy): never reported as fine. No plugin: not checked.
  local pb
  pb="$(plugin_bin)"
  if [ -n "$pb" ] && [ -f "$pb/amai-codex-waker.sh" ] && ! cmp -s "$pb/amai-codex-waker.sh" "$bin/amai-codex-waker.sh" &&
     { [ "$svc" = launchd ] || grep -q 'AMAI_CODEX_WAKER_SERVICE' "$pb/amai-codex-waker.sh" 2>/dev/null; }; then
    echo "amai-codex-waker: out of date: the Waker helper on $where differs from the one the @ai plugin has. To update it from the plugin, run: bash ~/.config/amai/bin/amai-codex-waker.sh update && bash ~/.config/amai/bin/amai-codex-waker.sh start (outside the sandbox)."; exit 5
  fi
  if ! svc_running; then
    echo "amai-codex-waker: installed for Codex thread $thread, but not running."; exit 1
  fi
  if ! find_rollout; then
    echo "amai-codex-waker: running, but not waking chats: Codex thread $thread is gone (archived or deleted)."; exit 3
  fi
  if window_open; then
    echo "amai-codex-waker: running and waking chats, through Codex thread $thread (open in a Codex window)."
  else
    echo "amai-codex-waker: running, but not waking chats: Codex thread $thread isn't open in a Codex window. Open it again (codex resume $thread) and waking picks up within a few seconds."; exit 3
  fi
}

# The Waker thread's session file, wherever Codex keeps it (cached; looked up again when it moves).
rollout=""
find_rollout() {
  [ -n "$rollout" ] && [ -f "$rollout" ] && return 0
  rollout="$(find "$codex_home/sessions" -name "rollout-*-$thread.jsonl" -print 2>/dev/null | head -n 1)"
  [ -n "$rollout" ]
}
# Open in a Codex window (the TUI, or the app's server, holds the file open while the thread is loaded).
# Only a process that isn't macOS looking at the file (Spotlight, Time Machine, Quick Look, iCloud…) counts:
# one of those reading it briefly would read as "open", start a wait and tell @ai it's waking again.
window_open() { [ -n "$(rollout_holders)" ]; }
rollout_holders() {
  local pid
  for pid in $(file_holders "$rollout"); do
    case "$(basename "$(ps -o comm= -p "$pid" 2>/dev/null)")" in
      ''|mds|mds_stores|mdworker*|mdsync|backupd*|revisiond|quicklook*|QuickLook*|fseventsd|filecoordinationd|bird|cloudd|fileproviderd|lsof) ;;
      *) printf '%s\n' "$pid" ;;
    esac
  done
}

# The processes holding a file open: lsof, or on a Linux without it, each process's /proc/<pid>/fd links.
file_holders() {
  local f="$1" fd p
  if command -v lsof >/dev/null 2>&1; then lsof -t -- "$f" 2>/dev/null; return 0; fi
  [ -d /proc/self/fd ] || return 0
  for fd in /proc/[0-9]*/fd/*; do
    [ "$(readlink "$fd" 2>/dev/null)" = "$f" ] || continue
    p="${fd#/proc/}"; printf '%s\n' "${p%%/*}"
  done | sort -u
}

# Ends the Waker thread's Playwright connection to Chrome itself, with no tool call, so Codex has nothing to ask the
# person to Allow. Codex starts each MCP server as a child of the process that holds the thread (the TUI, or the app's
# server); amai-waker.sh --playwright-off stops that process's connected Playwright MCP servers (--extension), and the
# Playwright Extension detaches its debugger the moment a server's WebSocket closes. Sets pw_stopped to how many it
# stopped. 0 when it found the thread's processes, 1 when it couldn't (the thread isn't loaded, or an amai-waker.sh
# too old to know --playwright-off): then only Codex's own close can end it.
pw_stopped=0
playwright_off() {
  local holders out
  pw_stopped=0
  find_rollout || return 1
  holders="$(rollout_holders | tr '\n' ' ')"
  [ -n "${holders// /}" ] || return 1
  grep -q -- '--playwright-off' "$bin/amai-waker.sh" 2>/dev/null || return 1
  # shellcheck disable=SC2086
  out="$(bash "$bin/amai-waker.sh" --playwright-off $holders)" || return 1
  pw_stopped="$(printf '%s' "$out" | sed -n 's/^stopped \([0-9][0-9]*\)$/\1/p' | head -n 1)"
  pw_stopped="${pw_stopped:-0}"
  return 0
}

# What a stop message says about Playwright, once the helper tried to end the connection itself (playwright_off):
# pw_text for Codex, pw_line for the one line Codex tells the user. Only when the helper couldn't find the thread's
# Playwright does it ask Codex to close it, and then Codex may wait for an Allow: the user hears that first.
ALLOW_CLOSE='Codex is disconnecting Playwright from Chrome. If Codex asks you to allow browser_close, it waits in its window until you choose Allow; choose it so Chrome stops being debugged.'
playwright_stop_text() {
  pw_line="Codex stopped waking chats and Playwright disconnected."
  if playwright_off; then
    if [ "$pw_stopped" -gt 0 ]; then
      say "stopped this thread's Playwright server: Chrome isn't debugged through it any more"
      pw_text="The helper also stopped this thread's Playwright server, which disconnected it from Chrome, so Chrome stopped being debugged: don't call browser_close or open the browser again for @ai (the browser tools stay off until Codex restarts)."
    else
      pw_text="This thread's Playwright wasn't connected to Chrome, so there's nothing to close: don't open the browser again for @ai."
      pw_line="Codex stopped waking chats (Playwright wasn't connected to Chrome)."
    fi
  else
    say "couldn't find this thread's Playwright server: asking Codex to close it"
    pw_text="First tell the user in one line: \"$ALLOW_CLOSE\" Then close your Playwright browser connection now (your browser tool's close, e.g. browser_close), so Chrome stops being debugged, and don't open the browser again for @ai."
  fi
}

deliver() {
  # Into the thread's queue: Codex runs it as its own turn once the thread is idle.
  local text="$1" i
  for i in 1 2 3; do
    "${AMAI_CODEX_BIN:-codex}" queue --thread "$thread" --message "$text" && return 0
    sleep 10
  done
  say "couldn't queue the wake for thread $thread"; return 1
}

# Give the Waker role up now. A wait that ends with wakes keeps the role for the next one, so when
# the window closes between two waits (as a wake is queued, say), no wait is running to stop and
# the server would keep the role for minutes. So the helper says so itself.
# It's also how @ai learns it isn't waking chats now: Settings says "Not running" and senders aren't
# promised a wake. The next wait (the thread open again) says it's waking again. A few tries, so a
# network blip doesn't leave Settings saying "Running".
give_up() {
  local key i code
  key="$(wait_key)"
  [ -n "$key" ] || return 0
  for i in 1 2 3; do
    code="$(printf 'header = "Authorization: Bearer %s"\n' "$key" |
      curl -sS --proto "$proto" --config - --max-time 10 -o /dev/null -w '%{http_code}' "$base/api/v1/wait?for=web&release=1&holder=$handle${opened_at:+&opened=$opened_at}" 2>/dev/null)"
    case "$code" in 2*) return 0 ;; 401|403|404) say "@ai refused the not-waking report (HTTP $code)"; return 1 ;; esac
    [ "$i" = 3 ] || sleep 2
  done
  say "couldn't tell @ai the Waker thread closed (HTTP ${code:-none}); it will see it stopped within minutes"
  return 1
}

# Says "not waking" when the thread closes or goes, and twice more (after $retell s and 4x that), so a
# check-in that was still on its way when the window closed can't leave @ai saying "Running".
told=0; closed_at=0
report_closed() {
  local now; now="$(date +%s)"
  case "$told" in
    0) closed_at="$now"; told=1; give_up ;;
    1) [ $((now - closed_at)) -ge "$retell" ] && { told=2; give_up && say "told @ai again: not waking"; } ;;
    2) [ $((now - closed_at)) -ge $((retell * 4)) ] && { told=3; give_up && say "told @ai again: not waking"; } ;;
  esac
  return 0
}

stop_self() {
  say "$1"
  # proc: exit 0 with the file gone, and the watcher stops too.
  if [ "$svc" = proc ]; then rm -f "$plist"; exit 0; fi
  if [ "$svc" = systemd ]; then
    # Exit 0 leaves a Restart=on-failure service stopped; disabled, it doesn't come back at the next login either.
    systemctl --user disable "$unit" >/dev/null 2>&1
    rm -f "$plist"; systemctl --user daemon-reload 2>/dev/null
    exit 0
  fi
  rm -f "$plist"
  launchctl bootout "gui/$uid/$label" 2>/dev/null
  exit 0
}

# A pause a stop (TERM) cuts short: bash runs the trap only once a foreground command ends.
nap() { sleep "$1" & child=$!; wait "$child"; child=""; }

run_helper() {
  handle="$(clean_handle "${1:-}")"; thread="$(clean_thread "${2:-}")"
  [ -n "$handle" ] && [ -n "$thread" ] || { say "usage: run <handle> <thread>"; exit 2; }
  waker="$bin/amai-waker.sh"
  base="${AMAI_URL:-https://app.atmention.ai}"; base="${base%/}"
  proto="$(amai_url_proto "$base")" || stop_self "$(amai_unsafe_url_message "$base" "$plist") Not waking, and removing the helper (installing again from a Codex chat sets it up on https://)."
  child=""
  # Stopped (launchctl bootout: an install replacing it, uninstall, logout): said in the log, so a helper that
  # went away can be told apart from one that's only paused.
  trap 'say "stopped by a signal (an install replacing this helper, uninstall, or the system): not waking"; [ -n "$child" ] && kill -TERM "$child" 2>/dev/null && wait "$child"; give_up; exit 143' TERM INT HUP
  missing=0; last_set=""; last_at=0; was_open=""; opened_at=""
  # Re-exec'd after an update: carry on where the old copy was (what it last queued, whether the window was open).
  if [ -n "${AMAI_CODEX_WAKER_RESUME:-}" ]; then
    IFS='|' read -r was_open last_at last_set opened_at <<EOF_RESUME
$AMAI_CODEX_WAKER_RESUME
EOF_RESUME
    case "$was_open" in yes|no) ;; *) was_open="" ;; esac
    case "$last_at" in ''|*[!0-9]*) last_at=0 ;; esac
    last_set="$(printf '%s' "$last_set" | tr -cd 'a-z0-9 -')"
    opened_at="$(printf '%s' "$opened_at" | tr -cd '0-9')"
    unset AMAI_CODEX_WAKER_RESUME
  else
    say "watching for wakes for $handle in Codex thread $thread"
  fi
  # How often it looks whether the thread is still open: a closed window reads as "not waking" within ~5 s.
  every="${AMAI_CODEX_WAKER_CHECK_SECONDS:-5}"; case "$every" in ''|*[!0-9]*) every=5 ;; esac
  update_every="${AMAI_CODEX_WAKER_UPDATE_SECONDS:-3600}"; case "$update_every" in ''|*[!0-9]*) update_every=3600 ;; esac
  retell="${AMAI_CODEX_WAKER_RETELL_SECONDS:-15}"; case "$retell" in ''|*[!0-9]*) retell=15 ;; esac
  checked_at=0; forced_at=0
  while :; do
    # Keep up to date: at start, then at most every hour, between waits (no wait is running here).
    now="$(date +%s)"
    if [ $((now - checked_at)) -ge "$update_every" ] || [ "$checked_at" = 0 ]; then
      checked_at="$now"
      update_scripts; updated=$?
      # A new copy of itself: run it in this process (launchd or systemd keeps tracking it), same handle, thread and state.
      if [ "$updated" = 10 ] && [ "$(cd "$(dirname "$0")" 2>/dev/null && pwd)/$(basename "$0")" = "$bin/amai-codex-waker.sh" ]; then
        export AMAI_CODEX_WAKER_RESUME="$was_open|$last_at|$last_set|$opened_at"
        exec /bin/bash "$bin/amai-codex-waker.sh" run "$handle" "$thread"
      fi
    fi
    if ! find_rollout; then
      # The thread is gone (archived or deleted): not waking, at once; after ~10 minutes, remove the helper.
      [ "$missing" -gt 0 ] || say "Codex thread $thread is gone: not waking"
      report_closed; was_open=no
      missing=$((missing + 1)); [ "$missing" -ge 40 ] && stop_self "Codex thread $thread is gone: removing the helper."
      nap 15; continue
    fi
    missing=0
    if ! window_open; then
      [ "$was_open" = no ] || say "the Waker thread isn't open in Codex: not waking until it is"
      report_closed; was_open=no; nap "$every"; continue
    fi
    told=0
    # A new opening: its waits carry when it opened, so a wait from before the close can't count as waking.
    if [ "$was_open" != yes ] || [ -z "$opened_at" ]; then
      now="$(date +%s)"; [ -n "$opened_at" ] && [ "$now" -le "$opened_at" ] && now=$((opened_at + 1))
      opened_at="$now"; say "the Waker thread is open: waiting for wakes"
    fi
    was_open=yes
    out="$(mktemp "${TMPDIR:-/tmp}/amai-codex-waker.XXXXXX")" || { nap 30; continue; }
    # This Waker's own wait key (saved at install), never an API key from ~/.config/amai/env: Codex gets web chats only.
    token="$(wait_key)"
    [ -n "$token" ] || { deliver "@ai Waker: the helper on $where has no wait key. If the user still wants this Codex to be the Waker, call become_waker { as: \"$handle\" } and follow its steps."; stop_self "no wait key: removing the helper"; }
    # Its own place in the message stream, apart from a Claude Code Waker's on the same Mac.
    # It tells the server its own SHA-256 with each wait, so the server can say when it's out of date.
    AMAI_HELPER_SHA="$(sha "$0")" AMAI_WAKER_OPENED="$opened_at" AMAI_WAIT_TOKEN="$token" AMAI_WAKER_STATE="$HOME/.config/amai/codex-waker-seq" AMAI_WAIT_MAX_SECONDS=3300 bash "$waker" "$handle" >"$out" 2>&1 &
    child=$!
    # The window closed: stop the wait, which gives the role up at once.
    while kill -0 "$child" 2>/dev/null; do
      sleep "$every"
      kill -0 "$child" 2>/dev/null || break
      window_open || { kill -TERM "$child" 2>/dev/null; break; }
    done
    wait "$child"; code=$?; child=""
    result="$(cat "$out")"; rm -f "$out"
    case "$code" in
      0)
        set_now="$(printf '%s' "$result" | grep -o '"handle":"[a-z0-9-]*"' | sed 's/.*:"\(.*\)"/\1/' | sort -u | head -n 10 | tr '\n' ' ')"
        set_now="${set_now% }"
        [ -n "$set_now" ] || continue   # the wait expired: wait again
        now="$(date +%s)"
        # Already queued and not yet claimed (the thread is busy): don't queue it again for 10 minutes. A chat @ai
        # lists again ("again": true) after claim_wake put it off is new work, listed once: always queued.
        case "$result" in *'"again":true'*) again=1 ;; *) again="" ;; esac
        if [ -z "$again" ] && [ "$set_now" = "$last_set" ] && [ $((now - last_at)) -lt 600 ]; then nap 20; continue; fi
        list="$(printf '%s' "$set_now" | sed 's/ /, /g')"
        say "waking: $list"
        deliver "@ai Waker: chats to wake: $list. For each one, call claim_wake { as: \"$handle\", handle: <its handle>, method: \"playwright-extension\" } and follow the steps it returns with your browser tool, ending with wake_done (if you give up, say a browser call timed out again after one retry: wake_done with result \"failed\" and a short reason, like \"Chrome didn't answer\"). Skip any that come back ok: false. Never open, search, scroll or read any chat except the one URL you were given to wake. Click only the chat's message box and its send button: never expand anything, open a menu, or click any other button or link. One exception, only when claim_wake gives you \"search\" instead of an address (a claude.ai, ChatGPT or Gemini chat @ai has no address for; only the account's chosen Waker, calling on its own @ai connection; once per chat, ever, plus one retry after an unsure result once the person has used that chat again): type exactly one search, the query claim_wake gives, in that app's own chat search, and nothing else: no other query, no scrolling, no \"load more\", no browsing the chat list. There, click only the app's search box (claude.ai: the \"Search your chats\" box on its claude.ai/recents page, never the sidebar's \"Search ⌘K\" button; ChatGPT: its \"Search\" button (a magnifier icon labelled \"Search\"; older ChatGPT says \"Search chats\"), or cmd+K (Ctrl+K off a Mac) when the sidebar is collapsed and that button isn't showing, then the search box it opens; Gemini: its \"Search chats\" button at the top of the sidebar). Before opening anything, report with search_results the results whose visible title or snippet contains that exact query (same case, as a whole word); never open any other result. @ai refuses none or more than 5, and answers with the only addresses you may open, at most 5, one at a time. The chat is the one whose first reply has the exact join line claim_wake gives, read as text and compared exactly. If that first reply is off screen or folded into a collapsed block (ChatGPT's \"Thought for…\" or \"Worked for…\"), you may expand that one block on that one chat, once, to read it, and if that chat opens at its newest turn, you may scroll that one chat up to its first reply; the handle on its own never counts, only the exact join line. On any other page, leave at once: don't read further or click anything. If the user writes to you meanwhile, answer them and still finish these wakes. Then stop: the @ai helper on $where keeps watching." && { last_set="$set_now"; last_at="$now"; }
        ;;
      2)
        playwright_stop_text
        deliver "@ai Waker: the helper on $where stopped, because @ai no longer accepts its wait key. $pw_text If the user still wants this Codex to be the Waker, call become_waker { as: \"$handle\" } and follow its steps."
        stop_self "the wait key was rejected: removing the helper" ;;
      3)
        reason="$(printf '%s' "$result" | sed -n 's/^amai-waker: //p' | head -n 1)"
        # The Playwright extension can read and act on every site the person is signed in to; once another
        # Waker is chosen, that access ends now, not when they notice Chrome's "started debugging this browser" banner.
        # The helper ends the connection itself, so nothing needs approving (Codex asks before browser_close).
        playwright_stop_text
        deliver "@ai Waker: this Codex isn't the user's Waker any more (${reason:-another conversation is}), so the helper on $where removed itself. $pw_text Then tell the user in one line: $pw_line"
        stop_self "not the Waker any more: removing the helper" ;;
      5)
        # The server says this copy is out of date: check for the new one now, not within the hour (at most every 5 minutes).
        now="$(date +%s)"
        if [ $((now - forced_at)) -ge 300 ]; then forced_at="$now"; checked_at=0; say "@ai says this helper is out of date: checking for the new copy"; else nap 30; fi ;;
      143) ;;   # stopped because the window closed
      *) say "wait script exited $code: ${result##*$'\n'}"; nap 30 ;;
    esac
  done
}

# proc: keeps the helper running, as launchd's KeepAlive or systemd's Restart=on-failure would: again 30 s after it
# stops, until it exits 0 (it removed itself) or its file is gone. TERM (uninstall, an install replacing it) stops
# the helper under it first.
supervise_helper() {
  [ "$svc" = proc ] || { echo "amai-codex-waker: supervise runs only where there's no launchd or systemd."; exit 2; }
  local child="" code k v
  echo "$$" > "$pidfile"
  trap '[ -n "$child" ] && kill -TERM "$child" 2>/dev/null && wait "$child"; rm -f "$pidfile"; exit 143' TERM INT HUP
  while [ -f "$plist" ]; do
    for k in PATH AMAI_URL AMAI_CODEX_BIN CODEX_HOME; do
      v="$(sed -n "s/^$k=//p" "$plist" 2>/dev/null | head -n 1)"; [ -n "$v" ] && export "$k=$v"
    done
    /bin/bash "$bin/amai-codex-waker.sh" run "$(plist_arg 1)" "$(plist_arg 2)" &
    child=$!; wait "$child"; code=$?; child=""
    [ "$code" = 0 ] && break
    sleep "${AMAI_CODEX_WAKER_RESTART_SECONDS:-30}" & child=$!; wait "$child"; child=""
  done
  rm -f "$pidfile"
  exit 0
}

case "${1:-}" in
  install) shift; install_helper "$@" ;;
  supervise) supervise_helper ;;
  run) shift; run_helper "$@" ;;
  uninstall) uninstall_helper ;;
  status) status_helper ;;
  start)
    [ -f "$plist" ] || { echo "amai-codex-waker: the @ai Waker helper isn't installed on $where. Say \"install the @ai Waker\"."; exit 1; }
    start_service || { echo "amai-codex-waker: $START_FAILED"; exit 6; }
    echo "amai-codex-waker: started. The @ai Waker helper is running on $where again." ;;
  update) update_scripts; code=$?; [ "$code" = 10 ] && code=0; exit "$code" ;;
  *) echo "usage: amai-codex-waker.sh install <handle> | start | uninstall | status | update"; exit 2 ;;
esac
