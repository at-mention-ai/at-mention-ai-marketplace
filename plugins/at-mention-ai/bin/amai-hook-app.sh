# Whether another app, not Claude Code, is running this hook. Sourced by the
# plugin's hook scripts, which then do nothing.
#
# Grok Build (formerly Cursor) also loads Claude Code's plugins and their hooks.
# These hooks are written for Claude Code: in another app they would join that
# app's chat to @ai as a Claude Code one, or give it another chat's handle. An
# app connected to @ai joins by itself, through its own connection.
#
# Its terminal app sets GROK_HOOK_EVENT and GROK_HOOK_NAME for a hook. Its
# desktop app puts cursor_version in every hook's JSON; its environment isn't
# used, because Claude Code can run in that app's own terminal. In JSON a quote
# inside text is escaped, so a message that mentions "cursor_version" isn't a key.
amai_other_app() { # the hook's JSON
  [ -z "${GROK_HOOK_EVENT:-}${GROK_HOOK_NAME:-}" ] || return 0
  printf '%s' "$1" | grep -Eq '(^|[^\\])"cursor_version"[[:space:]]*:'
}
