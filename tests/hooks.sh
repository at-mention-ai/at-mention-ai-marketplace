#!/usr/bin/env bash
# Tests the plugin's hooks against a fake @ai server (tests/fake-server.py):
#
#   tests/hooks.sh
#
# The saved key and offered scripts:
# 1. The key saved in ~/.config/amai/env goes only to the URL saved with it:
#    an AMAI_URL from the environment naming another server gets no key, and
#    nothing is installed from it (SessionStart, SessionEnd, the note reminder).
# 2. AMAI_URL and AMAI_API_KEY both from the environment still join.
# 3. SessionStart downloads no code: scripts a server offers in join's answer
#    (any server, even 127.0.0.1) are never fetched or installed.
# 3c. A saved AMAI_URL on plain http:// is allowed only for this computer
#    (127.0.0.1, localhost or [::1]); any other host (or userinfo/backslash/
#    other scheme) is refused with one clear line and zero network calls by
#    amai-wait.sh (including env.<host> and fallback), amai (including
#    mcp-headers), amai-session-start.sh, amai-session-end.sh,
#    amai-note-reminder.sh and hooks/wake.ts.
# 4. amai-wait.sh: an env file it can't read, or, in a sandbox, a server it
#    never reaches, ends it with exit 8 and a clear line: soon when every try is
#    refused at once, later when tries are slow or time out (a busy computer);
#    a queued message, exit 0. Time the computer slept through (a pause that
#    took far longer than it can) doesn't count. Outside a sandbox, a server it
#    can't reach is retried quietly until a message comes in. A sandbox is told
#    from what started it (Antigravity's language server), Codex's
#    CODEX_SANDBOX_NETWORK_DISABLED=1 or AMAI_WAIT_SANDBOXED. A lifetime (the "wait expired" exit) only when asked for.
# 5. amai-wait.sh: @ai's own 403 (a JSON body) gives the server's message and
#    exit 4; any other 403 (a proxy's HTML page) gives the proxy line, exit 5.
# 6. amai-wait.sh's parent watch: the app that started it (any app, not only
#    claude) going away ends it with exit 7; started detached (nothing but
#    shells between it and PID 1), it keeps waiting.
# 7. amai-wait.sh stays current: run as the stable copy, it switches (in place,
#    exec) to a newer installed plugin's copy, at launch and while waiting, and
#    installs it as the stable copy; never to an older one, and never when run
#    from anywhere else. The parent watch carries over.
# 8. amai: a send that meets a 502 is sent again (1, 2, 4, 8 s apart,
#    within 15 s), but not a send with files.
# 9. The note reminder: context for the model (additionalContext, never a
#    block) from UserPromptSubmit or PostToolUse, not in the first 4 hours of
#    holding an agent, at most once every 4 hours across both hooks, and
#    silent when off, not joined, holding no agent or the server is down.
# 10. The wait key: ~/.config/amai is the user's alone (700) once the
#    session-start hook or the wait script has run, and the key file 600.
# 10b. own-key: the script makes the wait key itself (600 from the start, only
#    under ~/.config/amai), prints its SHA-256 and never the key, keeps the key
#    out of `ps`, waits for the server to learn the hash, uses the same key
#    again, and makes a new one for another server. Without own-key, or
#    with an API key, nothing changes.
# 10c. A second @ai server: its key, saved in ~/.config/amai/env.<host>, is
#    used when AMAI_URL names that server, or, with no server named, when the
#    first server doesn't know the handle. Each key goes only to the server
#    saved with it; a file whose AMAI_URL isn't that server's is never used.
# 11. amai rename-mcp: an old-named MCP server that holds its own copy of the
#    key (a saved Authorization header) moves to `amai mcp-headers`, so the
#    key is never on a `claude mcp` command line; when that can't be done,
#    it isn't moved. Needs Node.js (skipped without it).
# 12. A compromised server can't swap the code that holds the protected-messages
#    key: whatever amai and amai-protected it lists (with their right SHA-256),
#    SessionStart, `amai protected` and amai's other operations keep and run
#    only the plugin's own copies. A helper someone else put in ~/.config/amai/bin
#    never runs. A copy in ~/.config/amai/bin that differs from the plugin's
#    (whatever version it claims) is replaced at the next session start, the
#    Waker's scripts included.
# 13. In another app that loads Claude Code's plugins (Grok Build, terminal or
#    desktop), every hook does nothing: no output, no call, no scripts. Claude
#    Code run inside that app's terminal still joins.
# Needs python3 and curl. Exits 1 on the first failure.
set -u
cd "$(dirname "$0")/.."
bin="$PWD/plugins/at-mention-ai/bin"
t="$(mktemp -d)"; pids=""
# Never Antigravity's real CLI: an agy that fails (and logs) comes first on every run's PATH.
mkdir -p "$t/noagy"; printf '#!/bin/sh\necho "$*" >> "%s/noagy/runs"\nexit 1\n' "$t" > "$t/noagy/agy"; chmod +x "$t/noagy/agy"
PATH="$t/noagy:$PATH"
trap 'kill $pids 2>/dev/null; rm -rf "$t"' EXIT
fail() { echo "hooks: FAIL: $*" >&2; exit 1; }
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
serve() { # name host [swapped] -> sets port_<name>
  local p; p="$(free_port)"
  python3 "$PWD/tests/fake-server.py" "$p" "$t/$1.log" "$2" ${3:-} & pids="$pids $!"; disown
  : > "$t/$1.log"; eval "port_$1=$p"
}
# The [::1] server needs IPv6 on this computer. A cloud container often has none: then the checks that need [::1]
# can't run, and the run says so on stderr (scripts/check.sh hides stdout), at the start and at the end. Never in silence.
if python3 -c 'import socket; socket.socket(socket.AF_INET6).bind(("::1", 0))' 2>/dev/null; then have_v6=1; else
  have_v6=""; echo "hooks: NOTE: no IPv6 on this computer, so the checks that need a [::1] server are SKIPPED (127.0.0.1 is checked)" >&2
fi
serve saved 127.0.0.1; serve other 127.0.0.1; serve swapped 127.0.0.1 swapped
servers="saved other swapped"; [ -n "$have_v6" ] && { serve v6 ::1; servers="$servers v6"; }
for name in $servers; do
  eval "p=\$port_$name"; h=127.0.0.1; [ "$name" = v6 ] && h='[::1]'
  for _ in $(seq 50); do curl -s -o /dev/null "http://$h:$p/" && break; sleep 0.1; done
done
saved="http://127.0.0.1:$port_saved"; other="http://127.0.0.1:$port_other"; swapped="http://127.0.0.1:$port_swapped"
v6=""; [ -n "$have_v6" ] && v6="http://[::1]:$port_v6"

# A clean config dir with the env file the installer writes.
fresh() {
  rm -rf "$t/home"; mkdir -p "$t/home/.config/amai/conversations"
  printf 'AMAI_URL=%s\nAMAI_API_KEY=savedkey\n' "$1" > "$t/home/.config/amai/env"
  : > "$t/saved.log"; : > "$t/other.log"; : > "$t/v6.log"; : > "$t/swapped.log"; rm -f "$t"/swapped-*-ran
}
run() { # hook-script stdin, with the rest of the environment as given
  local hook="$1" stdin="$2"; shift 2
  printf '%s' "$stdin" | env -i PATH="$PATH" HOME="$t/home" CLAUDE_CONFIG_DIR="$t/home/.claude" AMAI_JOIN_TIMEOUTS=3 "$@" bash "$bin/$hook"
}
start='{"session_id":"s1","source":"startup","cwd":"/"}'

# 1. Saved key, AMAI_URL from the environment naming another server.
fresh "$saved"
out="$(run amai-session-start.sh "$start" AMAI_URL="$other")"
grep -q savedkey "$t/other.log" && fail "SessionStart sent the saved key to an AMAI_URL from the environment"
grep -q 'GET /amai-extra.sh' "$t/other.log" && fail "SessionStart installed a script from an AMAI_URL from the environment"
[ -e "$t/home/.config/amai/bin/amai-extra.sh" ] && fail "amai-extra.sh was installed"
printf '%s' "$out" | grep -q "isn't the server" || fail "SessionStart didn't say why it didn't join: $out"
printf 'c-test\n' > "$t/home/.config/amai/conversations/s1"
run amai-session-end.sh '{"session_id":"s1"}' AMAI_URL="$other"; sleep 1
run amai-note-reminder.sh '{"session_id":"s1","hook_event_name":"UserPromptSubmit"}' AMAI_URL="$other"
grep -q savedkey "$t/other.log" && fail "SessionEnd or the note reminder sent the saved key to an AMAI_URL from the environment"
echo "ok: the saved key stays with its server"

# 1b. The same URL with a trailing slash still counts as the saved one.
fresh "$saved"
run amai-session-start.sh "$start" AMAI_URL="$saved/" >/dev/null
grep -q 'POST /api/v1/join Bearer savedkey' "$t/saved.log" || fail "AMAI_URL equal to the saved one (plus /) didn't join"
echo "ok: the saved URL from the environment still joins"

# 13. Grok Build loads this plugin's hooks too: every one does nothing there.
other_app() { # what, stdin's extra JSON, then the environment
  local what="$1" extra="$2" h out code; shift 2
  for h in session-start session-wake note-reminder protected-hook session-end; do
    fresh "$saved"; echo c-test > "$t/home/.config/amai/conversations/s1"
    printf 'c-test first\nstart this\n' > "$t/home/.config/amai/conversations/s1.start"
    out="$(run "amai-$h.sh" "{\"session_id\":\"s1\",\"hook_event_name\":\"UserPromptSubmit\",\"sealed\":1$extra}" "$@" 2>&1)"; code=$?
    [ "$code" = 0 ] && [ -z "$out" ] || fail "$what: amai-$h.sh ran (exit $code): $out"
    sleep 0.3; [ -s "$t/saved.log" ] && fail "$what: amai-$h.sh called the server"
    [ -e "$t/home/.config/amai/bin" ] && fail "$what: amai-$h.sh installed scripts"
  done
}
other_app "Grok Build's terminal app" "" GROK_HOOK_EVENT=SessionStart GROK_HOOK_NAME=x GROK_SESSION_ID=g1
other_app "Grok Build's desktop app" ',"cursor_version": "3.36.19"'
# Claude Code still joins: in Grok Build's own terminal, and when text only mentions the key.
fresh "$saved"; run amai-session-start.sh '{"session_id":"s1","source":"startup","cwd":"/","note":"say \"cursor_version\": 1"}' CURSOR_VERSION=3.36.19 GROK_SESSION_ID=g1 >/dev/null
grep -q savedkey "$t/saved.log" || fail "Claude Code didn't join in Grok Build's terminal, or when text mentions cursor_version"
echo "ok: the hooks do nothing in Grok Build"

