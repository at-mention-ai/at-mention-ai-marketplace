#!/usr/bin/env bash
# amai-session-start.sh: the @ai plugin's SessionStart hook (solo mode).
#
# Claude Code runs it at the start of every conversation with the hook's JSON
# on stdin (session_id, source, cwd). It:
#   1. Copies the plugin's scripts to ~/.config/amai/bin/ whenever their bytes
#      differ, so the skill and permission rules can name a path that survives
#      plugin updates (plugin files move on update): amai, amai-wait.sh,
#      amai-protected (the protected-messages helper, which holds the account's
#      key) and the Waker's scripts (amai-waker.sh, amai-codex-waker.sh,
#      amai-codex-listen.sh). What a copy says about itself never counts: any
#      difference from the plugin's file is replaced. Only an older plugin's
#      session doesn't copy (bin/.plugin-version, which only this hook writes,
#      says which plugin copied them last). All of this code comes only with
#      the plugin: this hook downloads none.
#      Plugins before 0.4.33 copy theirs over unconditionally, through
#      bin/<name>.new: those are made read-only directories, so their copy
#      fails and the current scripts stay.
#   1b. An MCP server still under @ai's old name (at-mention, atmention): moved
#      to at-mention-ai in the background when that's safe (`amai rename-mcp`),
#      else one line asking the model to offer the move; the next session says
#      it moved. Not in scripted runs; it does run with AMAI_AUTOJOIN=0 (the
#      move is about Claude Code's own settings, not joining).
#   1c. An at-mention-ai MCP server holding its own copy of the key (a saved
#      Authorization header, from older installers; it went stale whenever the
#      key changed): moved in the background to `amai mcp-headers`, which
#      reads ~/.config/amai/env each time it connects (`amai mcp-helper`).
#      Only once ~/.config/amai/bin/amai has mcp-headers, never while 1b is
#      moving the server, and not in scripted runs. Silent; the result goes
#      to ~/.config/amai/.mcp-helper.log.
#   2. Exits (silently, but for 1b's line) when AMAI_AUTOJOIN=0 (environment, a project's
#      .claude/settings.json `env`, or ~/.config/amai/env), when there is no
#      key (the key in ~/.config/amai/env counts only for the AMAI_URL saved
#      with it: an AMAI_URL from the environment naming another server needs
#      its own AMAI_API_KEY, else one line says why it didn't join), or in a scripted run (`claude -p`, the Agent SDK) unless
#      AMAI_AUTOJOIN_SCRIPTED=1.
#   3. Joins: a conversation that joined before (a handle saved under
#      ~/.config/amai/conversations/<session_id>, whatever `source` says:
#      resume, compact, or an app restoring the session) rejoins with that
#      handle, so a restart doesn't leave a duplicate; any other start joins
#      afresh with client, cwd, branch and the session id (no title: a chat
#      is shown by its handle and app). A handle, no name, no agent: only the person's own
#      conversations can reach it. A join that times out or meets a server
#      error is tried once more (4 s, then 6 s): the server may have finished
#      the first one, and the same session id or handle gets the same
#      conversation back, never a second one.
#   4. Exports AMAI_HANDLE to the session's shell (CLAUDE_ENV_FILE), and prints
#      additionalContext telling the model its handle, to start the wait
#      script, and not to join again: to work as an agent ("join as builder"),
#      it calls take_on_agent { as, name } (a chat never has a name);
#      on failure, one line saying why: the key was refused, or the server
#      didn't answer in time (so it may have joined: the model can ask). The server's extensions
#      may add to it (`start_context` in the join answer);
#      AMAI_START_EXTRAS=0 leaves that out. Nothing is downloaded: a `scripts`
#      field in the answer is ignored. Old copies of the helper from plugin 0.3.x
#      (P-256, retired) are deleted from Claude Code's plugin cache.
#   5. Leaves a note (conversations/<session_id>.start: "<handle> <first>",
#      then what to start first, if the server's `start_first` says) for
#      amai-session-wake.sh, the background hook that wakes the session
#      before its first turn.
#   6. After a compaction (source "compact"), reminds a conversation that
#      holds an agent to save its note.
#   4b. When the plugin's hooks module (hooks/wake.ts, Claude Code 2.1.301+,
#      opt-in with AMAI_WAKE=hooks) left a fresh note (conversations/<session_id>.listen) for this start,
#      the context says the plugin wakes the session itself, instead of
#      asking the model to start amai-wait.sh.
#   7. Sends the plugin's version with join; when the server says a newer
#      plugin is out (`plugin_update`), the context asks the model to offer
#      the update.
# Never fails the session: every error path exits 0.

