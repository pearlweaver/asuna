# nix/

Asuna's home-manager deployment. `flake.nix` at the repo root exposes
`asuna.nix` as `homeManagerModules.default`; `~/nixos-config` imports it.

| File | What it is |
|---|---|
| `asuna.nix` | The home-manager module: every `home.file` entry, the systemd units, the sops secret declarations, and the OpenCode configs. |
| `asuna-config.nix` | Option defaults and the settings that reach the daemon as `ASUNA_*` environment variables. |
| `opencode-t2-config.nix` | Pure builder for Tier 2's `opencode-t2.json`. |

## Deployed-path map

Every deployed path is a contract: the systemd units' `ExecStart`, the
daemon's own HTML path, and OpenCode's `instructions` entries hardcode these
locations. Each is owned by exactly one `home.file` entry in `asuna.nix`:

| Deployed path | `home.file` entry | Source |
|---|---|---|
| `~/.local/bin/asuna-companion` | `".local/bin/asuna-companion"` | `daemon/asuna-companion.py` (the launcher) |
| `~/.local/lib/asuna/asuna_companion/` | `".local/lib/asuna/asuna_companion"` (`recursive = true`) | `daemon/asuna_companion/` (the package) |
| `~/.local/bin/asuna-textify.py` | `".local/bin/asuna-textify.py"` | `tools/asuna-textify.py` |
| `~/.local/bin/asuna` | `".local/bin/asuna"` | `client/asuna.sh` |
| `~/.local/bin/asuna-t1-server` | `".local/bin/asuna-t1-server"` | inline script |
| `~/.local/bin/asuna-t2-server` | `".local/bin/asuna-t2-server"` | inline script |
| `~/.local/bin/asuna-reminder-check` | `".local/bin/asuna-reminder-check"` | `tools/asuna-reminder-check.py` |
| `~/.local/bin/asuna-wakeword-listener` | `".local/bin/asuna-wakeword-listener"` | inline script |
| `~/.local/bin/asuna-obsidian-mcp` | `".local/bin/asuna-obsidian-mcp"` | inline script |
| `~/.local/bin/asuna-view-screen-mcp` | `".local/bin/asuna-view-screen-mcp"` | inline wrapper |
| `~/.local/bin/asuna-view-screen-mcp-impl.py` | `".local/bin/asuna-view-screen-mcp-impl.py"` | `mcp/asuna-view-screen-mcp.py` |
| `~/.local/bin/asuna-file-mcp` | `".local/bin/asuna-file-mcp"` | inline wrapper |
| `~/.local/bin/asuna-file-mcp-impl.py` | `".local/bin/asuna-file-mcp-impl.py"` | `mcp/asuna-file-mcp.py` |
| `~/.local/bin/asuna-reminders-mcp` | `".local/bin/asuna-reminders-mcp"` | inline wrapper |
| `~/.local/bin/asuna-reminders-mcp-impl.py` | `".local/bin/asuna-reminders-mcp-impl.py"` | `mcp/asuna-reminders-mcp.py` |
| `~/.local/bin/asuna-system-action-mcp` | `".local/bin/asuna-system-action-mcp"` | inline wrapper |
| `~/.local/bin/asuna-system-action-mcp-impl.py` | `".local/bin/asuna-system-action-mcp-impl.py"` | `mcp/asuna-system-action-mcp.py` |
| `~/.config/asuna/persona.md` | `".config/asuna/persona.md"` | `prompts/persona.md` |
| `~/.config/asuna/AGENTS.md` | `".config/asuna/AGENTS.md"` | `prompts/tier1-instructions.md` |
| `~/.config/asuna/tier2-instructions.md` | `".config/asuna/tier2-instructions.md"` | inline text |
| `~/.config/asuna/asuna.env` | `".config/asuna/asuna.env"` | generated from `asuna-config.nix` |
| `~/.config/asuna/asuna-companion.html` | `".config/asuna/asuna-companion.html"` | assembled from the `ui/` sources |
| `~/.config/asuna/asuna.jpg` | `".config/asuna/asuna.jpg"` | `ui/asuna.jpg` |
| `~/.config/asuna/avatar/index.html` | `".config/asuna/avatar/index.html"` | `ui/avatar/index.html` |
| `~/.config/asuna/avatar/avatar.js` | `".config/asuna/avatar/avatar.js"` | `ui/avatar/dist/avatar.js` (esbuild output) |
| `~/.config/asuna/avatar/avatar.css` | `".config/asuna/avatar/avatar.css"` | `ui/avatar/src/style.css` |
| `~/.config/asuna/avatar/asuna.vrm` | `".config/asuna/avatar/asuna.vrm"` | `asuna_yuuki.vrm` |
| `~/.local/bin/asuna-rvc-server` | `".local/bin/asuna-rvc-server"` | `tools/asuna-rvc-server.py` |
| `~/.local/lib/asuna/asuna_rvc/` | `".local/lib/asuna/asuna_rvc"` (`recursive = true`) | `tools/asuna_rvc/` (the RVC conversion package) |

The daemon has two entries on purpose: `asuna-companion.service` runs the
extensionless launcher at `~/.local/bin/asuna-companion`, and the launcher puts
`~/.local/lib/asuna` on `sys.path` itself, so the package lives there rather
than in site-packages. The unit sets `PYTHONDONTWRITEBYTECODE=1` because the
package is a read-only Nix store link.

Not `home.file`:

- `asuna-rvc.service`: the systemd user unit defined in `asuna.nix` that runs
  `~/.local/bin/asuna-rvc-server` with `~/.local/lib/asuna` on its
  `PYTHONPATH` (the companion `Wants` it, so a dead RVC service degrades to
  piper audio instead of stopping the assistant).
- `~/.config/opencode/agent/asuna.md` (`xdg.configFile`, source
  `prompts/asuna-agent.md`), plus `opencode-t1.json` and `opencode-t2.json`
  (both `xdg.configFile`, generated text).
- `~/.config/asuna/secrets/{obsidian-api-key,remote-token,elevate-token,local-token}`
  are sops secrets (mode `0400`), declared under `sops`, not `home.file`.
