#!/usr/bin/env bash
# amai-protected-hook.sh: the @ai plugin's PostToolUse hook for check_messages
# and message_history.
#
# With protected messages on, the server can't read them: a paired computer's
# key gets each one's ciphertext (`sealed`) next to a placeholder. This hook
# hands the tool's answer to amai-protected (the protected-messages helper,
# `amai protected hook`), which opens them with this computer's key and
# answers Claude Code with the same output, the text in place of the
# placeholders (updatedMCPToolOutput). So a paired computer reads them with no
# extra step.
#
# The key never leaves the helper's process: only the opened text goes back,
# as the tool's output, into this Claude session (its transcript and the
# model), as any message's text does. Nothing is logged. When there is nothing
# to open (no `sealed` in the answer: protection off, or this computer isn't
# paired) it prints nothing. When the helper can't run (no helper, no Node.js
# for it, offline, no copy matching the one amai pins), the answer goes back with
# its ciphertext taken out (if Node.js is there to do it), so the session
# gets the server's placeholders, which say what to do. Never fails the tool
# call: every path exits 0.

set -u
input="$(cat 2>/dev/null || true)"
. "$(dirname "$0")/amai-hook-app.sh" && amai_other_app "$input" && exit 0   # Grok Build runs these hooks too
# Only answers that carry ciphertext: everything else passes untouched, without starting Node.
case "$input" in *'\"sealed\"'*|*'"sealed"'*) ;; *) exit 0 ;; esac

amai="${AMAI_CONFIG_DIR:-$HOME/.config/amai}/bin/amai"
[ -f "$amai" ] || amai="$(cd "$(dirname "$0")" && pwd)/amai"

# The helper, given at most AMAI_HOOK_HELPER_SECONDS (20 by default; the hook
# has 30) so the fallback below still runs when it hangs (a slow server, say).
# Its output is read straight from the pipe: the opened text never touches disk.
run_helper() {
  local limit="${AMAI_HOOK_HELPER_SECONDS:-20}" pid watchdog rc
  case "$limit" in ''|*[!0-9]*) limit=20 ;; esac
  printf '%s' "$input" | bash "$amai" protected hook 2>/dev/null &
  pid=$!
  # amai execs Node, so this pid is the helper once it runs; its children go too.
  ( sleep "$limit"; pkill -TERM -P "$pid" 2>/dev/null; kill -TERM "$pid" 2>/dev/null ) </dev/null >/dev/null 2>&1 &
  watchdog=$!
  wait "$pid"; rc=$?
  kill -TERM "$watchdog" 2>/dev/null; pkill -TERM -P "$watchdog" 2>/dev/null
  return "$rc"
}
if [ -f "$amai" ]; then
  out="$(run_helper)" && case "$out" in *'"hookSpecificOutput"'*) printf '%s\n' "$out"; exit 0 ;; esac
fi

# The helper didn't open them: the same answer without the ciphertext (only @ai's own reads).
node=""
for n in "$(command -v node 2>/dev/null)" /opt/homebrew/bin/node /usr/local/bin/node; do
  [ -n "$n" ] && [ -x "$n" ] && { node="$n"; break; }
done
[ -n "$node" ] || exit 0
printf '%s' "$input" | "$node" -e '
let raw = "";
process.stdin.on("data", (c) => (raw += c)).on("end", () => {
  try {
    const input = JSON.parse(raw);
    if (input.hook_event_name !== "PostToolUse" || !/^mcp__at-mention(-ai)?__(check_messages|message_history)$/.test(input.tool_name || "")) return;
    const strip = (text) => {
      const o = JSON.parse(text);
      let changed = false;
      for (const v of Object.values(o)) if (Array.isArray(v)) for (const m of v) if (m && typeof m === "object" && "sealed" in m) { delete m.sealed; changed = true; }
      return changed ? JSON.stringify(o, null, 2) : null;
    };
    const r = input.tool_response;
    // A content array, or a result holding one ({ content: [...] }): answered as the content array.
    const blocks = Array.isArray(r) ? r : r && typeof r === "object" && Array.isArray(r.content) ? r.content : null;
    let updated;
    if (typeof r === "string") updated = strip(r) ?? undefined;
    else if (blocks) {
      let changed = false;
      updated = blocks.map((b) => { if (!b || b.type !== "text" || typeof b.text !== "string") return b; try { const t = strip(b.text); if (t === null) return b; changed = true; return { ...b, text: t }; } catch { return b; } });
      if (!changed) updated = undefined;
    }
    if (updated !== undefined) process.stdout.write(JSON.stringify({ hookSpecificOutput: { hookEventName: "PostToolUse", updatedMCPToolOutput: updated } }) + "\n");
  } catch {}
});' 2>/dev/null
exit 0