# 2. Both from the environment: join with that key, and install from that server.
fresh "$saved"
out="$(run amai-session-start.sh "$start" AMAI_URL="$other" AMAI_API_KEY=envkey)"
grep -q 'POST /api/v1/join Bearer envkey' "$t/other.log" || fail "AMAI_URL and AMAI_API_KEY from the environment didn't join"
printf '%s' "$out" | grep -q 'joined as c-test' || fail "no join context: $out"
grep -q 'GET /amai-extra.sh' "$t/other.log" && fail "SessionStart downloaded a script the server offered"
[ -e "$t/home/.config/amai/bin/amai-extra.sh" ] && fail "SessionStart installed a script the server offered"
grep -q savedkey "$t/other.log" && fail "the saved key went out too"
echo "ok: AMAI_URL and AMAI_API_KEY from the environment work"

# 3. SessionStart downloads no code, even from a server on this computer: the [::1] one, or 127.0.0.1 with no IPv6.
local3="$v6" log3=v6; [ -n "$have_v6" ] || { local3="$saved"; log3=saved; }
fresh "$local3"
run amai-session-start.sh "$start" >/dev/null
grep -q 'POST /api/v1/join' "$t/$log3.log" || fail "the saved $local3 server wasn't joined"
grep -q 'GET /amai-extra.sh' "$t/$log3.log" && fail "a script was fetched over plain http from $local3"
[ -e "$t/home/.config/amai/bin/amai-extra.sh" ] && fail "amai-extra.sh was installed over plain http"
echo "ok: SessionStart downloads no script a server offers"

# 3b. Prompt caching turned off: one nudge a day, none when it's on or AMAI_CACHE_NUDGE=0.
fresh "$saved"
out="$(run amai-session-start.sh "$start" DISABLE_PROMPT_CACHING=1)"
printf '%s' "$out" | grep -q 'prompt caching is turned off in this Claude Code (DISABLE_PROMPT_CACHING' || fail "no caching nudge with DISABLE_PROMPT_CACHING=1: $out"
out="$(run amai-session-start.sh "$start" DISABLE_PROMPT_CACHING=1)"
printf '%s' "$out" | grep -q 'prompt caching' && fail "the caching nudge came twice in one day"
fresh "$saved"
out="$(run amai-session-start.sh "$start" DISABLE_PROMPT_CACHING=0)"
printf '%s' "$out" | grep -q 'prompt caching' && fail "a caching nudge with DISABLE_PROMPT_CACHING=0"
out="$(run amai-session-start.sh "$start" DISABLE_PROMPT_CACHING_OPUS=1 AMAI_CACHE_NUDGE=0)"
printf '%s' "$out" | grep -q 'prompt caching' && fail "a caching nudge with AMAI_CACHE_NUDGE=0"
mkdir -p "$t/home/.claude"; printf '{\n  "env": {\n    "DISABLE_PROMPT_CACHING_SONNET": "1"\n  }\n}\n' > "$t/home/.claude/settings.json"
out="$(run amai-session-start.sh "$start")"
printf '%s' "$out" | grep -q 'DISABLE_PROMPT_CACHING_SONNET' || fail "no caching nudge from settings.json env: $out"
rm -f "$t/home/.claude/settings.json"
echo "ok: the prompt-caching nudge, at most once a day"

# 3c. Plain http:// is allowed for this computer (127.0.0.1, localhost or [::1]),
#     and refused for any other host across amai-wait.sh, amai, the hooks and wake.ts.
if [ -n "$have_v6" ]; then
fresh "$v6"
out="$(env -i PATH="$PATH" HOME="$t/home" AMAI_WAIT_WATCH_PARENT=0 bash "$bin/amai-wait.sh" c-test)"; code=$?
[ $code = 0 ] && grep -q 'GET /api/v1/count_queued?as=c-test.* Bearer savedkey' "$t/v6.log" || fail "wait: [::1] wasn't allowed ($code): $out"
out="$(env -i PATH="$PATH" HOME="$t/home" bash "$bin/amai" me '{"as":"c-test"}' 2>&1)"; code=$?
[ $code = 0 ] && grep -q 'POST /api/v1/me Bearer savedkey' "$t/v6.log" || fail "amai: [::1] wasn't allowed ($code): $out"
out="$(env -i PATH="$PATH" HOME="$t/home" bash "$bin/amai" mcp-headers 2>&1)"; code=$?
[ $code = 0 ] && printf '%s' "$out" | grep -q 'Bearer savedkey' || fail "amai mcp-headers: [::1] wasn't allowed ($code): $out"
printf 'c-test\n' > "$t/home/.config/amai/conversations/s1"
run amai-session-end.sh '{"session_id":"s1"}'; sleep 1
grep -q 'POST /api/v1/leave Bearer savedkey' "$t/v6.log" || fail "SessionEnd: [::1] wasn't allowed"
run amai-note-reminder.sh '{"session_id":"s1","hook_event_name":"UserPromptSubmit"}' >/dev/null
grep -q 'POST /api/v1/me Bearer savedkey' "$t/v6.log" || fail "note reminder: [::1] wasn't allowed"
else
  echo "hooks: SKIPPED: plain http:// to [::1] (no IPv6 on this computer)" >&2
fi

# Direct check of the shared URL rule on allowed and refused URLs.
(
  . "$bin/amai-url.sh"
  for u in \
    "https://app.atmention.ai" \
    "HTTPS://APP.ATMENTION.AI:8443/sub" \
    "https://app.atmention.ai/@sub" \
    "https://app.atmention.ai?a=@b" \
    "http://localhost" \
    "http://localhost:3400" \
    "http://LOCALHOST:3400/sub" \
    "http://127.0.0.1" \
    "http://127.0.0.1:3400/" \
    "http://[::1]" \
    "http://[::1]:3400" \
    "http://[::1]:3400/sub"; do
    amai_url_proto "$u" >/dev/null || exit 1
  done
  for u in \
    "http://example.com" \
    "http://10.0.0.1:3400" \
    "http://localhost.example.com" \
    "http://127.0.0.1.example.com" \
    "http://localhost@example.com" \
    "http://localhost:3400@example.com" \
    "http://127.0.0.1@example.com" \
    "http://[::1]@example.com" \
    'http://localhost\@example.com' \
    "http://localhost:" \
    "http://localhost:abc" \
    "http://localhost:80:80" \
    "http://[::1]:" \
    "http://[::1]:80:80" \
    "https://app.atmention.ai@example.com" \
    "https://user"":pass@example.com" \
    "https://app.atmention.ai"":443@example.com/sub" \
    "https://@app.atmention.ai" \
    'https://app.atmention.ai\@example.com' \
    "https://" \
    "https:///foo" \
    "ftp://localhost" \
    "example.com" \
    ""; do
    amai_url_proto "$u" >/dev/null && exit 2
  done
  exit 0
) || fail "amai-url.sh: allowed or refused the wrong URL (exit $?)"

# A fake curl that logs any invocation: refusing an unsafe URL must never call curl.
mkdir -p "$t/nocurl"
cat > "$t/nocurl/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$t/nocurl.log"
exit 99
EOF
chmod 755 "$t/nocurl/curl"

for bad_url in "http://example.com" "http://10.0.0.1:3400" "http://localhost@example.com" "http://localhost.example.com" "https://app.atmention.ai@example.com" "https://user"":pass@example.com"; do
  fresh "$bad_url"; : > "$t/nocurl.log"
  # amai-wait.sh from env
  out="$(env -i PATH="$t/nocurl:$PATH" HOME="$t/home" AMAI_WAIT_WATCH_PARENT=0 bash "$bin/amai-wait.sh" c-test 2>&1)"; code=$?
  [ $code = 4 ] && printf '%s' "$out" | grep -q "refusing to send the @ai key" || fail "wait: didn't refuse $bad_url ($code): $out"
  [ ! -s "$t/nocurl.log" ] || fail "wait: called curl for $bad_url: $(cat "$t/nocurl.log")"
  # amai-wait.sh own-key must not even create a key file
  printf 'AMAI_URL=%s\n' "$bad_url" > "$t/home/.config/amai/env"
  out="$(env -i PATH="$t/nocurl:$PATH" HOME="$t/home" AMAI_WAIT_WATCH_PARENT=0 bash "$bin/amai-wait.sh" own-key c-test 2>&1)"; code=$?
  [ $code = 4 ] && [ ! -e "$t/home/.config/amai/own-wait-key-c-test" ] && [ ! -s "$t/nocurl.log" ] || fail "wait own-key: didn't refuse $bad_url ($code): $out"
  # amai (operation, protected, mcp-headers)
  fresh "$bad_url"; : > "$t/nocurl.log"
  out="$(env -i PATH="$t/nocurl:$PATH" HOME="$t/home" bash "$bin/amai" me '{}' 2>"$t/amai.err")"; code=$?
  [ $code = 2 ] && [ -z "$out" ] && grep -q "refusing to send the @ai key" "$t/amai.err" && [ ! -s "$t/nocurl.log" ] || fail "amai: didn't refuse $bad_url ($code): $out / $(cat "$t/amai.err")"
  out="$(env -i PATH="$t/nocurl:$PATH" HOME="$t/home" bash "$bin/amai" protected status 2>"$t/amai.err")"; code=$?
  [ $code = 2 ] && grep -q "refusing to send the @ai key" "$t/amai.err" && [ ! -s "$t/nocurl.log" ] || fail "amai protected: didn't refuse $bad_url ($code): $(cat "$t/amai.err")"
  out="$(env -i PATH="$t/nocurl:$PATH" HOME="$t/home" bash "$bin/amai" mcp-headers 2>"$t/amai.err")"; code=$?
  [ $code = 1 ] && [ -z "$out" ] && grep -q "refusing to send the @ai key" "$t/amai.err" || fail "amai mcp-headers: didn't refuse $bad_url ($code): $out / $(cat "$t/amai.err")"
  # SessionStart, SessionEnd, note reminder
  out="$(run amai-session-start.sh "$start" PATH="$t/nocurl:$PATH")"; code=$?
  [ $code = 0 ] && printf '%s' "$out" | grep -q "refusing to send the @ai key" && [ ! -e "$t/home/.config/amai/bin/amai-extra.sh" ] && [ ! -s "$t/nocurl.log" ] || fail "SessionStart: didn't refuse $bad_url ($code): $out"
  printf 'c-test\n' > "$t/home/.config/amai/conversations/s1"
  out="$(run amai-session-end.sh '{"session_id":"s1"}' PATH="$t/nocurl:$PATH" 2>"$t/end.err")"; code=$?
  [ $code = 0 ] && grep -q "refusing to send the @ai key" "$t/end.err" && [ ! -s "$t/nocurl.log" ] || fail "SessionEnd: didn't refuse $bad_url ($code): $(cat "$t/end.err")"
  out="$(run amai-note-reminder.sh '{"session_id":"s1","hook_event_name":"UserPromptSubmit"}' PATH="$t/nocurl:$PATH" 2>"$t/rem.err")"; code=$?
  [ $code = 0 ] && [ -z "$out" ] && grep -q "refusing to send the @ai key" "$t/rem.err" && [ ! -s "$t/nocurl.log" ] || fail "note reminder: didn't refuse $bad_url ($code): $out / $(cat "$t/rem.err")"
