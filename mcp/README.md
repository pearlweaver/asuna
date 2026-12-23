# Asuna MCP servers

The local MCP tools Asuna's OpenCode sessions can call. Each one is a small
FastMCP server proxying an authenticated daemon route - the logic lives in
the daemon, the server only shapes the tool call.

| Server | Tools | Daemon route |
|---|---|---|
| `asuna-view-screen-mcp.py` | `view_screen` | `POST /api/internal/screenshot` |
| `asuna-file-mcp.py` | file listing/sending | `/api/internal/list-files`, `/api/internal/send-file` |
| `asuna-reminders-mcp.py` | `create_reminder`, `list_reminders`, `cancel_reminder` | `GET/POST /api/reminders` |
| `asuna-system-action-mcp.py` | allowlisted system actions | `POST /api/internal/system-action` |
| `asuna_mcp_kit.py` | (the shared plugin API) | - |

## Adding a new tool

The kit (`asuna_mcp_kit.py`) is the plugin API: it owns the daemon address,
the bearer token and the never-raising request helper, so a new server is
one file that only writes its tool:

```python
from asuna_mcp_kit import asuna_server, daemon_post

mcp = asuna_server("asuna-clock")

@mcp.tool()
def what_time() -> str:
    """Tell the user the current local time."""
    body = daemon_post("/api/quick-action", {"action": "time"})
    return body.get("error") or body.get("text", "No answer")
```

Then, in `nix/asuna.nix`:

1. Deploy the server next to the existing impl files:
   `home.file.".local/bin/asuna-clock-mcp-impl.py".source = ../mcp/asuna-clock-mcp.py;`
2. Add its wrapper (the same venv pattern as the other servers: a private
   venv with `mcp<2`, then `exec` the impl with it).
3. Register it in BOTH tier configs' `mcp` attrsets (`clock = { type =
   "local"; command = [ ".../asuna-clock-mcp" ]; environment = {
   ASUNA_COMPANION_PORT = "8443"; }; }`).
4. The daemon side is a normal authenticated route, tested with
   `tests/test_api_routes.sh` (which fails until every new route has an
   expectation).

The kit is deployed to `~/.local/bin/asuna_mcp_kit.py`, the same directory
the wrappers run from, so `from asuna_mcp_kit import ...` just works.