set -u
input="$(cat 2>/dev/null || true)"
. "$(dirname "$0")/amai-hook-app.sh" && amai_other_app "$input" && exit 0   # Grok Build runs these hooks too
field() { printf '%s' "$input" | tr -d '\n' | sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n 1; }
json_escape() { printf '%s' "$1" | tr -d '\000-\037' | sed 's/\\/\\\\/g; s/"/\\"/g'; }

config_dir="${AMAI_CONFIG_DIR:-$HOME/.config/amai}"
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/amai-url.sh" || exit 0

# 1. Stable copies of the scripts.
# Whether version $1 is at least $2 (dotted numbers).
version_ge() { awk -v a="$1" -v b="$2" 'BEGIN { n = split(a, x, "."); m = split(b, y, "."); k = n > m ? n : m; for (i = 1; i <= k; i++) { if (x[i] + 0 > y[i] + 0) exit 0; if (x[i] + 0 < y[i] + 0) exit 1 } exit 0 }'; }
plugin_version="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([0-9.]*\)".*/\1/p' "$here/../.claude-plugin/plugin.json" 2>/dev/null | head -n 1)"
copy_from_plugin() {
  local f copied=0 last tmp
  last="$(head -n 1 "$config_dir/bin/.plugin-version" 2>/dev/null | tr -cd '0-9.')"
  [ -z "$last" ] || [ -z "$plugin_version" ] || version_ge "$plugin_version" "$last" || return 0
  for f in "$@"; do
    [ -f "$here/$f" ] || continue
    cmp -s "$here/$f" "$config_dir/bin/$f" && continue
    tmp="$(mktemp "$config_dir/bin/.$f.XXXXXX" 2>/dev/null)" || continue
    if cp "$here/$f" "$tmp" 2>/dev/null && chmod 755 "$tmp" && mv -f "$tmp" "$config_dir/bin/$f"; then copied=1; replaced="$replaced $f "; else rm -f "$tmp" 2>/dev/null; fi
  done
  [ "$copied" = 1 ] && [ -n "$plugin_version" ] && printf '%s\n' "$plugin_version" > "$config_dir/bin/.plugin-version" 2>/dev/null
  return 0
}
mkdir -p "$config_dir/bin" 2>/dev/null
# The folder holds keys (env, and the wait keys a chat writes with its file
# tool, whose files start out readable by everyone): only this user gets in.
# Only the usual folder: never one named by AMAI_CONFIG_DIR, which a
# project's settings can set.
[ -n "${AMAI_CONFIG_DIR:-}" ] || chmod 700 "$config_dir" 2>/dev/null
# Older plugins' hooks copy amai and amai-wait.sh in through <name>.new with
# no version check: a read-only directory there makes that copy fail.
for f in amai amai-wait.sh; do
  [ -d "$config_dir/bin/$f.new" ] || { rm -f "$config_dir/bin/$f.new" 2>/dev/null; mkdir -m 555 "$config_dir/bin/$f.new" 2>/dev/null; }
done
# Older plugins let the server keep amai current (bin/.amai-from-server, .amai-checked): no more.
rm -f "$config_dir/bin/.amai-from-server" "$config_dir/bin/.amai-checked" 2>/dev/null
replaced=""
copy_from_plugin amai amai-wait.sh amai-protected amai-waker.sh amai-codex-waker.sh amai-codex-listen.sh
# A Codex helper that's running keeps the loop it started with: restart the ones whose script
# was just replaced, so the plugin's copy runs now (their LaunchAgents start them again).
if [ -n "$replaced" ] && [ -z "${AMAI_CONFIG_DIR:-}" ] && command -v launchctl >/dev/null 2>&1; then
  for pair in "amai-codex-waker.sh:com.at-mention-ai.codex-waker" "amai-codex-listen.sh:com.at-mention-ai.codex-listen"; do
    case "$replaced" in *" ${pair%%:*} "*) ;; *) continue ;; esac
    [ -f "$HOME/Library/LaunchAgents/${pair#*:}.plist" ] || continue
    launchctl kickstart -k "gui/$(id -u)/${pair#*:}" >/dev/null 2>&1 &
  done
fi