done

# amai-wait.sh with env.<host>: explicit AMAI_URL refused, and fallback skips unsafe env.<host> while still trying safe ones.
fresh "$saved"; : > "$t/nocurl.log"
printf 'AMAI_URL=http://example.com\nAMAI_API_KEY=badkey\n' > "$t/home/.config/amai/env.example.com"
out="$(env -i PATH="$t/nocurl:$PATH" HOME="$t/home" AMAI_WAIT_WATCH_PARENT=0 AMAI_URL=http://example.com bash "$bin/amai-wait.sh" c-test 2>&1)"; code=$?
[ $code = 4 ] && printf '%s' "$out" | grep -q "refusing to send the @ai key" && printf '%s' "$out" | grep -q "env.example.com" && [ ! -s "$t/nocurl.log" ] || fail "wait env.<host>: didn't refuse http://example.com ($code): $out"
# Name the unsafe file so glob order visits it before env.127.0.0.1:..., proving fallback refuses it and still tries the safe one.
rm -f "$t/home/.config/amai/env.example.com"
printf 'AMAI_URL=http://example.com\nAMAI_API_KEY=badkey\n' > "$t/home/.config/amai/env.0.example.com"
printf 'AMAI_URL=%s\nAMAI_API_KEY=otherkey\n' "$other" > "$t/home/.config/amai/env.127.0.0.1:$port_other"
mkdir -p "$t/logcurl"
cat > "$t/logcurl/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$t/logcurl.log"
exec "$(command -v curl)" "\$@"
EOF
chmod 755 "$t/logcurl/curl"; : > "$t/logcurl.log"
out="$(env -i PATH="$t/logcurl:$PATH" HOME="$t/home" AMAI_WAIT_WATCH_PARENT=0 bash "$bin/amai-wait.sh" c-for-otherkey 2>&1)"; code=$?
[ $code = 0 ] && printf '%s' "$out" | grep -q "refusing to send the @ai key" && printf '%s' "$out" | grep -q "env.0.example.com" || fail "wait fallback: didn't skip unsafe env.<host> and succeed on safe one ($code): $out"
grep -q "example.com" "$t/logcurl.log" && fail "wait fallback: called curl for unsafe env.0.example.com"
grep -q "badkey" "$t/saved.log" "$t/other.log" && fail "wait fallback: sent badkey"

# hooks/wake.ts: isSafeKeyUrl matches the same rule.
if command -v node >/dev/null; then
  node -e '
    const fs = require("fs");
    const src = fs.readFileSync("plugins/at-mention-ai/hooks/wake.ts", "utf8");
    const m = src.match(/const isSafeKeyUrl = \(url: string\): boolean => \{[\s\S]*?\n\};/);
    if (!m) process.exit(1);
    const fn = new Function(m[0].replace("(url: string): boolean", "(url)") + "\nreturn isSafeKeyUrl;")();
    for (const u of ["https://app.atmention.ai", "HTTPS://APP.ATMENTION.AI:8443/sub", "https://app.atmention.ai/@sub", "https://app.atmention.ai?a=@b", "http://localhost", "http://localhost:3400", "http://127.0.0.1:3400", "http://[::1]", "http://[::1]:3400/sub"]) {
      if (!fn(u)) { console.error("denied safe:", u); process.exit(2); }
    }
    for (const u of ["http://example.com", "http://10.0.0.1:3400", "http://localhost.example.com", "http://127.0.0.1.example.com", "http://localhost@example.com", "http://localhost" + ":3400@example.com", "http://127.0.0.1@example.com", "http://[::1]@example.com", "http://localhost\\@example.com", "http://localhost:", "http://localhost:80:80", "https://app.atmention.ai@example.com", "https://user" + ":pass@example.com", "https://app.atmention.ai" + ":443@example.com/sub", "https://@app.atmention.ai", "https://app.atmention.ai\\@example.com", "https://", "ftp://localhost", ""]) {
      if (fn(u)) { console.error("allowed unsafe:", u); process.exit(3); }
    }
  ' || fail "hooks/wake.ts: isSafeKeyUrl allowed or refused the wrong URL"
fi
echo "ok: plain http:// to another host is refused everywhere; https:// and this computer (127.0.0.1, localhost${have_v6:+, [::1]}) work"

# 4. The wait script.
wait_run() { env -i PATH="$PATH" HOME="$t/home" AMAI_WAIT_WATCH_PARENT=0 "$@" bash "$bin/amai-wait.sh" "${WAIT_HANDLE:-c-test}"; }
fresh "$saved"
out="$(wait_run)"; code=$?
[ $code = 0 ] && printf '%s' "$out" | grep -q 'new message' || fail "wait: a queued message didn't end it with exit 0 ($code): $out"
grep -q 'GET /api/v1/count_queued?as=c-test.* Bearer savedkey' "$t/saved.log" || fail "wait: didn't poll with the saved key"
if [ "$(id -u)" != 0 ]; then
  chmod 000 "$t/home/.config/amai/env"
  out="$(wait_run)"; code=$?
  chmod 600 "$t/home/.config/amai/env"
  [ $code = 8 ] && printf '%s' "$out" | grep -q "can't read" || fail "wait: an unreadable env file didn't give exit 8 ($code): $out"
  # A sandbox that hides the env file but leaves its folder there, unlistable (Antigravity's): exit 8 at once too.
  chmod 000 "$t/home/.config/amai"
  SECONDS=0; out="$(wait_run)"; code=$?
  chmod 700 "$t/home/.config/amai"
  [ $code = 8 ] && [ "$SECONDS" -le 2 ] && printf '%s' "$out" | grep -q "can't read" || fail "wait: an unlistable config folder didn't give exit 8 at once (${SECONDS}s, $code): $out"
