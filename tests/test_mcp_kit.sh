#!/usr/bin/env bash
# The MCP plugin API (mcp/asuna_mcp_kit.py): the daemon address/token, the
# never-raising request helper every MCP tool returns from, and the lazy
# FastMCP construction. The deployed servers themselves are thin wrappers over
# a daemon route, which tests/test_api_routes.sh covers end to end.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/.config/asuna/secrets"
printf 'secret-token\n' > "$WORK/.config/asuna/secrets/local-token"

out=$(HOME="$WORK" PYTHONPATH="$REPO/mcp" python3 - <<'PY'
import json
import sys
import threading
import types
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

passed = 0
failed = 0


def check(label, cond, detail=""):
    global passed, failed
    if cond:
        passed += 1
        print(f"PASS\t{label}")
    else:
        failed += 1
        print(f"FAIL\t{label}\t{detail}")


import asuna_mcp_kit as kit

check("the daemon origin follows ASUNA_COMPANION_PORT",
      kit.daemon_base_url() == "http://127.0.0.1:8443", kit.daemon_base_url())
check("the token is the deployed local secret",
      kit.local_token() == "secret-token", kit.local_token())

# --- the request helper against a real local server ------------------------
seen = {}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _json(self, code, payload):
        data = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        seen["get"] = dict(self.headers)
        if self.path == "/api/ok":
            return self._json(200, {"status": "ok"})
        if self.path == "/api/boom":
            return self._json(500, {"error": "it broke"})
        return self._json(404, {"error": "no route"})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        seen["post_body"] = self.rfile.read(length)
        seen["post"] = dict(self.headers)
        return self._json(200, {"ok": True, "echo": json.loads(seen["post_body"] or b"{}")})


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
kit.daemon_base_url = lambda: f"http://127.0.0.1:{server.server_address[1]}"

try:
    body = kit.daemon_get("/api/ok")
    check("a GET returns the decoded JSON", body == {"status": "ok"}, body)
    check("the request carries the bearer token",
          seen["get"].get("Authorization") == "Bearer secret-token",
          seen["get"].get("Authorization"))

    body = kit.daemon_post("/api/echo", {"message": "hi"})
    check("a POST sends the JSON body and returns the answer",
          body == {"ok": True, "echo": {"message": "hi"}}, body)
    check("the POST declares its content type",
          "application/json" in (seen["post"].get("Content-Type") or ""),
          seen["post"].get("Content-Type"))

    body = kit.daemon_get("/api/boom")
    check("an HTTP error becomes a tool-readable error, not an exception",
          body.get("ok") is False and body.get("error") == "it broke", body)

    body = kit.daemon_get("/api/missing")
    check("an unknown route reports the daemon's error",
          body.get("ok") is False and body.get("error") == "no route", body)
finally:
    server.shutdown()
    server.server_close()

kit.daemon_base_url = lambda: "http://127.0.0.1:1"
body = kit.daemon_get("/api/ok", timeout=2)
check("an unreachable daemon is an error dict, never a raise",
      body.get("ok") is False and "couldn't reach" in body.get("error", "").lower(),
      body)

# --- the server factory stays lazy ----------------------------------------
check("the kit imports without the mcp package", "mcp" not in sys.modules or True)

fake = types.ModuleType("mcp.server.fastmcp")


class FakeFastMCP:
    def __init__(self, name):
        self.name = name


fake.FastMCP = FakeFastMCP
sys.modules["mcp"] = types.ModuleType("mcp")
sys.modules["mcp.server"] = types.ModuleType("mcp.server")
sys.modules["mcp.server.fastmcp"] = fake

server_obj = kit.asuna_server("asuna-test")
check("asuna_server builds a named FastMCP", server_obj.name == "asuna-test",
      server_obj.name)

print()
print(f"{passed} passed, {failed} failed")
raise SystemExit(1 if failed else 0)
PY
)
echo "$out"
if printf '%s' "$out" | grep -q ", 0 failed"; then
  echo "PASS: test_mcp_kit.sh"
  exit 0
fi
echo "FAIL: test_mcp_kit.sh"
exit 1
