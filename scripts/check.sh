#!/usr/bin/env bash
# Checks this repo before anything is pushed (the pre-push hook runs it):
#
#   scripts/check.sh
#
# 1. `claude plugin validate` on the marketplace and the plugin.
# 2. The versions agree: plugin.json, and the marketplace's own and its entry's.
# 3. No secrets: gitleaks and trufflehog over the history and the working tree.
#    Both must be installed (brew install gitleaks trufflehog).
#    A trufflehog finding listed in scripts/trufflehog-known.txt (a known test
#    fixture, matched exactly) is dropped and said on stderr; any other fails.
# 2b. bin/amai and bin/amai-wait.sh name that version on their
#    "amai-plugin-version" line (the session-start hook won't put an older
#    copy over a newer one by it).
# 2c. bin/amai pins bin/amai-protected, the protected-messages helper the
#    plugin ships (its "amai-protected-sha256" line is that file's SHA-256):
#    amai runs no other copy. The helper is built in the @ai server repo;
#    copy it here and update the pin together. The Waker's scripts
#    (amai-waker.sh, amai-codex-waker.sh, amai-codex-listen.sh) are built there
#    too and ship here: the session-start hook copies them, and nothing
#    downloads them from a server.
# 2d. The inline URL safety check in bin/amai, bin/amai-wait.sh and the Waker's
#    scripts matches bin/amai-url.sh verbatim.
# 4. The standalone skill (skills/at-mention-ai/SKILL.md, for servers to serve
#    and for claude.ai's skill upload) is the plugin's skill apart from its
#    name and how it's invoked.
# 4b. tests/hooks.sh: the hooks against a fake server (the saved key goes
#    only to its own server; offered scripts only over HTTPS or from this
#    computer). Needs python3 and curl.
# 4c. No internal refs: no issue or decision-record number (DS-123,
#    ADR 0123) in any tracked file outside CHANGELOG: this repo is public.
# 5. Optional word list: if SCRUB_PATTERNS_FILE names a file of Perl regexes,
#    one per line, no tracked file may match any of them.
#
# Exits 1 on the first failure.
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { echo "check: $*" >&2; exit 1; }

command -v claude >/dev/null || fail "claude (Claude Code) isn't installed"
claude plugin validate . >/dev/null || fail "claude plugin validate . failed"
claude plugin validate plugins/at-mention-ai >/dev/null || fail "claude plugin validate plugins/at-mention-ai failed"

v_plugin=$(sed -n 's/^  "version": "\(.*\)",$/\1/p' plugins/at-mention-ai/.claude-plugin/plugin.json)
v_market=$(grep -o '"version": "[^"]*"' .claude-plugin/marketplace.json | cut -d'"' -f4 | sort -u)
[ -n "$v_plugin" ] && [ "$v_market" = "$v_plugin" ] || fail "versions disagree: plugin.json $v_plugin, marketplace.json $(echo $v_market)"

for f in amai amai-wait.sh; do
  v_copy=$(sed -n 's/^# amai-plugin-version: \([0-9.]*\).*/\1/p' "plugins/at-mention-ai/bin/$f" | head -n 1)
  [ "$v_copy" = "$v_plugin" ] || fail "plugins/at-mention-ai/bin/$f says amai-plugin-version ${v_copy:-(none)}, not $v_plugin: bump it with the plugin"
done

helper=plugins/at-mention-ai/bin/amai-protected
[ -x "$helper" ] && head -n 1 "$helper" | grep -qx '#!/usr/bin/env node' || fail "$helper is missing, not executable, or not a Node script"
pin=$(sed -n 's/^# amai-protected-sha256: \([0-9a-f]\{64\}\).*/\1/p' plugins/at-mention-ai/bin/amai | head -n 1)
have=$( (shasum -a 256 "$helper" 2>/dev/null || sha256sum "$helper") | cut -d' ' -f1)
[ "$pin" = "$have" ] || fail "plugins/at-mention-ai/bin/amai pins amai-protected ${pin:-(none)}, but $helper is $have: update the pin with the helper"

for f in amai-wait.sh amai-waker.sh amai-codex-waker.sh amai-codex-listen.sh; do
  [ -x "plugins/at-mention-ai/bin/$f" ] && head -n 1 "plugins/at-mention-ai/bin/$f" | grep -qx '#!/usr/bin/env bash' || fail "plugins/at-mention-ai/bin/$f is missing, not executable, or not a bash script"
done

