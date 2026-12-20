# Builder for the OpenCode Tier 2 config (full mode).
#
# Tier 2 is Perla's unrestricted tier: the primary agent is the stock
# opencode one (superpowers plugin included, NO blanket permission denies —
# it can ask to edit/bash/etc., "full mode"). What the tier-2 config FIXES
# is tool access: it enables the same local Perla MCP servers Tier 1 has
# (obsidian, view-screen, reminders, system-action), which a hand-managed
# ~/.config/opencode/opencode.json couldn't be trusted to keep in sync.
#
# NOTE: `model` is nominal — the daemon (daemon/perla_companion/) forces the
# model per request (model_part), so opencode's default here is only what
# `opencode serve` advertises.
#
# Kept as a pure function (no pkgs/lib) so a throwaway test can evaluate it
# with a stub homeDirectory and assert the resulting JSON.
#
# filesDir has a default because the File handling text moved to perla.nix
# (tier2-instructions.md) when `instructions` below became path-based; old
# callers/tests may still pass it.
{ homeDirectory, model, filesDir ? null }:
builtins.toJSON {
  "$schema" = "https://opencode.ai/config.json";

  model = model;
  small_model = model;

  # Full mode: superpowers workflow skills are available here (unlike Tier 1).
  plugin = [ "superpowers@git+https://github.com/obra/superpowers.git" ];

  # Tier 2 previously had NO system prompt at all — Perla's identity was only
  # ever a paste into the first user message, so it was the tier most exposed
  # to losing her voice as a conversation grew. Both halves are now installed
  # as files by perla.nix and listed here by PATH, re-sent on every request:
  #   1. the shared persona (identity/personality), and
  #   2. the Full Mode file-handling rules (tier2-instructions.md).
  #
  # These MUST be paths: OpenCode resolves each `instructions` entry as a
  # file path, glob, or URL, and silently skips one that matches nothing.
  # Inline text (the old builtins.readFile form) loads nothing at all.
  instructions = [
    "${homeDirectory}/.config/perla/persona.md"
    "${homeDirectory}/.config/perla/tier2-instructions.md"
  ];

  provider = {
    ollama = {
      npm = "@ai-sdk/openai-compatible";
      name = "Ollama (local)";
      options = {
        baseURL = "http://localhost:11434/v1";
      };
      models = {
        "dolphin-phi" = {
          name = "Dolphin Phi 2.7B";
        };
      };
    };
  };

  mcp = {
    obsidian = {
      type = "local";
      command = [ "${homeDirectory}/.local/bin/perla-obsidian-mcp" ];
      environment = {
      # OpenCode's McpLocalConfig type spells this `environment`; a bare
      # `env` is the lsp key and is silently ignored here, so the
      # server falls back to its own defaults.
        OBSIDIAN_BASE_URL = "https://127.0.0.1:27124";
        OBSIDIAN_VERIFY_SSL = "false";
      };
    };
    view-screen = {
      type = "local";
      command = [ "${homeDirectory}/.local/bin/perla-view-screen-mcp" ];
      environment = {
      # OpenCode's McpLocalConfig type spells this `environment`; a bare
      # `env` is the lsp key and is silently ignored here, so the
      # server falls back to its own defaults.
        PERLA_COMPANION_PORT = "8443";
      };
    };
    file = {
      type = "local";
      command = [ "${homeDirectory}/.local/bin/perla-file-mcp" ];
      environment = {
      # OpenCode's McpLocalConfig type spells this `environment`; a bare
      # `env` is the lsp key and is silently ignored here, so the
      # server falls back to its own defaults.
        PERLA_COMPANION_PORT = "8443";
        PERLA_TIER = "2";
      };
    };
    reminders = {
      type = "local";
      command = [ "${homeDirectory}/.local/bin/perla-reminders-mcp" ];
      environment = {
      # OpenCode's McpLocalConfig type spells this `environment`; a bare
      # `env` is the lsp key and is silently ignored here, so the
      # server falls back to its own defaults.
        PERLA_COMPANION_PORT = "8443";
      };
    };
    system-action = {
      type = "local";
      command = [ "${homeDirectory}/.local/bin/perla-system-action-mcp" ];
      environment = {
      # OpenCode's McpLocalConfig type spells this `environment`; a bare
      # `env` is the lsp key and is silently ignored here, so the
      # server falls back to its own defaults.
        PERLA_COMPANION_PORT = "8443";
      };
    };
  };

  lsp = {
    gdscript = {
      command = [ "${homeDirectory}/.npm-global/bin/godot-lsp-stdio-bridge" ];
      extensions = [ ".gd" ".gdshader" ];
    };
  };
}