# Retired protected-messages helpers: plugin 0.3.x (named at-mention) shipped
# amai-protected with P-256 keys. Nothing may run that crypto, so its copies go;
# the current helper is this plugin's (copied above).
claude_dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
for old in "$claude_dir"/plugins/cache/*/at-mention/*/bin/amai-protected; do
  [ -f "$old" ] && rm -f "$old" 2>/dev/null
done

# 2. Settings: the environment wins over ~/.config/amai/env.
env_file="${AMAI_ENV_FILE:-$config_dir/env}"
file_url=""; file_key=""
if [ -r "$env_file" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#export }"; k="${line%%=*}"; v="${line#*=}"; v="${v%$'\r'}"
    v="${v#\"}"; v="${v%\"}"; v="${v#\'}"; v="${v%\'}"
    case "$k" in
      AMAI_URL) file_url="$v" ;;
      AMAI_API_KEY) file_key="$v" ;;
      AMAI_AUTOJOIN|AMAI_AUTOJOIN_SCRIPTED|AMAI_START_EXTRAS|AMAI_CACHE_NUDGE)
        eval "[ -n \"\${$k:-}\" ] || $k=\"\$v\"" ;;
    esac
  done < "$env_file"
fi
# The saved key belongs to the saved server: an AMAI_URL from the
# environment naming another server gets no key (so no join, and no scripts
# from it), unless AMAI_API_KEY comes from the environment too.
[ -n "${AMAI_URL:-}" ] || AMAI_URL="$file_url"
key_elsewhere=0
if [ -z "${AMAI_API_KEY:-}" ] && [ -n "$file_key" ]; then
  if [ "${AMAI_URL%/}" = "${file_url%/}" ]; then AMAI_API_KEY="$file_key"; else key_elsewhere=1; fi
fi

# A scripted run: Claude Code sets CLAUDE_CODE_ENTRYPOINT=sdk-cli under
# `claude -p` and sdk-ts / sdk-py under the Agent SDK (cli when interactive;
# observed in 2.1.337, not documented), and the hook's parent is the claude
# process, whose arguments show -p / --print.
scripted=0
case "${CLAUDE_CODE_ENTRYPOINT:-}" in sdk*) scripted=1 ;; esac
if [ "$scripted" = 0 ]; then
  parent_args=" $(ps -o args= -p "$PPID" 2>/dev/null) "
  case "$parent_args" in *claude*" -p "*|*claude*" --print "*|*claude*" --print="*) scripted=1 ;; esac
fi

# 1b. @ai's MCP server under an old name (at-mention, atmention; the installer
#     names it at-mention-ai since 2026-12-13, but only a rerun moved it), so
#     Claude Code says "Calling at-mention". `amai rename-mcp check` (Node, reads
#     files only) says whether a move is safe: one user-scope entry at the
#     server in ~/.config/amai/env, and nothing else naming the old tools. Safe:
#     moved in the background (`claude mcp` takes a few seconds), and the next
#     session says so in one line. Anything else: one line asking the model to
#     offer the move, once. Not in scripted runs.
rename_note=""
if [ "$scripted" = 0 ]; then
  moved_note="$HOME/.config/amai/.mcp-renamed"
  if [ -s "$moved_note" ]; then
    rename_note="@ai: tell the user this, in one line: \"$(head -n 1 "$moved_note" | tr -d '"\\')\""
    rm -f "$moved_note" 2>/dev/null
  fi
  if grep -qE '"(at-mention|atmention)"[[:space:]]*:' "${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json" 2>/dev/null; then
    rename="$(cd "$(field cwd)" 2>/dev/null; bash "$here/amai" rename-mcp check 2>/dev/null | head -n 1)"
    case "$rename" in
      safe) (cd / && nohup bash "$here/amai" rename-mcp apply </dev/null >/dev/null 2>&1 &) ;;
      "ask "*) rename_note="${rename_note:+$rename_note }@ai: this computer's @ai MCP server still has its old name (at-mention), so Claude Code says \"Calling at-mention\". It wasn't moved on its own because ${rename#ask }. Offer the user, in one line, to move it to at-mention-ai; only if they say yes, run \`bash ~/.config/amai/bin/amai rename-mcp\` and tell them, in plain words, what it says." ;;
    esac
  fi