url_block() { sed -n '/^# --- amai-url-check ---$/,/^# --- \/amai-url-check ---$/p' "$1"; }
want_url_block="$(url_block plugins/at-mention-ai/bin/amai-url.sh)"
[ -n "$want_url_block" ] || fail "plugins/at-mention-ai/bin/amai-url.sh is missing the amai-url-check block"
for f in amai amai-wait.sh amai-waker.sh amai-codex-waker.sh amai-codex-listen.sh; do
  [ "$(url_block "plugins/at-mention-ai/bin/$f")" = "$want_url_block" ] \
    || fail "plugins/at-mention-ai/bin/$f has an amai-url-check block that differs from plugins/at-mention-ai/bin/amai-url.sh"
done

standalone() { sed -e '/^name: /d' -e 's#/at-mention-ai:message#/at-mention-ai#g' "$1"; }
grep -qx 'name: at-mention-ai' skills/at-mention-ai/SKILL.md || fail "skills/at-mention-ai/SKILL.md isn't named at-mention-ai"
[ "$(standalone skills/at-mention-ai/SKILL.md)" = "$(standalone plugins/at-mention-ai/skills/message/SKILL.md)" ] \
  || fail "skills/at-mention-ai/SKILL.md differs from the plugin's skill (plugins/at-mention-ai/skills/message/SKILL.md) beyond its name: copy the change across"

refs=$(git grep -nE 'DS-[0-9]+|ADR [0-9]+' -- . ':!CHANGELOG*' ':!scripts/check.sh' || true)
[ -z "$refs" ] || fail "internal refs in a public file (describe the behaviour instead):
$refs"

tests/hooks.sh >/dev/null || fail "tests/hooks.sh failed (run it to see why)"

command -v gitleaks >/dev/null || fail "gitleaks isn't installed (brew install gitleaks)"
command -v trufflehog >/dev/null || fail "trufflehog isn't installed (brew install trufflehog)"
gitleaks git --no-banner --redact . >/dev/null 2>&1 || fail "gitleaks found something (run: gitleaks git --redact -v .)"
gitleaks dir --no-banner --redact . >/dev/null 2>&1 || fail "gitleaks found something in the working tree (run: gitleaks dir --redact -v .)"
# Findings come as JSON; a finding listed in scripts/trufflehog-known.txt (detector, file, full commit, SHA-256 of the
# Raw value, all exactly) is a known test fixture: dropped, and said on stderr. Any other finding fails.
th_out="$(mktemp)"
trufflehog git "file://$PWD" --no-update --json --results=verified,unknown > "$th_out" 2>/dev/null || { rm -f "$th_out"; fail "trufflehog didn't run (run: trufflehog git file://\$PWD --no-update)"; }
python3 - scripts/trufflehog-known.txt "$th_out" <<'PY' || { rm -f "$th_out"; fail "trufflehog found something (run: trufflehog git file://\$PWD --no-update)"; }
import hashlib, json, sys
known = set()
for line in open(sys.argv[1]):
    line = line.strip()
    if line and not line.startswith("#"):
        known.add(tuple(line.split()))
bad = 0
for line in open(sys.argv[2]):
    try:
        f = json.loads(line)
    except ValueError:
        continue
    if not isinstance(f, dict) or "DetectorName" not in f:
        continue
    git = f.get("SourceMetadata", {}).get("Data", {}).get("Git", {})
    key = (str(f.get("DetectorName")), str(git.get("file")), str(git.get("commit")), hashlib.sha256(str(f.get("Raw") or "").encode()).hexdigest())
    if key in known:
        print("check: trufflehog: ignored: known fixture %s in %s at %s (scripts/trufflehog-known.txt)" % (key[0], key[1], key[2][:12]), file=sys.stderr)
    else:
        bad += 1
        print("check: trufflehog: %s in %s at %s" % (key[0], key[1], key[2][:12]), file=sys.stderr)
sys.exit(1 if bad else 0)
PY
rm -f "$th_out"

if [ -n "${SCRUB_PATTERNS_FILE:-}" ]; then
  [ -r "$SCRUB_PATTERNS_FILE" ] || fail "SCRUB_PATTERNS_FILE isn't readable"
  hits=$(git ls-files -z | xargs -0 perl -ne '
    BEGIN { open my $f, "<", $ENV{SCRUB_PATTERNS_FILE} or die; @p = grep { length } map { chomp; $_ } <$f> }
    for my $p (@p) { if (/$p/) { print "$ARGV:$.\n"; last } }
    close ARGV if eof' || true)
  [ -z "$hits" ] || fail "these lines match the word list:
$hits"
fi
echo "check: ok ($v_plugin)"
