"""
asuna_mcp_kit - the plugin API every Asuna MCP server shares.

A new MCP-style tool is ONE file that imports this kit:

    from asuna_mcp_kit import asuna_server, daemon_post

    mcp = asuna_server("asuna-clock")

    @mcp.tool()
    def what_time() -> str:
        \"\"\"Tell the user the current local time.\"\"\"
        return daemon_post("/api/quick-action", {"action": "time"}) ...

The kit owns the two things every server used to copy:

- the daemon address and the bearer token (the local secret, read once),
  with `daemon_request` / `daemon_get` / `daemon_post` never raising -
  a tool returns the error text to the model instead of crashing the
  server;
- the FastMCP construction (`asuna_server`), imported lazily so this
  file itself imports without the `mcp` package (which the deployed venv
  provides, not the daemon's interpreter) and can be unit tested.

Adding a tool to the deployment is described in mcp/README.md.
"""

import json
import os
import urllib.error
import urllib.request

DEFAULT_PORT = "8443"

#: Where the daemon's device-local secret lives (see nix/asuna.nix).
LOCAL_TOKEN_FILE = os.path.expanduser("~/.config/asuna/secrets/local-token")

#: The token used when no secret is deployed: the daemon treats a request
#: from 127.0.0.1 as local anyway, and a missing file must not crash a tool.
FALLBACK_TOKEN = "local-only-no-remote-exposure"


def daemon_base_url():
    """The companion daemon's origin, from the port the Nix config passes."""
    port = os.environ.get("ASUNA_COMPANION_PORT", DEFAULT_PORT)
    return f"http://127.0.0.1:{port}"


def local_token():
    """The bearer token for daemon calls: the deployed local secret."""
    try:
        with open(LOCAL_TOKEN_FILE) as f:
            return f.read().strip()
    except OSError:
        return FALLBACK_TOKEN


def daemon_request(path, payload=None, method=None, timeout=15):
    """One authenticated call to the daemon. Never raises.

    Returns the decoded JSON object on success, or ``{"ok": False,
    "error": "<why>"}`` when the service is unreachable or answers junk -
    exactly the shape a tool can hand back to the model as its result.
    """
    data = None
    headers = {"Authorization": f"Bearer {local_token()}"}
    if payload is not None:
        data = json.dumps(payload).encode()
        headers["Content-Type"] = "application/json"
    request = urllib.request.Request(
        daemon_base_url() + path,
        data=data,
        method=method or ("POST" if data is not None else "GET"),
        headers=headers,
    )
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            body = response.read()
        decoded = json.loads(body or b"{}")
        return decoded if isinstance(decoded, dict) else {"ok": False, "error": "unexpected response"}
    except urllib.error.HTTPError as e:
        try:
            detail = json.loads(e.read() or b"{}")
        except ValueError:
            detail = {}
        return {"ok": False, "error": detail.get("error") or f"HTTP {e.code}"}
    except urllib.error.URLError as e:
        return {"ok": False, "error": f"couldn't reach Asuna: {e.reason}"}
    except Exception as e:  # a tool must answer, never take the server down
        return {"ok": False, "error": f"something went wrong: {e}"}


def daemon_get(path, timeout=15):
    """GET [path] from the daemon (see daemon_request)."""
    return daemon_request(path, method="GET", timeout=timeout)


def daemon_post(path, payload=None, timeout=15):
    """POST [payload] to [path] (see daemon_request)."""
    return daemon_request(path, payload if payload is not None else {}, timeout=timeout)


def asuna_server(name):
    """A FastMCP server named [name].

    The import is lazy: the `mcp` package exists only in the deployed venv,
    so the rest of this kit stays importable (and testable) without it.
    """
    from mcp.server.fastmcp import FastMCP

    return FastMCP(name)