fi
# 1c. The MCP server's own copy of the key, moved to `amai mcp-headers` (the
#     copy in bin/, which the new entry runs, so only once that copy has it).
if [ "$scripted" = 0 ] && [ "${rename:-}" != safe ] &&
   grep -q '^# amai-mcp-headers: ' "$config_dir/bin/amai" 2>/dev/null &&
   grep -q '"at-mention-ai"[[:space:]]*:' "${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json" 2>/dev/null &&
   ! grep -qE '"(at-mention|atmention)"[[:space:]]*:' "${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json" 2>/dev/null; then
  if [ "$(bash "$config_dir/bin/amai" mcp-helper check 2>/dev/null | head -n 1)" = safe ]; then
    (cd / && nohup bash "$config_dir/bin/amai" mcp-helper apply </dev/null >"$config_dir/.mcp-helper.log" 2>&1 &)
  fi
fi
# Exits early, still saying what 1b has to say.
finish_early() {
  [ -n "$rename_note" ] && printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"%s"}}\n' "$(json_escape "$rename_note")"
  exit 0
}

[ "${AMAI_AUTOJOIN:-1}" = "0" ] && finish_early
base="${AMAI_URL:-}"; base="${base%/}"
key="${AMAI_API_KEY:-}"
if [ "$key_elsewhere" = 1 ] && [ "$scripted" = 0 ]; then
  shown() { printf '%s' "$1" | tr -cd 'A-Za-z0-9:/._~%?&=+@[]-' | cut -c1-200; }
  rename_note="${rename_note:+$rename_note }@ai: AMAI_URL in this session's environment ($(shown "$base")) isn't the server the key in $env_file was saved for ($(shown "${file_url%/}")), so this conversation didn't join @ai and the key wasn't sent. If the user asks for @ai, tell them in plain words: set AMAI_API_KEY for that server too, or remove AMAI_URL from the environment (a project's .claude/settings.json env can set it)."
fi
[ -n "$base" ] && [ -n "$key" ] || finish_early
if ! proto="$(amai_url_proto "$base")"; then
  if [ "$scripted" = 0 ]; then
    url_src="AMAI_URL"
    [ "$base" = "${file_url%/}" ] && url_src="$env_file"
    rename_note="${rename_note:+$rename_note }@ai: $(amai_unsafe_url_message "$base" "$url_src")"
  fi
  finish_early
fi
[ "$scripted" = 1 ] && [ "${AMAI_AUTOJOIN_SCRIPTED:-0}" != "1" ] && exit 0

# 3. Join.
session_id="$(field session_id)"
case "$session_id" in *[!A-Za-z0-9_-]*) session_id="" ;; esac
cwd="$(field cwd)"; [ -n "$cwd" ] || cwd="$PWD"
client="claude-code"; [ "${CLAUDE_CODE_REMOTE:-}" = "true" ] && client="claude-code-cloud"
handle_file=""
[ -n "$session_id" ] && handle_file="$config_dir/conversations/$session_id"

# The same session id is the same conversation, however it started again.
previous=""
[ -n "$handle_file" ] && [ -r "$handle_file" ] && previous="$(head -n 1 "$handle_file" | tr -cd 'a-z0-9-')"

if [ -n "$previous" ]; then
  body="{\"client\":\"$client\",\"handle\":\"$previous\""
else
  branch="$(git -C "$cwd" branch --show-current 2>/dev/null)"
  body="{\"client\":\"$client\",\"cwd\":\"$(json_escape "$cwd")\""
  [ -n "$branch" ] && body="$body,\"branch\":\"$(json_escape "$branch")\""
  [ -n "$session_id" ] && body="$body,\"session\":\"$session_id\""
fi
# This running copy of the session: a random id, sent with join and kept for SessionEnd's leave. The same session can
# run in two places (resumed on another computer, or opened twice); the server takes a leave only from the copy that
# joined last, so closing another copy doesn't make this one leave. Not a secret.
copy_id=""
[ -n "$handle_file" ] && copy_id="$(od -An -tx1 -N16 /dev/urandom 2>/dev/null | tr -cd '0-9a-f')"
[ "${#copy_id}" = 32 ] || copy_id=""
[ -n "$copy_id" ] && body="$body,\"copy\":\"$copy_id\""
[ -n "$plugin_version" ] && body="$body,\"plugin_version\":\"$plugin_version\""
body="$body}"

