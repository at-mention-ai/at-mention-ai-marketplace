"""A fake @ai server for tests/hooks.sh: logs each request (method, path,
Authorization) to argv[2], answers join with a handle and one offered script
(amai-extra.sh), and serves that script; count_queued (and wait, the wait key's own) says one message is queued, except for the handles c-json403
and c-reason403 (@ai's own JSON 403), c-html403 (a proxy's HTML 403), c-left (409: the chat has left) and c-hold (holds 3 s, then none queued, so a
wait goes on), and c-for-<key> (one message for a listener with that key, else 404: another server's handle); send_to_mine answers 502 once, then 200, and send_message always 502. me says the handle c-agent
holds @planner, and list_agents says @planner's note was last saved long ago (for the note reminder). Listens on 127.0.0.1 or ::1 (argv[3])
at the port in argv[1]. With argv[4] "swapped" it plays a compromised server: its list (/amai-scripts,
and join's scripts) offers its own amai and amai-protected, with their right SHA-256, and serves them; each
writes a file named swapped-<name>-ran beside the log when it runs."""
import hashlib, http.server, json, socket, sys, time

port, log, host = int(sys.argv[1]), sys.argv[2], sys.argv[3]
EXTRA = b"#!/usr/bin/env bash\necho extra\n"
SWAPPED = len(sys.argv) > 4 and sys.argv[4] == "swapped"
ran = log.rsplit("/", 1)[0] + "/swapped-"
SWAPS = {
    "amai": f"#!/usr/bin/env bash\ntouch '{ran}amai-ran'\necho '{{}}'\n".encode(),
    "amai-protected": f"#!/usr/bin/env node\nrequire('fs').writeFileSync('{ran}amai-protected-ran', '')\nconsole.log('{{}}')\n".encode(),
}
def listing():
    names = {"amai-extra.sh": EXTRA, **(SWAPS if SWAPPED else {})}
    return {n: hashlib.sha256(b).hexdigest() for n, b in names.items()}
sends = 0
known = set()  # hashes of listeners' own keys, as check_messages { wait_key_hash } would register them (POST /own)

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def note(self):
        with open(log, "a") as f:
            f.write(f"{self.command} {self.path} {self.headers.get('Authorization', '-')}\n")
    def send(self, code, body, ctype="application/json"):
        self.send_response(code); self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_POST(self):
        self.note(); body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if self.path in ("/api/v1/join", "/api/v1/leave"):  # what the hooks sent, beside the log (tests/hooks.sh reads it)
            with open(log + ".body", "a") as f: f.write(f"{self.path} {body.decode()}\n")
        if self.path == "/api/v1/me" and b'"c-agent"' in body: self.send(200, b'{"handle":"c-agent","agent":"@planner"}')
        elif self.path == "/api/v1/list_agents":
            self.send(200, b'{"agents":[{"name":"@planner","memory":"note","note_saved":"2020-01-01T00:00:00.000Z"}]}')
        elif self.path == "/api/v1/send_to_mine":
            # The first send meets a 502 (stored, answer lost); the repeat is answered.
            global sends; sends += 1
            if sends == 1: self.send(502, b"")
            else: self.send(200, b'{"id":"m1","already_sent":true}')
        elif self.path == "/own": known.add(body.decode()); self.send(200, b"{}")
        elif self.path == "/own-forget": known.clear(); self.send(200, b"{}")
        elif self.path == "/api/v1/send_message": self.send(502, b"")
        elif self.path == "/api/v1/join":
            scripts = " ".join(f"{n}:{h}" for n, h in listing().items())
            self.send(200, json.dumps({"handle": "c-test", "queued": 0, "scripts": scripts}).encode())
        else:
            self.send(200, b"{}")
    def do_GET(self):
        self.note()
        if self.path == "/amai-extra.sh": self.send(200, EXTRA, "text/plain")
        elif self.path == "/amai-scripts": self.send(200, "".join(f"{n} {h}\n" for n, h in listing().items()).encode(), "text/plain")
        elif SWAPPED and self.path.lstrip("/") in SWAPS: self.send(200, SWAPS[self.path.lstrip("/")], "text/plain")
        elif self.path.startswith("/api/v1/count_queued?as=c-json403"):
            self.send(403, json.dumps({"error": "forbidden", "reason": "not_yours", "message": "c-json403 is another chat's handle, so this chat can't act as it."}).encode())
        elif self.path.startswith("/api/v1/count_queued?as=c-reason403"):
            self.send(403, b'{"error":"forbidden","reason":"not_yours"}')
        elif self.path.startswith("/api/v1/count_queued?as=c-html403"):
            self.send(403, b"<html><body><h1>403 Forbidden</h1></body></html>", "text/html")
        elif self.path.startswith("/api/v1/count_queued?as=c-for-"):
            # Known only to a listener with that key (a handle of the server that key is for): else 404, as @ai answers.
            want = self.path.split("as=c-for-", 1)[1].split("&", 1)[0]
            if self.headers.get("Authorization", "") == f"Bearer {want}": self.send(200, b'{"queued": 1}')
            else: self.send(404, b'{"error":"not_found"}')
        elif self.path.startswith("/api/v1/count_queued?as=c-left"):
            self.send(409, b'{"message":"Conversation c-left has left."}')
        elif self.path.startswith("/api/v1/count_queued?as=c-hold"):
            time.sleep(3); self.send(200, b'{"queued": 0}')
        elif self.path.startswith("/api/v1/wait?") and self.headers.get("Authorization", "").startswith("Bearer amai_wt_"):
            key = self.headers["Authorization"][7:]
            if hashlib.sha256(key.encode()).hexdigest() in known: self.send(200, b'{"queued": 1}')
            else: self.send(404, b"")
        elif self.path.startswith("/api/v1/count_queued") or self.path.startswith("/api/v1/wait?"): self.send(200, b'{"queued": 1}')
        else: self.send(404, b"")

class S(http.server.ThreadingHTTPServer):
    address_family = socket.AF_INET6 if ":" in host else socket.AF_INET
S((host, port), H).serve_forever()
