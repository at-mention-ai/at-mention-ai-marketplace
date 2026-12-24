#!/usr/bin/env bash
# amai-session-start.sh: the @ai plugin's SessionStart hook (solo mode).
#
# Claude Code runs it at the start of every conversation with the hook's JSON
# on stdin (session_id, source, cwd). It:
#   1. Copies the plugin's scripts to ~/.config/amai/bin/ when they differ, so
#      the skill and permission rules can name a path that survives plugin
#      updates (plugin files move on update). Never an older plugin's over a
#      newer one's (bin/.plugin-version says which plugin copied them last,
#      and each copy's "amai-plugin-version" line which plugin it came from: a
#      session still running the old plugin would otherwise put its copies
#      back), and never over an amai the server listed (bin/.amai-from-server):
#      that one is kept current from the server (step 4, and amai itself).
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
#      AMAI_START_EXTRAS=0 leaves that out. Scripts they offer (`scripts`:
#      "name:sha256 …") are downloaded to ~/.config/amai/bin/ when missing or
#      changed (over HTTPS only, or from this computer), and kept only if the SHA-256 matches. So are amai (the copy in
#      ~/.config/amai/bin, which then follows the server rather than the
#      plugin; a server that stops listing it hands it back) and amai-protected, the
#      protected-messages helper, which the server lists only once the account
#      has protection on (over HTTPS only, or from this computer). Old copies of it from plugin 0.3.x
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
field() { printf '%s' "$input" | tr -d '\n' | sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n 1; }
json_escape() { printf '%s' "$1" | tr -d '\000-\037' | sed 's/\\/\\\\/g; s/"/\\"/g'; }

config_dir="${AMAI_CONFIG_DIR:-$HOME/.config/amai}"
here="$(cd "$(dirname "$0")" && pwd)"

# 1. Stable copies of the scripts.
sum() { (shasum -a 256 "$1" 2>/dev/null || sha256sum "$1" 2>/dev/null) | cut -d' ' -f1; }
# Whether version $1 is at least $2 (dotted numbers).
version_ge() { awk -v a="$1" -v b="$2" 'BEGIN { n = split(a, x, "."); m = split(b, y, "."); k = n > m ? n : m; for (i = 1; i <= k; i++) { if (x[i] + 0 > y[i] + 0) exit 0; if (x[i] + 0 < y[i] + 0) exit 1 } exit 0 }'; }
plugin_version="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([0-9.]*\)".*/\1/p' "$here/../.claude-plugin/plugin.json" 2>/dev/null | head -n 1)"
# The amai in bin/ came from the server (its SHA-256 is the one it listed): leave it to step 4.
from_server() { [ -f "$config_dir/bin/amai" ] && [ -s "$config_dir/bin/.amai-from-server" ] && [ "$(sum "$config_dir/bin/amai")" = "$(head -n 1 "$config_dir/bin/.amai-from-server")" ]; }
# The plugin version a copy came from (its "amai-plugin-version" line; none before 0.4.34).
copy_version() { sed -n 's/^# amai-plugin-version: \([0-9.]*\).*/\1/p' "$1" 2>/dev/null | head -n 1; }
copy_from_plugin() {
  local f copied=0 last theirs tmp
  last="$(head -n 1 "$config_dir/bin/.plugin-version" 2>/dev/null | tr -cd '0-9.')"
  [ -z "$last" ] || [ -z "$plugin_version" ] || version_ge "$plugin_version" "$last" || return 0
  for f in "$@"; do
    [ -f "$here/$f" ] || continue
    [ "$f" = amai ] && from_server && continue
    cmp -s "$here/$f" "$config_dir/bin/$f" && continue
    # Never an older copy over a newer one.
    theirs="$(copy_version "$config_dir/bin/$f")"
    [ -n "$theirs" ] && [ -n "$plugin_version" ] && ! version_ge "$plugin_version" "$theirs" && continue
    tmp="$(mktemp "$config_dir/bin/.$f.XXXXXX" 2>/dev/null)" || continue
    if cp "$here/$f" "$tmp" 2>/dev/null && chmod 755 "$tmp" && mv -f "$tmp" "$config_dir/bin/$f"; then copied=1; else rm -f "$tmp" 2>/dev/null; fi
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
copy_from_plugin amai amai-wait.sh

# Retired protected-messages helpers: plugin 0.3.x (named at-mention) shipped
# amai-protected with P-256 keys. Nothing may run that crypto, so its copies go;
# the current helper comes from the server (below, or `amai protected`).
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
      AMAI_AUTOJOIN|AMAI_AUTOJOIN_SCRIPTED|AMAI_START_EXTRAS)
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
[ -n "$plugin_version" ] && body="$body,\"plugin_version\":\"$plugin_version\""
body="$body}"

