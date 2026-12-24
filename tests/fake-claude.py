#!/usr/bin/env python3
"""A fake `claude` for tests/hooks.sh: only `claude mcp add-json --scope user <name> <json>` and
`claude mcp remove <name> --scope user`, on $CLAUDE_CONFIG_DIR/.claude.json. Logs every command line it was
given, one per line, to $FAKE_CLAUDE_LOG (what another user of the computer could read in the process list)."""
import json, os, sys

args = sys.argv[1:]
with open(os.environ["FAKE_CLAUDE_LOG"], "a") as f:
    f.write(" ".join(args) + "\n")
path = os.path.join(os.environ["CLAUDE_CONFIG_DIR"], ".claude.json")
with open(path) as f:
    cj = json.load(f)
servers = cj.setdefault("mcpServers", {})
if args[:2] == ["mcp", "add-json"]:
    rest = [a for a in args[2:] if a not in ("--scope", "user")]
    servers[rest[0]] = json.loads(rest[1])
elif args[:2] == ["mcp", "remove"]:
    servers.pop(args[2], None)
else:
    sys.exit(f"fake claude: unknown command: {args}")
with open(path, "w") as f:
    json.dump(cj, f)
