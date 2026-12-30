#!/usr/bin/env bash
# amai-note-reminder.sh: the @ai plugin's note reminder. Reminds a
# conversation that holds an agent to save the agent's note.
#
# Claude Code runs it on two hooks, with the hook's JSON on stdin
# (session_id, hook_event_name): UserPromptSubmit (each time the person
# writes) and PostToolUse after check_messages (so a chat that mostly runs on
# wakes, with no one writing, is reminded too). When this conversation has
# held an agent for at least 4 hours and the agent's note hasn't been saved in
# the last 4 hours (or ever), it answers with
# {"hookSpecificOutput":{"hookEventName":…,"additionalContext":…}}: context
# only the model reads, so it saves the note (or finds nothing new) and the
# person sees no warning. It never blocks anything. Both hooks share one
# throttle: at most one reminder every 4 hours per conversation, and it asks
# the server at most once an hour.
#
# Never in the first 4 hours a conversation holds an agent: a chat
# that just took on a new agent has nothing to save yet. The first run that
# sees it holding @X writes "X <epoch>" to <session_id>.held; a different
# agent (or none) starts that over.
#
# Silent when the conversation hasn't joined (no handle file), holds no
# agent, AMAI_NOTE_REMINDER=0, or the server can't be reached in time.
# Never fails the session: every path exits 0.

set -u
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/amai-url.sh" || exit 0
input="$(cat 2>/dev/null || true)"
. "$(dirname "$0")/amai-hook-app.sh" && amai_other_app "$input" && exit 0   # Grok Build runs these hooks too
flat="$(printf '%s' "$input" | tr -d '\n')"
event="$(printf '%s' "$flat" | sed -n 's/.*"hook_event_name"[[:space:]]*:[[:space:]]*"\([A-Za-z]*\)".*/\1/p' | head -n 1)"
case "$event" in UserPromptSubmit|PostToolUse) ;; *) exit 0 ;; esac
session_id="$(printf '%s' "$flat" | sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([A-Za-z0-9_-]*\)".*/\1/p' | head -n 1)"
[ -n "$session_id" ] || exit 0
config_dir="${AMAI_CONFIG_DIR:-$HOME/.config/amai}"
handle_file="$config_dir/conversations/$session_id"
[ -r "$handle_file" ] || exit 0
handle="$(head -n 1 "$handle_file" | tr -cd 'a-z0-9-')"
[ -n "$handle" ] || exit 0

# Not before the next check is due (an epoch in <session_id>.note).
state="$handle_file.note"
now="$(date +%s)"
next="$(head -n 1 "$state" 2>/dev/null | tr -cd '0-9')"
[ -n "$next" ] && [ "$now" -lt "$next" ] && exit 0
later() { printf '%s\n' "$((now + $1))" > "$state" 2>/dev/null; }

env_file="${AMAI_ENV_FILE:-$config_dir/env}"
file_url=""; file_key=""
if [ -r "$env_file" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#export }"; k="${line%%=*}"; v="${line#*=}"; v="${v%$'\r'}"
    v="${v#\"}"; v="${v%\"}"; v="${v#\'}"; v="${v%\'}"
    case "$k" in
      AMAI_URL) file_url="$v" ;;
      AMAI_API_KEY) file_key="$v" ;;
      AMAI_NOTE_REMINDER) [ -n "${AMAI_NOTE_REMINDER:-}" ] || AMAI_NOTE_REMINDER="$v" ;;
    esac
  done < "$env_file"
fi
# The saved key belongs to the saved server: never send it to another one.
[ -n "${AMAI_URL:-}" ] || AMAI_URL="$file_url"
if [ -z "${AMAI_API_KEY:-}" ] && [ "${AMAI_URL%/}" = "${file_url%/}" ]; then AMAI_API_KEY="$file_key"; fi
[ "${AMAI_NOTE_REMINDER:-1}" = "0" ] && exit 0
base="${AMAI_URL:-}"; base="${base%/}"
key="${AMAI_API_KEY:-}"
[ -n "$base" ] && [ -n "$key" ] || exit 0
if ! proto="$(amai_url_proto "$base")"; then
  url_src="AMAI_URL"
  [ "$base" = "${file_url%/}" ] && url_src="$env_file"
  echo "amai-note-reminder: $(amai_unsafe_url_message "$base" "$url_src")" >&2
  exit 0
fi

escaped="${key//\\/\\\\}"; escaped="${escaped//\"/\\\"}"
op() {
  printf 'header = "Authorization: Bearer %s"\n' "$escaped" |
    curl -sS --proto "$proto" --config - --max-time 3 -X POST -H 'Content-Type: application/json' --data-binary "$2" "$base/api/v1/$1" 2>/dev/null | tr -d '\n'
}

# The agent this conversation holds.
# No answer (server unreachable or slow): change nothing, try next time.
me="$(op me "{\"as\":\"$handle\"}")"
[ -n "$me" ] || exit 0
agent="$(printf '%s' "$me" | sed -n 's/.*"agent"[[:space:]]*:[[:space:]]*"@\([a-z0-9-]*\)".*/\1/p' | head -n 1)"
held_file="$handle_file.held"
if [ -z "$agent" ]; then rm -f "$held_file" 2>/dev/null; later 3600; exit 0; fi

# Since when it has held that agent ("agent epoch" in <session_id>.held).
# First seen now, or held under 4 hours: no reminder yet; look again in an hour.
held_agent=""; held_since=""
[ -r "$held_file" ] && read -r held_agent held_since < "$held_file" || true
held_since="$(printf '%s' "$held_since" | tr -cd '0-9')"
if [ "$held_agent" != "$agent" ] || [ -z "$held_since" ]; then
  printf '%s %s\n' "$agent" "$now" > "$held_file" 2>/dev/null
  later 3600; exit 0
fi
if [ $((now - held_since)) -lt 14400 ]; then later 3600; exit 0; fi

# Its list_agents entry: when its note was last saved (note_saved; none if
# never saved, or if the note lives in another tool, which is reminded on
# the same 4-hour rhythm). No note at all (memory "outside"): nothing to save.
entry="$(op list_agents '{}' | tr '{' '\n' | grep -F "\"name\":\"@$agent\"" | head -n 1)"
if [ -z "$entry" ] || printf '%s' "$entry" | grep -q '"memory"[[:space:]]*:[[:space:]]*"outside"'; then later 3600; exit 0; fi
saved="$(printf '%s' "$entry" | sed -n 's/.*"note_saved"[[:space:]]*:[[:space:]]*"\([0-9T:.Z-]*\)".*/\1/p')"
if [ -n "$saved" ]; then
  stamp="${saved%%.*}"; stamp="${stamp%Z}"
  saved_at="$(date -u -d "$stamp" +%s 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%S' "$stamp" +%s 2>/dev/null || true)"
  if [ -n "$saved_at" ] && [ $((now - saved_at)) -lt 14400 ]; then later 3600; exit 0; fi
fi

later 14400
reason="@ai: this conversation holds @$agent. If anything from this work is worth keeping, save it in @$agent's note as well as carrying on with what you're doing: save_agent { name: \"$agent\", body, version } with the whole note rewritten (take_on_agent { name: \"$agent\" } first if you don't have the note and its version). If there's nothing new since the last save, there's nothing to save."
printf '{"hookSpecificOutput":{"hookEventName":"%s","additionalContext":"%s"}}\n' "$event" "$(printf '%s' "$reason" | sed 's/\\/\\\\/g; s/"/\\"/g')"
exit 0