escaped="${key//\\/\\\\}"; escaped="${escaped//\"/\\\"}"
join_once() {
  printf 'header = "Authorization: Bearer %s"\n' "$escaped" |
    curl -sS --config - --max-time "$1" -w '\n%{http_code}' -X POST -H 'Content-Type: application/json' --data-binary "$body" "$base/api/v1/join" 2>/dev/null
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
      curl -sS --config - --max-time 3 -X POST -H 'Content-Type: application/json' --data-binary "{\"as\":\"$handle\"}" "$base/api/v1/me" 2>/dev/null |
      tr -d '\n' | sed -n 's/.*"agent"[[:space:]]*:[[:space:]]*"@\([a-z0-9-]*\)".*/\1/p' | head -n 1)"
  fi
  if [ -n "$held" ]; then
    context="$context This conversation was just compacted and holds @$held: if the work before it holds anything worth keeping, save it in @$held's note now with save_agent (take_on_agent { name: \"$held\" } first for the note and its version)."
  fi
  if [ -n "$latest_plugin" ]; then
    context="$context A newer @ai plugin is out ($latest_plugin; this session runs ${plugin_version:-an older one}). Tell the user in one line and offer to update it: run \`claude plugin marketplace update at-mention-ai && claude plugin update at-mention-ai@at-mention-ai\`, then they type /reload-plugins (or restart Claude Code). ~/.config/amai/bin/amai updates itself from the server, so it works straight away."
  fi
fi

# Scripts the server offers: fetched when missing or changed, kept only if the SHA-256 matches.
# Every one comes only over HTTPS (or from this computer itself).
# amai-protected (the protected-messages helper, Node) is listed only for an
# account with protection on, and must start #!/usr/bin/env node; amai must
# start #!/usr/bin/env bash.
scripts="$(printf '%s' "$answer" | tr -d '\n' | sed -n 's/.*"scripts"[[:space:]]*:[[:space:]]*"\([a-z0-9.: -]*\)".*/\1/p' | head -n 1)"
amai_listed=0
for s in $scripts; do
  f="${s%%:*}"; want="${s#*:}"
  printf '%s' "$f" | grep -Eq '^(amai|amai-[a-z0-9-]+\.sh|amai-protected)$' || continue
  [ "$f" = amai-wait.sh ] && continue
  printf '%s' "$want" | grep -Eq '^[0-9a-f]{64}$' || continue
  if [ "$f" = amai ]; then
    amai_listed=1
    # Already the listed copy: the server vouches for it from now on.
    if [ -f "$config_dir/bin/amai" ] && [ "$(sum "$config_dir/bin/amai")" = "$want" ]; then
      printf '%s\n' "$want" > "$config_dir/bin/.amai-from-server" 2>/dev/null; continue
    fi
  fi
  [ -f "$config_dir/bin/$f" ] && [ "$(sum "$config_dir/bin/$f")" = "$want" ] && continue
  # Over HTTPS only (or from this computer), whichever script.
  case "$base" in
    http://*@*) continue ;;  # "@" can hide another host behind localhost
    https://*) proto='=https' ;;
    http://localhost|http://localhost[:/]*|http://127.0.0.1|http://127.0.0.1[:/]*) proto='=http' ;;  # a server on this computer
    *) continue ;;
  esac
  # amai and the protected-messages helper: the right kind of script, too.
  shebang=""; limit=3
  [ "$f" = amai-protected ] && { shebang='#!/usr/bin/env node'; limit=8; }
  [ "$f" = amai ] && { shebang='#!/usr/bin/env bash'; limit=8; }
  tmp="$(mktemp "$config_dir/bin/.$f.XXXXXX" 2>/dev/null)" || continue
  if curl -fsS --proto "$proto" --max-time "$limit" "$base/$f" -o "$tmp" 2>/dev/null && [ "$(sum "$tmp")" = "$want" ] &&
     { [ -z "$shebang" ] || head -n 1 "$tmp" | grep -qx "$shebang"; }; then
    chmod 755 "$tmp" && mv -f "$tmp" "$config_dir/bin/$f" &&
      { [ "$f" = amai ] && printf '%s\n' "$want" > "$config_dir/bin/.amai-from-server" 2>/dev/null; true; }
  fi
  rm -f "$tmp" 2>/dev/null
done

# A server that answered but doesn't list amai (any longer): the plugin's copy again.
if [ -n "$handle" ] && [ "$amai_listed" = 0 ] && [ -f "$config_dir/bin/.amai-from-server" ]; then
  rm -f "$config_dir/bin/.amai-from-server" 2>/dev/null
  copy_from_plugin amai
fi

context="$rename_note${rename_note:+ }$context"
printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"%s%s"}}\n' "$(json_escape "$context")" "${start_context:+ $start_context}"
exit 0
