#!/usr/bin/env bash
# Tests the plugin's hooks against a fake @ai server (tests/fake-server.py):
#
#   tests/hooks.sh
#
# DS-2040 (audit F-04e9ddf06c, F-256afa036a, X-95a694375d):
# 1. The key saved in ~/.config/amai/env goes only to the URL saved with it:
#    an AMAI_URL from the environment naming another server gets no key, and
#    nothing is installed from it (SessionStart, SessionEnd, Stop).
# 2. AMAI_URL and AMAI_API_KEY both from the environment still join.
# 3. Scripts the server offers come only over HTTPS or from 127.0.0.1/localhost.
# 4. amai-wait.sh (DS-1932): an env file it can't read, or a server it never
#    reaches, ends it with exit 8 and a clear line; a queued message, exit 0.
# Needs python3 and curl. Exits 1 on the first failure.
set -u
cd "$(dirname "$0")/.."
bin="$PWD/plugins/at-mention-ai/bin"
t="$(mktemp -d)"; pids=""
trap 'kill $pids 2>/dev/null; rm -rf "$t"' EXIT
fail() { echo "hooks: FAIL: $*" >&2; exit 1; }
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
serve() { # name host -> sets port_<name>
  local p; p="$(free_port)"
  python3 "$PWD/tests/fake-server.py" "$p" "$t/$1.log" "$2" & pids="$pids $!"; disown
  : > "$t/$1.log"; eval "port_$1=$p"
}
serve saved 127.0.0.1; serve other 127.0.0.1; serve v6 ::1
for name in saved other v6; do
  eval "p=\$port_$name"; h=127.0.0.1; [ "$name" = v6 ] && h='[::1]'
  for _ in $(seq 50); do curl -s -o /dev/null "http://$h:$p/" && break; sleep 0.1; done
done
saved="http://127.0.0.1:$port_saved"; other="http://127.0.0.1:$port_other"; v6="http://[::1]:$port_v6"

# A clean config dir with the env file the installer writes.
fresh() {
  rm -rf "$t/home"; mkdir -p "$t/home/.config/amai/conversations"
  printf 'AMAI_URL=%s\nAMAI_API_KEY=savedkey\n' "$1" > "$t/home/.config/amai/env"
  : > "$t/saved.log"; : > "$t/other.log"; : > "$t/v6.log"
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
run amai-session-stop.sh '{"session_id":"s1"}' AMAI_URL="$other"
grep -q savedkey "$t/other.log" && fail "SessionEnd or Stop sent the saved key to an AMAI_URL from the environment"
echo "ok: the saved key stays with its server"

# 1b. The same URL with a trailing slash still counts as the saved one.
fresh "$saved"
run amai-session-start.sh "$start" AMAI_URL="$saved/" >/dev/null
grep -q 'POST /api/v1/join Bearer savedkey' "$t/saved.log" || fail "AMAI_URL equal to the saved one (plus /) didn't join"
echo "ok: the saved URL from the environment still joins"

# 2. Both from the environment: join with that key, and install from that server.
fresh "$saved"
out="$(run amai-session-start.sh "$start" AMAI_URL="$other" AMAI_API_KEY=envkey)"
grep -q 'POST /api/v1/join Bearer envkey' "$t/other.log" || fail "AMAI_URL and AMAI_API_KEY from the environment didn't join"
printf '%s' "$out" | grep -q 'joined as c-test' || fail "no join context: $out"
[ -x "$t/home/.config/amai/bin/amai-extra.sh" ] || fail "a 127.0.0.1 server's script wasn't installed"
grep -q savedkey "$t/other.log" && fail "the saved key went out too"
echo "ok: AMAI_URL and AMAI_API_KEY from the environment work"

# 3. A plain-http server that isn't 127.0.0.1/localhost: join, but install nothing.
fresh "$v6"
run amai-session-start.sh "$start" >/dev/null
grep -q 'POST /api/v1/join' "$t/v6.log" || fail "the saved [::1] server wasn't joined"
grep -q 'GET /amai-extra.sh' "$t/v6.log" && fail "a script was fetched over plain http from a server that isn't 127.0.0.1/localhost"
[ -e "$t/home/.config/amai/bin/amai-extra.sh" ] && fail "amai-extra.sh was installed over plain http"
echo "ok: offered scripts only over https or from this computer"

# 4. The wait script.
wait_run() { env -i PATH="$PATH" HOME="$t/home" AMAI_WAIT_WATCH_PARENT=0 "$@" bash "$bin/amai-wait.sh" c-test; }
fresh "$saved"
out="$(wait_run)"; code=$?
[ $code = 0 ] && printf '%s' "$out" | grep -q 'new message' || fail "wait: a queued message didn't end it with exit 0 ($code): $out"
grep -q 'GET /api/v1/count_queued?as=c-test.* Bearer savedkey' "$t/saved.log" || fail "wait: didn't poll with the saved key"
if [ "$(id -u)" != 0 ]; then
  chmod 000 "$t/home/.config/amai/env"
  out="$(wait_run)"; code=$?
  chmod 600 "$t/home/.config/amai/env"
  [ $code = 8 ] && printf '%s' "$out" | grep -q "can't read" || fail "wait: an unreadable env file didn't give exit 8 ($code): $out"
fi
closed="http://127.0.0.1:$(free_port)"
fresh "$closed"
SECONDS=0; out="$(wait_run AMAI_WAIT_CONNECT_SECONDS=3)"; code=$?
[ $code = 8 ] && printf '%s' "$out" | grep -q "couldn't reach" || fail "wait: an unreachable server didn't give exit 8 ($code): $out"
[ "$SECONDS" -le 10 ] || fail "wait: took ${SECONDS}s to give up on an unreachable server"
echo "ok: the wait script stops at once when it can't read its settings or reach the server"
echo "hooks: ok"
