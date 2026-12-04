#!/usr/bin/env python3
"""Lab only. A local stand-in for two APIs, used to test backfill.sh without Datadog access:

  POST /api/v2/dora/deployments   the Datadog list contract from the public OpenAPI spec: body
                                  data.attributes{from,to,limit,query,sort}, limit default 10 and maximum 1000,
                                  no cursor. Serves the events in the fixture file.
  POST /logs/v1/singles[/failafter/N]   a Coralogix stand-in: accepts a singles array, logs how many entries and
                                  their timestamp; with /failafter/N it answers 400 from the N+1th request on.
  GET  /repos/...                 a GitHub stand-in that answers rate-limit errors before it answers 200:
                                  /repos/rl/secondary/...  -> 403 + Retry-After: 2, then 200
                                  /repos/rl/primary/...    -> 403 + X-RateLimit-Remaining: 0 + reset in 3 s, then 200
                                  /repos/rl/tooMany/...    -> 429 + Retry-After: 1 (twice), then 200
                                  /repos/rl/server/...     -> 502 once, then 200
                                  /repos/rl/missing/...    -> 404 always
Every request is appended to the log file given as argv[3].
Usage: mock-server.py PORT FIXTURE.json LOGFILE
"""
import json, sys, time
from http.server import BaseHTTPRequestHandler, HTTPServer

PORT, FIXTURE, LOG = int(sys.argv[1]), sys.argv[2], sys.argv[3]
EVENTS = json.load(open(FIXTURE))["data"]
HITS = {}

def log(line):
    with open(LOG, "a") as f:
        f.write(line + "\n")

class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, code, body, headers=None):
        raw = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(raw)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0) or 0)) or b"{}")
        if self.path.startswith("/logs/v1/singles"):
            n = HITS["cx"] = HITS.get("cx", 0) + 1
            limit = int(self.path.rsplit("/", 1)[1]) if "/failafter/" in self.path else None
            if limit is not None and n > limit:
                log("CX request %d -> 400" % n)
                return self.reply(400, {"error": "mock failure"})
            log("CX request %d -> 200 entries=%d ts=%s ids=%s" % (n, len(body), body[0].get("timestamp"),
                ",".join(sorted({json.loads(e["text"])["dora"]["backfill_id"] for e in body}))))
            return self.reply(200, {})
        if self.path != "/api/v2/dora/deployments":
            return self.reply(404, {"errors": ["not found"]})
        if not self.headers.get("DD-API-KEY") or not self.headers.get("DD-APPLICATION-KEY"):
            return self.reply(403, {"errors": ["Forbidden"]})
        a = body.get("data", {}).get("attributes", {})
        if body.get("data", {}).get("type") != "dora_deployments_list_request":
            return self.reply(400, {"errors": ["bad type"]})
        limit = int(a.get("limit", 10))
        if limit > 1000:
            return self.reply(400, {"errors": ["limit above 1000"]})
        fin = lambda e: e["attributes"].get("finished_at") or e["attributes"]["started_at"]
        norm = lambda t: t[:19] + "Z"          # the fixture mixes fractional seconds and +00:00
        rows = [e for e in EVENTS if (not a.get("from") or norm(fin(e)) >= a["from"]) and (not a.get("to") or norm(fin(e)) <= a["to"])]
        sort = a.get("sort", "-finished_at")
        rows.sort(key=lambda e: norm(fin(e)), reverse=sort.startswith("-"))
        log("DD from=%s to=%s limit=%s sort=%s -> %d of %d" % (a.get("from"), a.get("to"), limit, sort, min(limit, len(rows)), len(rows)))
        self.reply(200, {"data": rows[:limit]})

    def do_GET(self):
        n = HITS[self.path] = HITS.get(self.path, 0) + 1
        ok = {"mock": True, "path": self.path, "attempt": n}
        code, headers = 200, {}
        if "/rl/secondary/" in self.path and n == 1:
            code, headers = 403, {"Retry-After": "2"}
        elif "/rl/primary/" in self.path and n == 1:
            code, headers = 403, {"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": str(int(time.time()) + 3)}
        elif "/rl/tooMany/" in self.path and n <= 2:
            code, headers = 429, {"Retry-After": "1"}
        elif "/rl/server/" in self.path and n == 1:
            code = 502
        elif "/rl/missing/" in self.path:
            code = 404
        log("GH %s attempt=%d -> %d" % (self.path, n, code))
        self.reply(code, ok if code == 200 else {"message": "API rate limit exceeded" if code in (403, 429) else "error"}, headers)

HTTPServer(("127.0.0.1", PORT), H).serve_forever()