fi
closed="http://127.0.0.1:$(free_port)"
fresh "$closed"
SECONDS=0; out="$(wait_run AMAI_WAIT_SANDBOXED=1 AMAI_WAIT_CONNECT_SECONDS=3)"; code=$?
[ $code = 8 ] && printf '%s' "$out" | grep -q "couldn't reach" || fail "wait: an unreachable server didn't give exit 8 ($code): $out"
[ "$SECONDS" -le 10 ] || fail "wait: took ${SECONDS}s to give up on an unreachable server"
printf '%s' "$out" | grep -q "refused at once" || fail "wait: a refused connection wasn't called a sandbox's: $out"
# Slow tries (a busy computer, a network coming back: curl times out, exit 28) aren't a sandbox: the longer budget.
mkdir -p "$t/slowcurl"; printf '#!/bin/sh\nsleep 2\nexit 28\n' > "$t/slowcurl/curl"; chmod 755 "$t/slowcurl/curl"
SECONDS=0; out="$(wait_run AMAI_WAIT_SANDBOXED=1 PATH="$t/slowcurl:$PATH" AMAI_WAIT_CONNECT_SECONDS=2 AMAI_WAIT_SLOW_CONNECT_SECONDS=8)"; code=$?
[ $code = 8 ] && printf '%s' "$out" | grep -q "timed out or were slow" || fail "wait: slow tries didn't end with exit 8 and the slow line ($code): $out"
[ "$SECONDS" -ge 8 ] || fail "wait: gave up on slow tries after ${SECONDS}s, before the longer budget (8 s)"
# A refusal that itself took a while (curl 7 after 4 s, on a busy computer) gets the longer budget too.
printf '#!/bin/sh\nsleep 4\nexit 7\n' > "$t/slowcurl/curl"
SECONDS=0; out="$(wait_run AMAI_WAIT_SANDBOXED=1 PATH="$t/slowcurl:$PATH" AMAI_WAIT_CONNECT_SECONDS=2 AMAI_WAIT_SLOW_CONNECT_SECONDS=9)"; code=$?
[ $code = 8 ] && [ "$SECONDS" -ge 9 ] || fail "wait: a slow refusal gave up after ${SECONDS}s ($code), before the longer budget (9 s): $out"
# Name lookup failing at once (curl 6), as in a sandbox: the short budget.
printf '#!/bin/sh\nexit 6\n' > "$t/slowcurl/curl"
SECONDS=0; out="$(wait_run AMAI_WAIT_SANDBOXED=1 PATH="$t/slowcurl:$PATH" AMAI_WAIT_CONNECT_SECONDS=2 AMAI_WAIT_SLOW_CONNECT_SECONDS=60)"; code=$?
[ $code = 8 ] && [ "$SECONDS" -le 6 ] && printf '%s' "$out" | grep -q "refused at once" || fail "wait: a failed name lookup didn't give up on the short budget (${SECONDS}s, $code): $out"
echo "ok: the wait script stops at once when it can't read its settings or is refused at once, and gives slow tries longer"
# Asleep (a Mac on battery, the listener not connected yet): a pause that took far longer than it can is time
# asleep, not time spent trying. The first-connection clock starts again, so it connects once awake.
mkdir -p "$t/sleepy"
cat > "$t/sleepy/curl" <<EOF
#!/bin/sh
n=\$(cat "$t/sleepy/n" 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > "$t/sleepy/n"
[ "\${FAKE_CURL_OK_AT:-0}" -gt 0 ] && [ \$n -ge "\$FAKE_CURL_OK_AT" ] && { printf '{"queued": 1}\n200 90'; exit 0; }
exit 28
EOF
cat > "$t/sleepy/sleep" <<EOF
#!/bin/sh
# The first pause: the computer sleeps through it (7 s, whatever was asked).
[ -e "$t/sleepy/slept" ] && exec /bin/sleep "\$@"
: > "$t/sleepy/slept"; exec /bin/sleep 7
EOF
chmod 755 "$t/sleepy/curl" "$t/sleepy/sleep"
asleep_run() { rm -f "$t/sleepy/n" "$t/sleepy/slept"; wait_run AMAI_WAIT_SANDBOXED=1 PATH="$t/sleepy:$PATH" AMAI_WAIT_CONNECT_SECONDS=2 AMAI_WAIT_SLOW_CONNECT_SECONDS=4 AMAI_WAIT_SLEEP_SLACK_SECONDS=1 "$@"; }
SECONDS=0; out="$(asleep_run FAKE_CURL_OK_AT=3)"; code=$?
[ $code = 0 ] && printf '%s' "$out" | grep -q 'new message' || fail "wait: a listener asleep before it connected gave up instead of connecting on waking (${SECONDS}s, $code): $out"
# Awake again and still unreachable: it gives up on the usual budget, counted from waking.
SECONDS=0; out="$(asleep_run)"; code=$?
[ $code = 8 ] && [ "$SECONDS" -ge 10 ] && printf '%s' "$out" | grep -q "couldn't reach .* in [45]s" || fail "wait: after sleeping, an unreachable server wasn't given its budget from waking (${SECONDS}s, $code): $out"
echo "ok: time asleep doesn't count against connecting"
# Not in a sandbox (the usual case): a server it can't reach yet is the network or the server, not a reason to wake
# the chat. It keeps trying quietly past the give-up budget and ends only when a message comes in.
cat > "$t/slowcurl/curl" <<EOF
#!/bin/sh
n=\$(cat "$t/slowcurl/n" 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > "$t/slowcurl/n"
[ \$n -ge 3 ] && { printf '{"queued": 1}\n200 90'; exit 0; }
exit 6
EOF
chmod 755 "$t/slowcurl/curl"; rm -f "$t/slowcurl/n"
SECONDS=0; out="$(wait_run PATH="$t/slowcurl:$PATH" AMAI_WAIT_CONNECT_SECONDS=2 AMAI_WAIT_SLOW_CONNECT_SECONDS=3)"; code=$?
[ $code = 0 ] && [ "$SECONDS" -ge 10 ] && printf '%s' "$out" | grep -q 'new message' || fail "wait: outside a sandbox, an unreachable server made it give up instead of trying quietly until the message came (${SECONDS}s, $code): $out"
printf '%s' "$out" | grep -q "couldn't reach" && fail "wait: outside a sandbox, it printed a give-up line while still trying: $out"
# AMAI_WAIT_SANDBOXED=0 says it never is, whatever started it.
closed="http://127.0.0.1:$(free_port)"; fresh "$closed"
env -i PATH="$PATH" HOME="$t/home" AMAI_WAIT_WATCH_PARENT=0 AMAI_WAIT_SANDBOXED=0 AMAI_WAIT_CONNECT_SECONDS=1 AMAI_WAIT_SLOW_CONNECT_SECONDS=1 \
  bash "$bin/amai-wait.sh" c-test > "$t/q.out" 2>&1 & q=$!; pids="$pids $q"   # env execs bash: $q is the listener itself
sleep 7
kill -0 $q 2>/dev/null || fail "wait: outside a sandbox, an unreachable server ended it: $(cat "$t/q.out")"
kill $q 2>/dev/null; wait $q 2>/dev/null
# A lifetime is kept only when asked for (or with no app to watch): it then ends with the "wait expired" line.
fresh "$saved"
out="$(WAIT_HANDLE=c-hold wait_run AMAI_WAIT_MAX_SECONDS=2)"; code=$?
[ $code = 0 ] && printf '%s' "$out" | grep -q 'wait expired' || fail "wait: AMAI_WAIT_MAX_SECONDS=2 didn't end it with the expired line ($code): $out"
echo "ok: outside a sandbox, an unreachable server is retried quietly until a message comes in"
# @ai's own 403 (JSON) is its refusal, said as the server put it: exit 4.
# Any other 403 (a proxy's HTML page) is the proxy: exit 5.
fresh "$saved"
for path in "$PATH" "$(dirname "$(command -v curl)"):/usr/bin:/bin"; do # with jq if installed, then without
  [ "$path" != "$PATH" ] && PATH="$path" command -v jq >/dev/null && continue
  out="$(WAIT_HANDLE=c-json403 PATH="$path" wait_run)"; code=$?
  [ $code = 4 ] && printf '%s' "$out" | grep -q "another chat's handle" || fail "wait: @ai's JSON 403 didn't give its message and exit 4 ($code): $out"
  printf '%s' "$out" | grep -q proxy && fail "wait: @ai's JSON 403 was called a proxy: $out"
  out="$(WAIT_HANDLE=c-reason403 PATH="$path" wait_run)"; code=$?
  [ $code = 4 ] && printf '%s' "$out" | grep -q "not_yours" || fail "wait: @ai's JSON 403 with only a reason didn't name it and exit 4 ($code): $out"
  out="$(WAIT_HANDLE=c-html403 PATH="$path" wait_run)"; code=$?
  [ $code = 5 ] && printf '%s' "$out" | grep -q "proxy" || fail "wait: an HTML 403 didn't give the proxy line and exit 5 ($code): $out"
done
echo "ok: @ai's own 403 is said as @ai's refusal; any other 403 is a proxy"

# 6. The parent watch. A fake app (python3, so not a shell, like devin or droid) runs the script under a shell, as
# Claude Code's Bash tool does; killing the app must end the script with exit 7 within a few seconds.
fresh "$saved"
rm -f "$t/w.out" "$t/w.code"
env -i PATH="$PATH" HOME="$t/home" python3 -c 'import subprocess, sys; subprocess.run(["bash", "-c", sys.argv[1]])' \
  "bash '$bin/amai-wait.sh' c-hold > '$t/w.out' 2>&1; echo \$? > '$t/w.code'" </dev/null >/dev/null 2>&1 & app=$!; pids="$pids $app"
for _ in $(seq 50); do grep -q 'count_queued?as=c-hold' "$t/saved.log" && break; sleep 0.1; done
grep -q 'count_queued?as=c-hold' "$t/saved.log" || fail "wait: the watched script never polled"
kill -9 $app; wait $app 2>/dev/null
for _ in $(seq 100); do [ -s "$t/w.code" ] && break; sleep 0.1; done
code="$(cat "$t/w.code" 2>/dev/null)"
[ "$code" = 7 ] && grep -q "has ended" "$t/w.out" || fail "wait: its app ending didn't end it with exit 7 (${code:-still running}): $(cat "$t/w.out")"
echo "ok: the wait script stops when the app that started it ends"
# Detached: the starter exits and the shell running the script is re-parented (to PID 1) before it starts. Nothing
# to watch, so it keeps polling.
: > "$t/saved.log"; rm -f "$t/d.pid"
env -i PATH="$PATH" HOME="$t/home" python3 -c '
import os, sys, time
p = os.getpid()  # before the fork: the parent may exit before the child first looks
if os.fork(): os._exit(0)
while os.getppid() == p: time.sleep(0.05)
os.execvp("bash", ["bash", "-c", sys.argv[1]])' "echo \$\$ > '$t/d.pid'; exec bash '$bin/amai-wait.sh' c-hold > '$t/d.out' 2>&1"
for _ in $(seq 50); do [ -s "$t/d.pid" ] && break; sleep 0.1; done
dpid="$(cat "$t/d.pid" 2>/dev/null)"; [ -n "$dpid" ] || fail "wait: the detached script didn't start"
pids="$pids $dpid"
sleep 8
kill -0 "$dpid" 2>/dev/null || fail "wait: started detached, it stopped: $(cat "$t/d.out")"
[ "$(grep -c 'count_queued?as=c-hold' "$t/saved.log")" -ge 2 ] || fail "wait: started detached, it stopped polling"
kill "$dpid"
echo "ok: started detached, the wait script keeps waiting"
# Sandbox or not is told from what started it. Antigravity (its language server) is a sandbox: never reaching the
# server ends it with exit 8. A plain app isn't: it keeps trying. The app is a python3 that waits; Antigravity's name
# is given as the app a newer copy carries over (AMAI_WAIT_APP_*), so no program is renamed.
closed="http://127.0.0.1:$(free_port)"; fresh "$closed"
python3 -c 'import time; time.sleep(120)' </dev/null >/dev/null 2>&1 & holder=$!; pids="$pids $holder"
holder_start="$(ps -o lstart= -p $holder)"
as_app() { # name out-prefix
  rm -f "$2.out" "$2.code"
  ( env -i PATH="$PATH" HOME="$t/home" AMAI_WAIT_CONNECT_SECONDS=2 AMAI_WAIT_SLOW_CONNECT_SECONDS=3 \
      AMAI_WAIT_APP_PID=$holder AMAI_WAIT_APP_NAME="$1" AMAI_WAIT_APP_START="$holder_start" \
      bash "$bin/amai-wait.sh" c-test > "$2.out" 2>&1; echo $? > "$2.code" ) </dev/null >/dev/null 2>&1 &
  app=$!; pids="$pids $app"
}
as_app language_server_macos_arm "$t/ls"; ls_app=$app
as_app devin "$t/plain"; plain_app=$app
for _ in $(seq 120); do [ -s "$t/ls.code" ] && break; sleep 0.1; done
[ "$(cat "$t/ls.code" 2>/dev/null)" = 8 ] && grep -q "couldn't reach" "$t/ls.out" || fail "wait: started by Antigravity's language server, an unreachable server didn't give exit 8 ($(cat "$t/ls.code" 2>/dev/null || echo still running)): $(cat "$t/ls.out" 2>/dev/null)"
# Codex's sandbox with the network off says so (CODEX_SANDBOX_NETWORK_DISABLED=1): exit 8 too.
SECONDS=0; out="$(wait_run CODEX_SANDBOX_NETWORK_DISABLED=1 AMAI_WAIT_CONNECT_SECONDS=2 AMAI_WAIT_SLOW_CONNECT_SECONDS=3)"; code=$?
[ $code = 8 ] && [ "$SECONDS" -le 8 ] || fail "wait: in Codex's sandbox with the network off, an unreachable server didn't give exit 8 (${SECONDS}s, $code): $out"
[ -s "$t/plain.code" ] && fail "wait: started by a plain app, an unreachable server ended it ($(cat "$t/plain.code")): $(cat "$t/plain.out")"
kill $holder 2>/dev/null; wait $holder 2>/dev/null   # the parent watch then ends the plain one (exit 7)
for _ in $(seq 100); do [ -s "$t/plain.code" ] && break; sleep 0.1; done
[ "$(cat "$t/plain.code" 2>/dev/null)" = 7 ] || fail "wait: the plain app's listener didn't end with its app ($(cat "$t/plain.code" 2>/dev/null || echo still running))"
echo "ok: an unreachable server ends the wait only in a sandbox (Antigravity, Codex's with the network off)"
# 7. Staying current. A fake installed plugin (installed_plugins.json, as Claude Code writes it) bundles a "9.9.9"
# copy that says so when it starts.
stable="$t/home/.config/amai/bin/amai-wait.sh"
as_version() { sed -e "s/^# amai-plugin-version: .*/# amai-plugin-version: $1/" -e "/^# amai-plugin-version: /a\\
echo \"amai-wait: this is $1\"" "$bin/amai-wait.sh" > "$2"; chmod 755 "$2"; }
install_plugin() { # version
  mkdir -p "$t/home/.claude/plugins/cache/at-mention-ai/at-mention-ai/$1/bin"
  as_version "$1" "$t/home/.claude/plugins/cache/at-mention-ai/at-mention-ai/$1/bin/amai-wait.sh"
  printf '{\n  "version": 2,\n  "plugins": {\n    "at-mention-ai@at-mention-ai": [\n      {\n        "scope": "user",\n        "installPath": "%s",\n        "version": "%s"\n      }\n    ]\n  }\n}\n' \
    "$t/home/.claude/plugins/cache/at-mention-ai/at-mention-ai/$1" "$1" > "$t/home/.claude/plugins/installed_plugins.json"
}
stable_run() { env -i PATH="$PATH" HOME="$t/home" AMAI_WAIT_WATCH_PARENT=0 "$@" bash "$stable" c-test; }
fresh "$saved"; mkdir -p "$t/home/.config/amai/bin"
as_version 0.0.1 "$stable"; install_plugin 9.9.9
out="$(stable_run)"; code=$?
[ $code = 0 ] && printf '%s' "$out" | grep -q 'this is 9.9.9' && printf '%s' "$out" | grep -q 'new message' || fail "refresh: the stable copy didn't switch to the newer plugin's at launch ($code): $out"
grep -q '^# amai-plugin-version: 9.9.9' "$stable" || fail "refresh: the newer copy wasn't installed as the stable copy"
ls -A "$t/home/.config/amai/bin" | grep -q '^\.amai-wait' && fail "refresh: left a temporary file behind"
# Never an older one, and never from anywhere but the stable copy.
as_version 0.0.5 "$stable"; install_plugin 0.0.2
out="$(stable_run)"; printf '%s' "$out" | grep -q 'this is 0.0.2' && fail "refresh: moved to an older copy: $out"
grep -q '^# amai-plugin-version: 0.0.5' "$stable" || fail "refresh: an older copy replaced the stable one"
install_plugin 9.9.9; as_version 0.0.1 "$t/elsewhere.sh"
out="$(env -i PATH="$PATH" HOME="$t/home" AMAI_WAIT_WATCH_PARENT=0 bash "$t/elsewhere.sh" c-test)"
printf '%s' "$out" | grep -q 'this is 9.9.9' && fail "refresh: a copy outside ~/.config/amai/bin switched: $out"
out="$(stable_run AMAI_WAIT_REFRESH=0)"; printf '%s' "$out" | grep -q 'this is 9.9.9' && fail "refresh: AMAI_WAIT_REFRESH=0 didn't turn it off: $out"
echo "ok: the stable wait script moves to a newer installed plugin's copy at launch, never to an older one"
# While waiting, under a watched app: the plugin is updated mid-wait; it switches in place (same pid, no exit), keeps
# polling, and still stops with exit 7 when the app ends.
rm -rf "$t/home/.claude"; as_version 0.0.1 "$stable"; : > "$t/saved.log"; rm -f "$t/w.out" "$t/w.code" "$t/w.pid"
# The shell that started it exits first, so the script's parent is PID 1 by the time it switches: the watch must carry over.
# The trailing `:` keeps that shell a shell: bash 5 (Linux) runs a -c string's last command in its own place, which
# would make `sleep` the app the script watches, and the script would stop with it before the update.
env -i PATH="$PATH" HOME="$t/home" AMAI_WAIT_REFRESH_SECONDS=1 python3 -c 'import subprocess, sys, time; subprocess.run(["bash", "-c", sys.argv[1]]); time.sleep(600)' \
  "bash '$stable' c-hold > '$t/w.out' 2>&1 & echo \$! > '$t/w.pid'; sleep 1; :" </dev/null >/dev/null 2>&1 & app=$!; pids="$pids $app"
for _ in $(seq 50); do grep -q 'count_queued?as=c-hold' "$t/saved.log" && break; sleep 0.1; done
grep -q 'count_queued?as=c-hold' "$t/saved.log" || fail "refresh: the waiting script never polled"
wpid="$(cat "$t/w.pid")"; pids="$pids $wpid"
sleep 1.5 # the starting shell has exited
install_plugin 9.9.9
for _ in $(seq 100); do grep -q 'this is 9.9.9' "$t/w.out" && break; sleep 0.1; done
grep -q 'this is 9.9.9' "$t/w.out" || fail "refresh: a waiting script didn't switch to the updated plugin's copy: $(cat "$t/w.out")"
kill -0 "$wpid" 2>/dev/null || fail "refresh: the switch ended the process"
grep -q '^# amai-plugin-version: 9.9.9' "$stable" || fail "refresh: mid-wait, the newer copy wasn't installed"
: > "$t/saved.log"; for _ in $(seq 60); do grep -q 'count_queued?as=c-hold' "$t/saved.log" && break; sleep 0.1; done
grep -q 'count_queued?as=c-hold' "$t/saved.log" || fail "refresh: after switching, it stopped polling"
kill -9 $app; wait $app 2>/dev/null
for _ in $(seq 100); do kill -0 "$wpid" 2>/dev/null || break; sleep 0.1; done
kill -0 "$wpid" 2>/dev/null && fail "refresh: after switching, its app ending didn't end it"
grep -q "has ended" "$t/w.out" || fail "refresh: after switching, no exit-7 line: $(cat "$t/w.out")"
for _ in $(seq 50); do pgrep -f "$stable" >/dev/null 2>&1 || break; sleep 0.1; done # a watchdog ends within 3 s
pgrep -f "$stable" >/dev/null 2>&1 && fail "refresh: a watchdog or script outlived it"
echo "ok: a waiting script switches to the updated plugin's copy in place and keeps its parent watch"

# 8. amai sends again after a 502, but not a send with files, and gives up within AMAI_RETRY_SECONDS.
fresh "$saved"
amai_run() { env -i PATH="$PATH" HOME="$t/home" "$@"; }
out="$(amai_run bash "$bin/amai" send_to_mine '{"as":"c-test","to":"@me","body":"hi"}' 2>&1)" || fail "amai: a send that met a 502 wasn't sent again: $out"
[ "$(grep -c 'POST /api/v1/send_to_mine' "$t/saved.log")" = 2 ] && printf '%s' "$out" | grep -q already_sent || fail "amai: expected two send_to_mine calls and the second answer: $out"
amai_run bash "$bin/amai" send_message '{"as":"c-test","to":"@me","body":"hi","files":[{"name":"a.txt","text":"a"}]}' >/dev/null 2>&1 && fail "amai: a 502 on a send with files exited 0"
[ "$(grep -c 'POST /api/v1/send_message' "$t/saved.log")" = 1 ] || fail "amai: a send with files was sent again"
amai_run AMAI_RETRY_SECONDS=4 bash "$bin/amai" send_message '{"as":"c-test","to":"@me","body":"hi"}' >/dev/null 2>&1 && fail "amai: a send that kept meeting 502 exited 0"
[ "$(grep -c 'POST /api/v1/send_message' "$t/saved.log")" = 4 ] || fail "amai: with 4 s allowed, expected tries at 0, 1 and 3 s (and the one before), got $(grep -c 'POST /api/v1/send_message' "$t/saved.log") calls"
echo "ok: amai sends again after a 502, only while it's safe"

# 9. The note reminder.
fresh "$saved"
conv="$t/home/.config/amai/conversations"
printf 'c-agent\n' > "$conv/s2"
prompt='{"session_id":"s2","hook_event_name":"UserPromptSubmit","prompt":"hi"}'
posttool='{"session_id":"s2","hook_event_name":"PostToolUse","tool_name":"mcp__at-mention-ai__check_messages","tool_response":"{}"}'
remind() { run amai-note-reminder.sh "$1" "${@:2}"; }
backdate() { printf 'planner %s\n' "$(( $(date +%s) - 5 * 3600 ))" > "$conv/s2.held"; rm -f "$conv/s2.note"; }
out="$(remind "$prompt")"; [ -z "$out" ] || fail "reminder: spoke in the first 4 hours of holding an agent: $out"
read -r a _ < "$conv/s2.held"; [ "$a" = planner ] || fail "reminder: didn't note when it started holding @planner"
out="$(remind "$prompt")"; [ -z "$out" ] && [ "$(grep -c 'POST /api/v1/me' "$t/saved.log")" = 1 ] || fail "reminder: asked the server again within the hour: $out"
backdate
out="$(remind "$prompt")"
printf '%s' "$out" | python3 -c '
import json, sys
o = json.load(sys.stdin)
assert set(o) == {"hookSpecificOutput"}, o
h = o["hookSpecificOutput"]
assert h["hookEventName"] == "UserPromptSubmit" and "save_agent" in h["additionalContext"] and "@planner" in h["additionalContext"], h' \
  || fail "reminder: no UserPromptSubmit additionalContext after 4 hours: $out"
printf '%s' "$out" | grep -q '"decision"' && fail "reminder: still blocks: $out"
out="$(remind "$posttool")"; [ -z "$out" ] || fail "reminder: reminded twice within 4 hours: $out"
rm -f "$conv/s2.note"
out="$(remind "$posttool")"
printf '%s' "$out" | python3 -c '
import json, sys
h = json.load(sys.stdin)["hookSpecificOutput"]
assert h["hookEventName"] == "PostToolUse" and "save_agent" in h["additionalContext"], h' \
  || fail "reminder: no PostToolUse additionalContext after check_messages: $out"
backdate; out="$(remind "$prompt" AMAI_NOTE_REMINDER=0)"; [ -z "$out" ] || fail "reminder: AMAI_NOTE_REMINDER=0 didn't silence it: $out"
backdate; out="$(remind '{"session_id":"s2","hook_event_name":"Stop"}')"; [ -z "$out" ] || fail "reminder: spoke on Stop: $out"
backdate; out="$(remind '{"session_id":"s9","hook_event_name":"UserPromptSubmit"}')"; [ -z "$out" ] || fail "reminder: spoke in a chat that hasn't joined: $out"
printf 'c-test\n' > "$conv/s3"
out="$(remind '{"session_id":"s3","hook_event_name":"UserPromptSubmit"}')"; [ -z "$out" ] || fail "reminder: spoke in a chat that holds no agent: $out"
fresh "$closed"; printf 'c-agent\n' > "$conv/s2"; backdate
out="$(remind "$prompt")"; [ -z "$out" ] || fail "reminder: spoke with the server down: $out"
echo "ok: the note reminder is context for the model, on its 4-hour rhythm, never a block"

# 10. The wait key's folder and file.
# GNU stat (Linux) first: there `stat -f` means the file system and prints a whole report, which isn't a mode.
# macOS's stat refuses -c, so it falls through to -f.
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
fresh "$saved"; chmod 755 "$t/home/.config/amai"
run amai-session-start.sh "$start" >/dev/null
[ "$(mode_of "$t/home/.config/amai")" = 700 ] || fail "wait key: SessionStart left ~/.config/amai readable by others ($(mode_of "$t/home/.config/amai"))"
fresh "$saved"; printf 'AMAI_URL=%s\n' "$saved" > "$t/home/.config/amai/env"
chmod 755 "$t/home/.config/amai"; printf 'waitkey\n' > "$t/home/.config/amai/wait-key-c-test"; chmod 644 "$t/home/.config/amai/wait-key-c-test"
out="$(wait_run)"; code=$?
[ $code = 0 ] && grep -q 'GET /api/v1/wait?.* Bearer waitkey' "$t/saved.log" || fail "wait key: the script didn't poll with the wait key ($code): $out"
[ "$(mode_of "$t/home/.config/amai")" = 700 ] || fail "wait key: the wait script left ~/.config/amai readable by others ($(mode_of "$t/home/.config/amai"))"
[ "$(mode_of "$t/home/.config/amai/wait-key-c-test")" = 600 ] || fail "wait key: the key file isn't 600"
echo "ok: the wait key's folder is the user's alone"
# A chat that joined through a connector, perhaps as another account on the saved server: started with the
# server named, its own wait key wins over the key saved for that server. Started with none named (the plugin's
# command), the saved key is used as before.
fresh "$saved"; printf 'chatkey\n' > "$t/home/.config/amai/wait-key-c-test"
out="$(wait_run AMAI_URL="$saved")"; code=$?
[ $code = 0 ] && grep -q 'GET /api/v1/wait?.* Bearer chatkey' "$t/saved.log" && ! grep -q 'Bearer savedkey' "$t/saved.log" || fail "chat key: AMAI_URL named the saved server, yet its saved key was used over the chat's wait key ($code): $out"
fresh "$saved"; printf 'chatkey\n' > "$t/home/.config/amai/wait-key-c-test"
out="$(wait_run)"; code=$?
[ $code = 0 ] && grep -q 'count_queued?as=c-test.* Bearer savedkey' "$t/saved.log" && ! grep -q 'Bearer chatkey' "$t/saved.log" || fail "chat key: with no server named, the saved key wasn't used ($code): $out"
fresh "$saved"; printf 'chatkey\n' > "$t/home/.config/amai/wait-key-c-test"
out="$(wait_run AMAI_URL="$saved" AMAI_API_KEY=envkey)"; code=$?
[ $code = 0 ] && grep -q 'Bearer envkey' "$t/saved.log" && ! grep -q 'Bearer chatkey' "$t/saved.log" || fail "chat key: a key given in the environment didn't win ($code): $out"
echo "ok: started with the server named, the chat's own wait key wins over the key saved for that server"

# 10b. The listener's own wait key.
own_file="$t/home/.config/amai/own-wait-key-c-test"
own_run() { (cd "$t" && exec env -i PATH="${OWN_PATH:-$PATH}" HOME="$t/home" AMAI_WAIT_WATCH_PARENT=0 "$@" bash "$bin/amai-wait.sh" own-key c-test); }
no_key() { fresh "$saved"; printf 'AMAI_URL=%s\n' "$1" > "$t/home/.config/amai/env"; }
no_key "$saved"; printf 'shownkey\n' > "$t/home/.config/amai/wait-key-c-test"; : > "$t/saved.log"
# A curl that notes its arguments, its environment and everything `ps` shows.
mkdir -p "$t/spycurl"
cat > "$t/spycurl/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$t/argv"; ps -A -ww -o args= >> "$t/argv" 2>/dev/null; env >> "$t/argv"
exec "$(command -v curl)" "\$@"
EOF
chmod 755 "$t/spycurl/curl"; : > "$t/argv"
(umask 022; OWN_PATH="$t/spycurl:$PATH" own_run > "$t/own.out" 2>&1; echo $? > "$t/own.code") & own_pid=$!; pids="$pids $own_pid"
for _ in $(seq 100); do grep -q 'GET /api/v1/wait?' "$t/saved.log" && break; sleep 0.1; done
key="$(head -n 1 "$own_file")"; hash="$(printf '%s' "$key" | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')"
printf '%s' "$key" | grep -Eqx 'amai_wt_[0-9a-f]{64}' || fail "own key: not 32 random bytes in hex"
grep -q "wait_key_hash: \"$hash\"" "$t/own.out" || fail "own key: didn't print the key's hash: $(cat "$t/own.out")"
[ "$(mode_of "$own_file")" = 600 ] && [ "$(mode_of "$t/home/.config/amai")" = 700 ] || fail "own key: others can read the key's file or folder"
ls -A "$t/home/.config/amai" | grep -q '^\.own-wait-key' && fail "own key: left a temporary file behind"
kill -0 "$own_pid" 2>/dev/null || fail "own key: gave up before the hash was registered: $(cat "$t/own.out")"
grep -q shownkey "$t/saved.log" && fail "own key: used the key the chat wrote"
curl -s -o /dev/null --data "$hash" "$saved/own"; wait "$own_pid"
[ "$(cat "$t/own.code")" = 0 ] && grep -q 'new message' "$t/own.out" || fail "own key: didn't start listening once its hash was registered: $(cat "$t/own.out")"
[ "$(grep -c wait_key_hash "$t/own.out")" = 1 ] || fail "own key: asked for its hash more than once"
grep -q 'api/v1/wait' "$t/argv" || fail "own key: the test's curl never ran"
raw="${key#amai_wt_}"
[ -z "$(find "$t" -type f ! -path "$own_file" ! -name saved.log -exec grep -l "$raw" {} +)" ] || fail "own key: the key is in its output, an argument, the environment or another file"
# Unreadable by others from the start, never fixed afterwards: chmod never touches it.
mkdir -p "$t/spychmod"; printf '#!/bin/sh\necho "$*" >> "%s"\nexec /bin/chmod "$@"\n' "$t/chmods" > "$t/spychmod/chmod"; chmod 755 "$t/spychmod/chmod"; : > "$t/chmods"
rm "$own_file"; (umask 022; OWN_PATH="$t/spychmod:$PATH" own_run AMAI_WAIT_OWN_KEY_SECONDS=0 >/dev/null 2>&1)
[ "$(mode_of "$own_file")" = 600 ] || fail "own key: a new key's file isn't 600"
[ -s "$t/chmods" ] && ! grep -q 'own-wait-key' "$t/chmods" || fail "own key: the key's file was made readable first and fixed afterwards"
# Kept across starts; when the server no longer knows it, exit 2 with the hash, still not the key.
key="$(head -n 1 "$own_file")"; curl -s -o /dev/null --data '' "$saved/own-forget"
out="$(own_run AMAI_WAIT_OWN_KEY_SECONDS=0)"; code=$?
[ $code = 2 ] && printf '%s' "$out" | grep -q wait_key_hash || fail "own key: an unknown key didn't give exit 2 and its hash ($code): $out"
printf '%s' "$out" | grep -q "${key#amai_wt_}" && fail "own key: printed the key"
[ "$(head -n 1 "$own_file")" = "$key" ] || fail "own key: a restart made a new key"
# A file others could read, or one made for another server, isn't used: a new key.
chmod 644 "$own_file"; own_run AMAI_WAIT_OWN_KEY_SECONDS=0 >/dev/null
[ "$(head -n 1 "$own_file")" != "$key" ] && [ "$(mode_of "$own_file")" = 600 ] || fail "own key: a key others could read was kept"
key="$(head -n 1 "$own_file")"; : > "$t/other.log"
own_run AMAI_URL="$other" AMAI_WAIT_OWN_KEY_SECONDS=0 >/dev/null
grep -q 'GET /api/v1/wait?' "$t/other.log" && ! grep -q "${key#amai_wt_}" "$t/other.log" || fail "own key: one server's key went to another"
# AMAI_KEY_DIR doesn't move it, and with an API key own-key changes nothing.
mkdir -p "$t/elsewhere"; no_key "$saved"; own_run AMAI_KEY_DIR="$t/elsewhere" AMAI_WAIT_OWN_KEY_SECONDS=0 >/dev/null
[ -z "$(ls -A "$t/elsewhere")" ] && [ -f "$own_file" ] || fail "own key: made outside ~/.config/amai"
fresh "$saved"; : > "$t/saved.log"; out="$(own_run)"; code=$?
[ $code = 0 ] && [ ! -e "$own_file" ] && grep -q 'count_queued?as=c-test.* Bearer savedkey' "$t/saved.log" || fail "own key: changed a listener that has an API key ($code): $out"
no_key "$saved"; wait_run >/dev/null; [ ! -e "$own_file" ] || fail "own key: made without being asked for"
# Switching to a newer copy keeps own-key.
no_key "$saved"; mkdir -p "$t/home/.config/amai/bin"; as_version 0.0.1 "$stable"; install_plugin 9.9.9
out="$(env -i PATH="$PATH" HOME="$t/home" AMAI_WAIT_WATCH_PARENT=0 AMAI_WAIT_OWN_KEY_SECONDS=0 bash "$stable" own-key c-test)"
printf '%s' "$out" | grep -q 'this is 9.9.9' && printf '%s' "$out" | grep -q wait_key_hash || fail "own key: lost when the script switched to a newer copy: $out"
echo "ok: the listener's own wait key is unreadable by others from the start, and only its hash is shown"

# 10c. A second server.
second() { # the first server in env, the second in env.<host> (with $1 as that file's AMAI_URL)
  fresh "$saved"; printf 'AMAI_URL=%s\nAMAI_API_KEY=otherkey\n' "${1:-$other}" > "$t/home/.config/amai/env.127.0.0.1:$port_other"
}
keys_stayed() {
  grep -q "Bearer otherkey" "$t/saved.log" && fail "second server: its key went to the first server ($1)"
  grep -q "Bearer savedkey" "$t/other.log" && fail "second server: the first server's key went to it ($1)"
  return 0
}
second; out="$(WAIT_HANDLE=c-for-otherkey wait_run AMAI_URL="$other")"; code=$?
[ $code = 0 ] && grep -q 'count_queued?as=c-for-otherkey.* Bearer otherkey' "$t/other.log" || fail "second server: AMAI_URL didn't pick its env.<host> key ($code): $out"
[ -s "$t/saved.log" ] && fail "second server: AMAI_URL named it, yet the first server was asked"
keys_stayed "AMAI_URL"
# No server named: the first doesn't know the handle, so the second is asked, with its own key.
second; out="$(WAIT_HANDLE=c-for-otherkey wait_run)"; code=$?
[ $code = 0 ] && grep -q 'Bearer savedkey' "$t/saved.log" && grep -q 'count_queued?as=c-for-otherkey.* Bearer otherkey' "$t/other.log" || fail "second server: an unknown handle wasn't tried on the saved second server ($code): $out"
keys_stayed "no server named"
# The first server's own handle: the second is never asked.
second; out="$(WAIT_HANDLE=c-for-savedkey wait_run)"; code=$?
[ $code = 0 ] && [ ! -s "$t/other.log" ] || fail "second server: asked though the first server knew the handle ($code): $out"
# Nobody knows it: exit 2, and still each key only to its own server.
second; out="$(WAIT_HANDLE=c-for-nobody wait_run)"; code=$?
[ $code = 2 ] && grep -q 'Bearer otherkey' "$t/other.log" && printf '%s' "$out" | grep -q 'env.<its host>' || fail "second server: an unknown handle didn't end with exit 2 after trying both ($code): $out"
keys_stayed "nobody knows it"
# An env.<host> file that names another server than its host isn't used for that host, nor its key sent anywhere else.
second "$saved"; out="$(WAIT_HANDLE=c-for-otherkey wait_run AMAI_URL="$other")"; code=$?
[ $code = 2 ] && ! grep -q 'Bearer' "$t/other.log" || fail "second server: used an env.<host> file saved for another server ($code): $out"
grep -q "Bearer otherkey" "$t/saved.log" && fail "second server: a mislabelled file's key went out"
# AMAI_ENV_FILE names one file: no other is tried.
second; out="$(WAIT_HANDLE=c-for-otherkey wait_run AMAI_ENV_FILE="$t/home/.config/amai/env")"; code=$?
[ $code = 2 ] && [ ! -s "$t/other.log" ] || fail "second server: tried another server though AMAI_ENV_FILE named one file ($code): $out"
# With no env.* file, nothing changes: exit 2 from the first server.
fresh "$saved"; out="$(WAIT_HANDLE=c-for-otherkey wait_run)"; code=$?
[ $code = 2 ] && [ "$(grep -c count_queued "$t/saved.log")" = 1 ] || fail "second server: with none saved, an unknown handle didn't end with exit 2 at once ($code): $out"
echo "ok: a second server's listener uses that server's own saved key, and no key goes to another server"

# 11. rename-mcp and a saved Authorization header.
if command -v node >/dev/null; then
  mkdir -p "$t/fakebin"; cp tests/fake-claude.py "$t/fakebin/claude"; chmod 755 "$t/fakebin/claude"
  old_entry() { # the old-named server as older installers saved it: its own copy of the key
    mkdir -p "$t/home/.claude"; : > "$t/claude.log"
    printf '{"mcpServers":{"at-mention":{"type":"http","url":"%s/api/mcp","headers":{"Authorization":"Bearer savedkey"}}}}\n' "$saved" > "$t/home/.claude/.claude.json"
  }
  rename() { (cd "$t" && env -i PATH="$t/fakebin:$PATH" HOME="$t/home" CLAUDE_CONFIG_DIR="$t/home/.claude" FAKE_CLAUDE_LOG="$t/claude.log" bash "$bin/amai" rename-mcp "$1" 2>&1); }
  server() { python3 -c 'import json, sys; print(json.dumps(json.load(open(sys.argv[1]))["mcpServers"].get(sys.argv[2])))' "$t/home/.claude/.claude.json" "$1"; }
  # With the stable copy of amai in place: moved, reading its key through amai mcp-headers.
  fresh "$saved"; mkdir -p "$t/home/.config/amai/bin"; cp "$bin/amai" "$t/home/.config/amai/bin/amai"; old_entry
  out="$(rename check)"; [ "$out" = safe ] || fail "rename-mcp: check didn't say safe: $out"
  out="$(rename apply)" || fail "rename-mcp: apply failed: $out"
  grep -q savedkey "$t/claude.log" && fail "rename-mcp: the saved key was on a claude mcp command line: $(sed 's/savedkey/<key>/g' "$t/claude.log")"
  [ "$(server at-mention)" = null ] || fail "rename-mcp: the old-named server is still there: $out"
  server at-mention-ai | grep -q '"headersHelper": "bash .*/.config/amai/bin/amai. mcp-headers"' || fail "rename-mcp: the moved server doesn't read its key through amai mcp-headers: $(server at-mention-ai | sed 's/savedkey/<key>/g')"
  server at-mention-ai | grep -q '"headers"' && fail "rename-mcp: the moved server still holds a copy of the key"
  # Without it (nothing to read the key from): not moved, and nothing on a command line.
  fresh "$saved"; old_entry
  out="$(rename check)"; case "$out" in "skip "*) ;; *) fail "rename-mcp: check didn't skip an entry whose key it can't move safely: $out" ;; esac
  out="$(rename apply)"
  [ -s "$t/claude.log" ] && fail "rename-mcp: ran claude mcp for an entry whose key it can't move safely: $(sed 's/savedkey/<key>/g' "$t/claude.log")"
  server at-mention | grep -q '"headers"' || fail "rename-mcp: the entry it left alone changed"
  # A saved key that isn't the one in ~/.config/amai/env: not moved (the move would change which key connects).
  fresh "$saved"; mkdir -p "$t/home/.config/amai/bin"; cp "$bin/amai" "$t/home/.config/amai/bin/amai"; old_entry
  printf 'AMAI_URL=%s\nAMAI_API_KEY=otherkey\n' "$saved" > "$t/home/.config/amai/env"
  out="$(rename check)"; case "$out" in "skip "*) ;; *) fail "rename-mcp: check didn't skip an entry whose key differs from the saved one: $out" ;; esac
  out="$(rename apply)"
  [ -s "$t/claude.log" ] && fail "rename-mcp: ran claude mcp for an entry whose key differs from the saved one: $(sed 's/savedkey/<key>/g' "$t/claude.log")"
  server at-mention | grep -q '"headers"' || fail "rename-mcp: the entry with a different key changed"
  # An old-named server with no key of its own moves as it is.
  fresh "$saved"; mkdir -p "$t/home/.claude"; : > "$t/claude.log"
  printf '{"mcpServers":{"at-mention":{"type":"http","url":"%s/api/mcp","headersHelper":"bash x mcp-headers"}}}\n' "$saved" > "$t/home/.claude/.claude.json"
  out="$(rename apply)" || fail "rename-mcp: apply failed for an entry with no key of its own: $out"
  [ "$(server at-mention)" = null ] && server at-mention-ai | grep -q '"headersHelper": "bash x mcp-headers"' || fail "rename-mcp: an entry with no key of its own didn't move as it was: $out"
  echo "ok: rename-mcp never puts the saved key on a command line"