escaped="${key//\\/\\\\}"; escaped="${escaped//\"/\\\"}"
join_once() {
  printf 'header = "Authorization: Bearer %s"\n' "$escaped" |
    curl -sS --proto "$proto" --config - --max-time "$1" -w '\n%{http_code}' -X POST -H 'Content-Type: application/json' --data-binary "$body" "$base/api/v1/join" 2>/dev/null
}
# A slow answer isn't a failed join: the server may have finished it after
# curl gave up. Asking again with the same session id (or handle) gets that
# same conversation back.
# Without a session id or a saved handle, a second try could make a second
# conversation: one try, of both lengths.
tries="${AMAI_JOIN_TIMEOUTS:-4 6}"
[ -n "$session_id$previous" ] || tries=10
answer=""; join_status=000
for limit in $tries; do
  case "$limit" in ''|*[!0-9]*) continue ;; esac
  response="$(join_once "$limit")"
  join_status="${response##*$'\n'}"
  answer="${response%$'\n'*}"
  [ "$answer" = "$response" ] && answer=""
  case "$join_status" in 000|5*) continue ;; *) break ;; esac
done
handle="$(printf '%s' "$answer" | tr -d '\n' | sed -n 's/.*"handle"[[:space:]]*:[[:space:]]*"\([a-z0-9-]*\)".*/\1/p' | head -n 1)"
queued="$(printf '%s' "$answer" | tr -d '\n' | sed -n 's/.*"queued"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -n 1)"
# A JSON string field, still escaped (for the context, itself JSON).
raw_field() { printf '%s' "$answer" | tr -d '\n' | sed -En "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"(([^\"\\\\]|\\\\.)*)\".*/\\1/p" | head -n 1; }
start_context=""; start_first=""
if [ "${AMAI_START_EXTRAS:-1}" != "0" ]; then
  start_context="$(raw_field start_context)"
  start_first="$(raw_field start_first)"
fi
latest_plugin="$(printf '%s' "$answer" | tr -d '\n' | sed -n 's/.*"plugin_update"[[:space:]]*:[[:space:]]*{[^}]*"latest"[[:space:]]*:[[:space:]]*"\([0-9.]*\)".*/\1/p' | head -n 1)"

if [ -z "$handle" ]; then
  case "$join_status" in
    401|404) context="@ai: $base no longer accepts this computer's @ai key (HTTP $join_status), so this conversation didn't join, and the at-mention-ai tools will fail too. If the user asks for @ai, tell them in plain words that installing @ai again fixes it, and offer to do it now: follow $base/install.md (it signs this computer in again and saves the new key; they only approve in the browser). After it, they type /mcp and reconnect at-mention-ai (or restart Claude Code)." ;;
    000|5*) why="didn't answer in time"; [ "$join_status" = 000 ] || why="answered HTTP $join_status"
      context="@ai: $base $why, so this conversation may have joined anyway. If the user asks for @ai, or before you say @ai is down, call join { client: \"$client\"${session_id:+, session: \"$session_id\"}${previous:+, handle: \"$previous\"} }: it gives back this conversation's handle if the join went through, and joins it if not. Then start the wait script as the skill says." ;;
    *) context="@ai: joining this conversation failed (HTTP $join_status from $base). If the user asks for @ai, use the join tool." ;;
  esac
