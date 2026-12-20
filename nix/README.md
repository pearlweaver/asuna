# nix/

Perla's home-manager deployment. `flake.nix` at the repo root exposes
`perla.nix` as `homeManagerModules.default`; `~/nixos-config` imports it.

| File | What it is |
|---|---|
| `perla.nix` | The home-manager module: every `home.file` entry, the systemd units, the sops secret declarations, and the OpenCode configs. |
| `perla-config.nix` | Option defaults and the settings that reach the daemon as `PERLA_*` environment variables. |
| `opencode-t2-config.nix` | Pure builder for Tier 2's `opencode-t2.json`. |

## Deployed-path map

Every deployed path is a contract: the systemd units' `ExecStart`, the
daemon's own HTML path, and OpenCode's `instructions` entries hardcode these
locations. Each is owned by exactly one `home.file` entry in `perla.nix`:

| Deployed path | `home.file` entry | Source |
|---|---|---|
| `~/.local/bin/perla-companion` | `".local/bin/perla-companion"` | `daemon/perla-companion.py` (the launcher) |
| `~/.local/lib/perla/perla_companion/` | `".local/lib/perla/perla_companion"` (`recursive = true`) | `daemon/perla_companion/` (the package) |
| `~/.local/bin/perla-textify.py` | `".local/bin/perla-textify.py"` | `tools/perla-textify.py` |
| `~/.local/bin/perla` | `".local/bin/perla"` | `client/perla.sh` |
| `~/.local/bin/perla-t1-server` | `".local/bin/perla-t1-server"` | inline script |
| `~/.local/bin/perla-t2-server` | `".local/bin/perla-t2-server"` | inline script |
| `~/.local/bin/perla-reminder-check` | `".local/bin/perla-reminder-check"` | `tools/perla-reminder-check.py` |
| `~/.local/bin/perla-wakeword-listener` | `".local/bin/perla-wakeword-listener"` | inline script |
| `~/.local/bin/perla-obsidian-mcp` | `".local/bin/perla-obsidian-mcp"` | inline script |
| `~/.local/bin/perla-view-screen-mcp` | `".local/bin/perla-view-screen-mcp"` | inline wrapper |
| `~/.local/bin/perla-view-screen-mcp-impl.py` | `".local/bin/perla-view-screen-mcp-impl.py"` | `mcp/perla-view-screen-mcp.py` |
| `~/.local/bin/perla-file-mcp` | `".local/bin/perla-file-mcp"` | inline wrapper |
| `~/.local/bin/perla-file-mcp-impl.py` | `".local/bin/perla-file-mcp-impl.py"` | `mcp/perla-file-mcp.py` |
| `~/.local/bin/perla-reminders-mcp` | `".local/bin/perla-reminders-mcp"` | inline wrapper |
| `~/.local/bin/perla-reminders-mcp-impl.py` | `".local/bin/perla-reminders-mcp-impl.py"` | `mcp/perla-reminders-mcp.py` |
| `~/.local/bin/perla-system-action-mcp` | `".local/bin/perla-system-action-mcp"` | inline wrapper |
| `~/.local/bin/perla-system-action-mcp-impl.py` | `".local/bin/perla-system-action-mcp-impl.py"` | `mcp/perla-system-action-mcp.py` |
| `~/.config/perla/persona.md` | `".config/perla/persona.md"` | `prompts/persona.md` |
| `~/.config/perla/AGENTS.md` | `".config/perla/AGENTS.md"` | `prompts/tier1-instructions.md` |
| `~/.config/perla/tier2-instructions.md` | `".config/perla/tier2-instructions.md"` | inline text |
| `~/.config/perla/perla.env` | `".config/perla/perla.env"` | generated from `perla-config.nix` |
| `~/.config/perla/perla-companion.html` | `".config/perla/perla-companion.html"` | assembled from the `ui/` sources |
| `~/.config/perla/profile.jpg` | `".config/perla/profile.jpg"` | `ui/profile.jpg` |

The daemon has two entries on purpose: `perla-companion.service` runs the
extensionless launcher at `~/.local/bin/perla-companion`, and the launcher puts
`~/.local/lib/perla` on `sys.path` itself, so the package lives there rather
than in site-packages. The unit sets `PYTHONDONTWRITEBYTECODE=1` because the
package is a read-only Nix store link.

Not `home.file`:

- `~/.config/opencode/agent/perla.md` (`xdg.configFile`, source
  `prompts/perla-agent.md`), plus `opencode-t1.json` and `opencode-t2.json`
  (both `xdg.configFile`, generated text).
- `~/.config/perla/secrets/{obsidian-api-key,remote-token,elevate-token,local-token}`
  are sops secrets (mode `0400`), declared under `sops`, not `home.file`.