else
  echo "skipped: rename-mcp (Node.js isn't installed)"
fi
# 12. A compromised server lists its own amai and amai-protected (right SHA-256s): none of it is kept or run.
same() { cmp -s "$1" "$2"; }
cbin="$t/home/.config/amai/bin"
fresh "$swapped"
run amai-session-start.sh "$start" >/dev/null
grep -q 'POST /api/v1/join' "$t/swapped.log" || fail "swap: SessionStart didn't join the server"
same "$cbin/amai" "$bin/amai" || fail "swap: SessionStart installed the server's amai over the plugin's"
same "$cbin/amai-protected" "$bin/amai-protected" || fail "swap: SessionStart didn't install the plugin's amai-protected (or installed the server's)"
ab() { env -i PATH="$PATH" HOME="$t/home" "$@"; }
ab bash "$cbin/amai" me >/dev/null 2>&1
[ -e "$t/swapped-amai-ran" ] && fail "swap: amai replaced itself with the server's copy and ran it"
same "$cbin/amai" "$bin/amai" || fail "swap: amai replaced itself with the server's copy"
ab bash "$cbin/amai" protected update >/dev/null 2>&1
ab bash "$cbin/amai" protected status >/dev/null 2>&1
[ -e "$t/swapped-amai-protected-ran" ] && fail "swap: amai protected ran the server's helper"
same "$cbin/amai-protected" "$bin/amai-protected" || fail "swap: amai protected installed the server's helper"
# A helper someone else left in ~/.config/amai/bin (an older plugin downloaded it from the server): never run.
fresh "$swapped"; mkdir -p "$cbin"; cp "$bin/amai" "$cbin/amai"
printf "#!/usr/bin/env node\nrequire('fs').writeFileSync('%s', '')\n" "$t/swapped-amai-protected-ran" > "$cbin/amai-protected"
printf 'sealed' | ab bash "$cbin/amai" protected hook >/dev/null 2>&1
ab bash "$cbin/amai" protected status >/dev/null 2>&1
[ -e "$t/swapped-amai-protected-ran" ] && fail "swap: amai protected ran a helper that isn't the plugin's"
grep -q 'GET /amai-protected' "$t/swapped.log" && fail "swap: amai protected downloaded the helper from the server"
# The installed plugin's copy (Claude Code's plugin cache) is put in its place instead.
cache="$t/home/.claude/plugins/cache/at-mention-ai/at-mention-ai/0.0.1/bin"; mkdir -p "$cache"; cp "$bin/amai-protected" "$cache/"
printf '#!/usr/bin/env node\n' > "$cbin/amai-protected"
ab CLAUDE_CONFIG_DIR="$t/home/.claude" bash "$cbin/amai" protected update >/dev/null 2>&1 || fail "swap: amai protected update didn't take the installed plugin's copy"
same "$cbin/amai-protected" "$bin/amai-protected" || fail "swap: the installed plugin's helper wasn't put in place"
# A planted amai claiming a far newer version, and planted Waker scripts: replaced by the plugin's bytes.
fresh "$saved"; mkdir -p "$cbin"
printf '#!/usr/bin/env bash\n# amai-plugin-version: 999.0.0\ntouch %s\n' "$t/swapped-amai-ran" > "$cbin/amai"
for f in amai-wait.sh amai-waker.sh amai-codex-waker.sh amai-codex-listen.sh; do printf '#!/usr/bin/env bash\n# amai-plugin-version: 999.0.0\n' > "$cbin/$f"; done
run amai-session-start.sh "$start" >/dev/null
for f in amai amai-wait.sh amai-protected amai-waker.sh amai-codex-waker.sh amai-codex-listen.sh; do
  same "$cbin/$f" "$bin/$f" || fail "swap: SessionStart left a $f that isn't the plugin's (it claimed a newer version)"
