#!/usr/bin/env bash
# amai-protected-hook.sh: the @ai plugin's PostToolUse hook for check_messages
# and message_history (DS-1736).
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
# as the tool's output. Nothing is logged. When there is nothing to open (no
# `sealed` in the answer: protection off, or this computer isn't paired), or
# anything fails (no helper, no Node.js, offline), it prints nothing and the
# answer stands as the server gave it (its placeholder says what to do).
# Never fails the tool call: every path exits 0.

set -u
input="$(cat 2>/dev/null || true)"
# Only answers that carry ciphertext: everything else passes untouched, without starting Node.
case "$input" in *'\"sealed\"'*|*'"sealed"'*) ;; *) exit 0 ;; esac

amai="${AMAI_CONFIG_DIR:-$HOME/.config/amai}/bin/amai"
[ -f "$amai" ] || amai="$(cd "$(dirname "$0")" && pwd)/amai"
[ -f "$amai" ] || exit 0

out="$(printf '%s' "$input" | bash "$amai" protected hook 2>/dev/null)" || exit 0
case "$out" in *'"hookSpecificOutput"'*) printf '%s\n' "$out" ;; esac
exit 0