else
  if [ -n "$handle_file" ]; then
    mkdir -p "$config_dir/conversations" 2>/dev/null && printf '%s\n' "$handle" > "$handle_file" 2>/dev/null
    if [ -n "$copy_id" ]; then printf '%s\n' "$copy_id" > "$handle_file.copy" 2>/dev/null; else rm -f "$handle_file.copy" 2>/dev/null; fi
    # For amai-session-wake.sh.
    note_first=none; [ -n "$start_first" ] && note_first=first
    { printf '%s %s\n' "$handle" "$note_first"; if [ -n "$start_first" ]; then printf '%s\n' "$start_first" | sed -e 's/\\"/"/g' -e 's/\\\\/\\/g'; fi; } > "$handle_file.start.tmp" 2>/dev/null && mv -f "$handle_file.start.tmp" "$handle_file.start" 2>/dev/null
  fi
  # The session's shell sees its handle, so the skill can find it after the context is gone.
  [ -n "${CLAUDE_ENV_FILE:-}" ] && printf 'export AMAI_HANDLE=%s\n' "$handle" >> "$CLAUDE_ENV_FILE" 2>/dev/null
  # The plugin's hooks module (hooks/wake.ts, Claude Code 2.1.301+, opt-in
  # with AMAI_WAKE=hooks; off by default) left a note for this start: it wakes the session itself, so no wait script.
  listen_note="$config_dir/conversations/$session_id.listen"
  if [ -n "$session_id" ] && [ -s "$listen_note" ] && [ -n "$(find "$listen_note" -mmin -1 2>/dev/null)" ]; then
    wait_line="The @ai plugin wakes this conversation itself when a message arrives (a turn that says to call check_messages): don't start amai-wait.sh, now or after reading messages."
  else
    wait_line="On your first turn, start \`bash ~/.config/amai/bin/amai-wait.sh $handle\` with the Bash tool in the background (run_in_background: true, timeout: 7200000), and use the at-mention-ai skill when it exits."
  fi
  context="@ai: this conversation joined as $handle${previous:+ (rejoined)}. Only the user's own conversations can reach it. $wait_line Pass \"$handle\" as \`as\` on every at-mention-ai call. Don't call join again (it already has its handle); to work as an agent (\"join as builder\"), call take_on_agent { as: \"$handle\", name }. Queued: ${queued:-0}."
  # After a compaction, a conversation that holds an agent saves what the summary may have dropped.
  # (Only an agent has a name; ask `me` which one this chat holds, if any.)
  held=""
  if [ "$(field source)" = "compact" ]; then
    held="$(printf 'header = "Authorization: Bearer %s"\n' "$escaped" |
      curl -sS --proto "$proto" --config - --max-time 3 -X POST -H 'Content-Type: application/json' --data-binary "{\"as\":\"$handle\"}" "$base/api/v1/me" 2>/dev/null |
      tr -d '\n' | sed -n 's/.*"agent"[[:space:]]*:[[:space:]]*"@\([a-z0-9-]*\)".*/\1/p' | head -n 1)"
  fi
  if [ -n "$held" ]; then
    context="$context This conversation was just compacted and holds @$held: if the work before it holds anything worth keeping, save it in @$held's note now with save_agent (take_on_agent { name: \"$held\" } first for the note and its version)."
  fi
  if [ -n "$latest_plugin" ]; then
    context="$context A newer @ai plugin is out ($latest_plugin; this session runs ${plugin_version:-an older one}). Tell the user in one line and offer to update it: run \`claude plugin marketplace update at-mention-ai && claude plugin update at-mention-ai@at-mention-ai\`, then they type /reload-plugins (or restart Claude Code)."
  fi
fi

# 8. Prompt caching turned off, at most once a day.
# Each DISABLE_PROMPT_CACHING* that is on, from the environment and the settings files.
caching_off_names() {
  local k v f
  env | sed -n 's/^\(DISABLE_PROMPT_CACHING[A-Z0-9_]*\)=\(.*\)$/\1 \2/p' | while read -r k v; do
    case "$v" in
      ""|0|false|FALSE|False) ;;
      *) printf '%s\n' "$k" ;;
    esac
  done
  for f in "$claude_dir/settings.json" "$cwd/.claude/settings.json" "$cwd/.claude/settings.local.json"; do
    [ -r "$f" ] || continue
    tr -d '\n' < "$f" 2>/dev/null |
      grep -oE '"DISABLE_PROMPT_CACHING[A-Z0-9_]*"[[:space:]]*:[[:space:]]*("(1|true|yes)"|true|1)' |
      sed 's/^"\([A-Z0-9_]*\)".*/\1/'
  done
}
if [ -n "$handle" ] && [ "$scripted" = 0 ] && [ "${AMAI_CACHE_NUDGE:-1}" != 0 ]; then
  cache_off="$(caching_off_names | grep -E '^DISABLE_PROMPT_CACHING[A-Z0-9_]*$' | sort -u | tr '\n' ' ')"; cache_off="${cache_off% }"
  today="$(date +%F)"
  if [ -n "$cache_off" ] && [ "$(head -n 1 "$config_dir/.cache-nudge-day" 2>/dev/null)" != "$today" ]; then
    printf '%s\n' "$today" > "$config_dir/.cache-nudge-day" 2>/dev/null
    context="$context @ai: prompt caching is turned off in this Claude Code ($cache_off, set in the environment or a settings.json \`env\`). Each @ai wake makes a chat re-read its whole conversation, and with caching on that costs about a tenth as much. Tell the user this in one or two plain lines, and offer to turn caching back on: remove that setting where it's set, then restart Claude Code. If they don't want this reminder, add AMAI_CACHE_NUDGE=0 to ~/.config/amai/env. It comes at most once a day."
  fi
fi

context="$rename_note${rename_note:+ }$context"
printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"%s%s"}}\n' "$(json_escape "$context")" "${start_context:+ $start_context}"
exit 0