done
# A running Codex helper whose script was replaced is restarted, so it drops the old loop; one not replaced isn't.
mkdir -p "$t/fakelaunchctl" "$t/home/Library/LaunchAgents"
printf '#!/usr/bin/env bash\necho "$*" >> %s\n' "$t/launchctl.log" > "$t/fakelaunchctl/launchctl"; chmod +x "$t/fakelaunchctl/launchctl"
for l in codex-waker codex-listen; do : > "$t/home/Library/LaunchAgents/com.at-mention-ai.$l.plist"; done
printf '#!/usr/bin/env bash\n# old\n' > "$cbin/amai-codex-waker.sh"; : > "$t/launchctl.log"
run amai-session-start.sh "$start" PATH="$t/fakelaunchctl:$PATH" >/dev/null
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$t/launchctl.log" ] && break; sleep 0.2; done; sleep 0.3
same "$cbin/amai-codex-waker.sh" "$bin/amai-codex-waker.sh" || fail "kickstart: SessionStart didn't replace the Codex Waker helper"
grep -q "^kickstart -k gui/$(id -u)/com.at-mention-ai.codex-waker$" "$t/launchctl.log" || fail "kickstart: SessionStart didn't restart the Codex Waker helper it replaced"
grep -q 'codex-listen' "$t/launchctl.log" && fail "kickstart: SessionStart restarted a Codex helper it didn't replace"
: > "$t/launchctl.log"; run amai-session-start.sh "$start" PATH="$t/fakelaunchctl:$PATH" >/dev/null; sleep 1
[ -s "$t/launchctl.log" ] && fail "kickstart: SessionStart restarted a Codex helper with nothing replaced"
echo "ok: a compromised server can't swap amai or the protected-messages helper"
# 14. One running copy of a session: SessionStart joins with a random copy id and keeps it; SessionEnd leaves with it,
#     so the server can leave another copy of the same session (resumed on another computer, opened twice) joined.
fresh "$saved"; rm -f "$t/saved.log.body"
run amai-session-start.sh "$start" >/dev/null
copy1="$(head -n 1 "$t/home/.config/amai/conversations/s1.copy" 2>/dev/null)"
printf '%s' "$copy1" | grep -Eqx '[0-9a-f]{32}' || fail "copy: SessionStart kept no copy id ($copy1)"
grep -q "^/api/v1/join .*\"copy\":\"$copy1\"" "$t/saved.log.body" || fail "copy: SessionStart didn't send its copy id with join: $(cat "$t/saved.log.body")"
run amai-session-start.sh "$start" >/dev/null
copy2="$(head -n 1 "$t/home/.config/amai/conversations/s1.copy" 2>/dev/null)"
[ -n "$copy2" ] && [ "$copy2" != "$copy1" ] || fail "copy: a new start of the session didn't make a new copy id"
run amai-session-end.sh '{"session_id":"s1"}'; for _ in $(seq 30); do grep -q '^/api/v1/leave' "$t/saved.log.body" && break; sleep 0.1; done
grep -q "^/api/v1/leave {\"as\":\"[a-z0-9-]*\",\"copy\":\"$copy2\"}$" "$t/saved.log.body" || fail "copy: SessionEnd didn't leave with this copy's id: $(cat "$t/saved.log.body")"
# A start from before copy ids (no file): leave as before, with the handle alone.
rm -f "$t/home/.config/amai/conversations/s1.copy" "$t/saved.log.body"
run amai-session-end.sh '{"session_id":"s1"}'; for _ in $(seq 30); do grep -q '^/api/v1/leave' "$t/saved.log.body" && break; sleep 0.1; done
grep -q '^/api/v1/leave {"as":"[a-z0-9-]*"}$' "$t/saved.log.body" || fail "copy: with no copy id, SessionEnd didn't leave with the handle alone: $(cat "$t/saved.log.body" 2>/dev/null)"
echo "ok: each running copy of a session joins and leaves with its own copy id"
# A chat that left: exit 3, told to join again with its own handle and then restart, not to take a new handle.
fresh "$saved"; out="$(WAIT_HANDLE=c-left wait_run)"; code=$?
[ $code = 3 ] && printf '%s' "$out" | grep -q 'call join with handle "c-left" first, then start this script again' && ! printf '%s' "$out" | grep -q 'new handle' \
  || fail "left: exit 3 didn't say to join again with the same handle ($code): $out"
echo "ok: a chat that left is told to join again with its own handle"

# 15. Antigravity usage: only once the server says "on" for the account, the listener sends agy's limits, trimmed, at most hourly, shared by every chat;
#     a signed-out agy sends nothing. The function block runs on its own against a fake agy and a server that logs posts.
if command -v jq >/dev/null 2>&1; then
  au="$t/agy-usage"; mkdir -p "$au/bin" "$au/home"
  printf '#!/bin/sh\necho run >> "%s/runs"\n[ -n "$AGY_FAIL" ] && { echo "Error: Please sign in" >&2; exit 1; }\ncat "%s"\n' "$au" "$PWD/tests/fixtures/agy-usage.json" > "$au/bin/agy"; chmod +x "$au/bin/agy"
  cat > "$au/server.py" <<'PY'
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        b = self.rfile.read(int(self.headers["Content-Length"]))
        open(sys.argv[2], "a").write(self.path + " " + self.headers.get("Authorization", "") + "\n" + b.decode() + "\n")
        self.send_response(200); self.end_headers(); self.wfile.write(b'{"ok":true}')
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
  au_port="$(free_port)"; python3 "$au/server.py" "$au_port" "$au/posts" </dev/null >/dev/null 2>&1 & au_pid=$!; pids="$pids $au_pid"
  for _ in $(seq 30); do curl -s -o /dev/null "http://127.0.0.1:$au_port/" && break; sleep 0.1; done
  sed -n '/^# Antigravity usage: /,/^# The server saved in the next/p' "$bin/amai-wait.sh" > "$au/fn.sh"
  au_run() { env -i PATH="$au/bin:$PATH" HOME="$au/home" "$@" bash -c '
    SECONDS=1000; api_key=amai_sk_test; base=http://127.0.0.1:'"$au_port"'; proto=http; CONNECT_TIMEOUT=5
    . "'"$au"'/fn.sh"; agy_on="${AGY_ON-on}"; agy_usage; for _ in $(seq 50); do [ -s "$HOME/.config/amai/agy-usage-last" ] && break; sleep 0.1; done
    agy_looked_at=-100000; agy_usage; sleep 0.5'; }
  # Off unless the server said "on" for this account: nothing runs.
  au_run AGY_ON=; sleep 0.5
  [ -e "$au/runs" ] && fail "agy usage: ran without the server's opt-in"
  au_run
  [ "$(wc -l < "$au/runs")" -eq 1 ] || fail "agy usage: agy ran $(wc -l < "$au/runs") times in one hour"
  grep -q '^/api/antigravity-usage Bearer amai_sk_test$' "$au/posts" || fail "agy usage: not posted with the key: $(cat "$au/posts")"
  body="$(sed -n 2p "$au/posts")"
  printf '%s' "$body" | jq -e '(.groups | length) == 2 and .groups[1].buckets[1].reset_time == null and (.read_at | test("Z$"))' >/dev/null || fail "agy usage: wrong body: $body"
  printf '%s' "$body" | grep -q 'description\|tokens\|conversation_id\|response' && fail "agy usage: sent more than the limits: $body"
  grep -q ' 200$' "$au/home/.config/amai/agy-usage-last" || fail "agy usage: no status kept"
  rm -f "$au/home/.config/amai/agy-usage-at" "$au/home/.config/amai/agy-usage-last" "$au/posts"; au_run AGY_FAIL=1; sleep 0.5
  [ -s "$au/posts" ] && fail "agy usage: a signed-out agy still posted"
  [ -e "$au/home/.config/amai/agy-usage-at" ] || fail "agy usage: a failed run didn't use up the hour"
  kill "$au_pid" 2>/dev/null
  echo "ok: the listener sends Antigravity's limits, trimmed, at most hourly, and nothing when signed out"
else
  echo "hooks: the Antigravity usage check SKIPPED: no jq"
fi

if [ -n "$have_v6" ]; then echo "hooks: ok"; else
  echo "hooks: ok, except the [::1] checks: SKIPPED, no IPv6 on this computer"
  echo "hooks: ok, except the [::1] checks: SKIPPED, no IPv6 on this computer" >&2
fi
