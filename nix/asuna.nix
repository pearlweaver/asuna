# Asuna's home-manager deployment module.
#
# This repo owns the app, but not the machine's secrets: the sops-encrypted
# YAML files stay in nixos-config/secrets, and this module only receives their
# directory, e.g.
#   (import "${inputs.asuna}/nix/asuna.nix" { asunaSecretsDir = ../secrets; })
# The module is a curried function for that reason: the outer call supplies
# asunaSecretsDir, the inner one is the actual home-manager module.
{ asunaSecretsDir }:
{ config, pkgs, lib, ... }:
let
  cfg = (import ./asuna-config.nix {
    homeDirectory = config.home.homeDirectory;
  }).asuna;

  # === Companion UI assembly ===
  #
  # asuna-companion.html is the markup; the CSS and JS live in their own files
  # and are spliced in here at build time. The daemon serves ONE file at "/",
  # so the browser still gets a single document and the daemon is unchanged.
  #
  # The markers are written as a CSS comment and a JS line comment so the
  # standalone .html source stays syntactically plausible. Each must appear
  # EXACTLY once: builtins.replaceStrings replaces every occurrence, and
  # tests/test_html_build.sh enforces the count.
  #
  # readFile, NOT an inline ''...'' string: the JS contains ~96 ${ template
  # literals, which a Nix string literal would try to interpolate. readFile
  # splices an already-evaluated value, which Nix never rescans.
  #
  # Do not strip/trim the two bodies and do not append a newline to them.
  # The CSS begins with four significant spaces and the JS with a blank
  # line, and a trailing newline would become a blank line before each
  # closing tag. Either silently breaks byte-identity with the pre-split
  # page while still rendering fine — which is why the test checks it.
  #
  # All three sources must be committed. readFile on an untracked path inside
  # a git flake is a hard evaluation error, not a warning, so the flake does
  # not build at all. `git commit -am` will not stage the two new part files
  # and lands a commit whose asuna.nix references files absent from the tree.
  # git add them by name.
  companionHtml = builtins.replaceStrings
    [ "/* @@ASUNA_CSS@@ */" "// @@ASUNA_JS@@" ]
    [ (builtins.readFile ../ui/asuna-companion.css)
      (builtins.readFile ../ui/asuna-companion.js) ]
    (builtins.readFile ../ui/asuna-companion.html);

  # === Warm TTS environment ===
  #
  # piper-tts is a buildPythonApplication that nixpkgs keeps OUT of
  # python3Packages, so python3.withPackages cannot be used and its own
  # .piper-wrapped script hardcodes an 88-entry addsitedir list that
  # propagatedBuildInputs alone does not reproduce (16 direct entries, 89
  # effective). The two lists are NOT nested — diffed against the real store
  # paths, the CLOSURE is the side that carries the -dev variants: this
  # recursion yields torch-2.13.0-dev, grpcio-1.83.1-dev and python3-3.14.7,
  # while the wrapper carries the PLAIN torch-2.13.0 and grpcio-1.83.1 and has
  # no -dev entry at all (python3-3.14.7 appears there only on the shebang
  # line). So 89 = 88 - 2 plain + 3 closure-only: a 2-for-2 substitution plus
  # one. Merging the RECURSIVE closure with buildEnv yields a single
  # site-packages containing piper, onnxruntime, flask and numpy — verified by
  # running piper.http_server against it. See spec section 5.2.
  #
  # The recursion is deliberate rather than `lib.flatten (map ...)` at depth 1:
  # piper's direct inputs include onnxruntime and flask, but those in turn pull
  # numpy, werkzeug, protobuf and so on, and piper.http_server imports them at
  # module scope. Depth 1 builds an env that ImportErrors on the first missing
  # transitive, which is a runtime failure, not a build one — the exact failure
  # mode the import check further down exists to prevent.
  piperClosure = p: [ p ] ++ lib.concatMap piperClosure (p.propagatedBuildInputs or [ ]);

  # The site-packages directory is named after the interpreter, so the unit's
  # PYTHONPATH must be named the same way. Deriving it here — rather than
  # writing "python3.14" into the ExecStart string — is what makes a future
  # nixpkgs bump to python 3.15 a no-op instead of a ModuleNotFoundError
  # crash-loop behind a green test suite.
  #
  # Is pkgs.python3 the RIGHT python to derive from, or must it come from
  # piper-tts itself? Answer: pkgs.python3 is correct today, and this is not
  # luck — piper-tts is built by the same pkgs set's buildPythonApplication, so
  # the interpreter we exec and the interpreter its packages were built against
  # are the same one. piper-tts exposes no `python`/`pythonPath` attribute in
  # this nixpkgs (checked: only pythonImportsCheck / overridePythonAttrs /
  # dontWrapPythonPrograms), so there is no attr to read it from anyway.
  # If someone ever overrides piper-tts to a pinned older python, this
  # derivation starts lying — which is precisely what the import check below
  # turns from a silent restart loop into a build failure.
  asunaTtsSite = "python${lib.versions.majorMinor pkgs.python3.version}";

  # Dropped from the closure because piper.http_server never imports them.
  # Traced from the actual source, not guessed: `python -m piper.http_server`
  # pulls flask (http_server) + numpy and onnxruntime (voice) + piper's own
  # modules. Everything below is either the training stack (piper ships a
  # `train` subpackage), a language-specific phonemizer for a voice we do not
  # use, or a CLI-argument library used only by the training entrypoints.
  #
  # This narrows the MERGED site-packages — the thing PYTHONPATH actually points
  # at — from 190 entries to 166, and removes the shadowing risk of torch and
  # librosa sitting on the same sys.path as onnxruntime.
  #
  # It does NOT shrink the store closure. Traced: piper-tts's own runtime
  # references already reach torch-2.13.0, so torch stays a download however
  # this list is filtered (275 paths / ~50 GiB before and after). The value
  # here is a correct PYTHONPATH, not a smaller closure.
  #
  # THIS LIST IS VOICE-SPECIFIC. It is sized for cfg.voice_model =
  # en_US-libritts_r-medium, whose phonemizer path is espeak and whose
  # phonemize_japanese.py / phonemize_chinese.py are never reached. Switching
  # cfg.voice_model to a Japanese or Chinese voice needs these back:
  #   * phonemize_japanese.py imports pyopenjtalk (function-local) and
  #     g2pw_onnx.py imports transformers — and transformers is NOT in this
  #     closure at all, so such a voice fails at synthesis time.
  #   * phonemize_chinese.py has its own dependency set.
  # Those imports are function-local, so the build-time import check further
  # down does NOT catch them — `import piper.http_server` succeeds with the
  # list exactly as it is today, and only a real /synthesize with the new
  # voice would fail. Re-widen the list and re-run the live check before
  # changing cfg.voice_model. Verified working for the configured voice.
  #
  # What the import check DOES guarantee, precisely: this is a name-membership
  # filter, so a name here that matches nothing in the closure excludes nothing
  # and the build still passes. A stale entry is therefore silent. The check
  # catches the opposite failure — over-narrowing (piper needs something we
  # removed) and a python-version split — and nothing else.
  asunaTtsExcluded = [
    "torch"
    "lightning"
    "pytorch-lightning"
    "torchmetrics"
    "tensorboard"
    "tensorboardx"
    "pysilero-vad"
    "librosa"
    "pyopenjtalk-plus"
    "jsonargparse"
    "docstring-parser"
    "typeshed-client"
  ];

  asunaTtsEnvRaw = pkgs.buildEnv {
    name = "asuna-tts-env";
    paths = lib.filter
      (p: !(builtins.elem (lib.getName p) asunaTtsExcluded))
      (lib.unique (piperClosure pkgs.piper-tts));
  };

  # The exclusion list above is a hand-maintained allow/deny boundary, and a
  # denylist in an allowlist-shaped system is exactly the shape this repo
  # rejects elsewhere. So close the loop at BUILD time: actually import the
  # module we are going to run, with the PYTHONPATH the unit will use. If a
  # nixpkgs bump makes piper want a package we excluded — or moves python and
  # splits the site-packages path — this fails loudly at `rebuild-home`, not
  # silently as an asuna-tts restart loop with a green test suite.
  asunaTtsEnv = pkgs.runCommand "asuna-tts-env" { } ''
    site="${asunaTtsEnvRaw}/lib/${asunaTtsSite}/site-packages"
    if [ ! -d "$site" ]; then
      echo "asuna-tts: no site-packages at $site" >&2
      echo "  (derived python version: ${asunaTtsSite})" >&2
      ls -1 "${asunaTtsEnvRaw}/lib" >&2 || true
      exit 1
    fi
    PYTHONPATH="$site" ${pkgs.python3}/bin/python3 -c 'import piper.http_server' \
      || { echo "asuna-tts: piper.http_server is not importable from the merged env" >&2; exit 1; }
    cp -r ${asunaTtsEnvRaw}/. $out
  '';

  # Not a NixOS port collision risk — this is a home-manager user unit bound
  # to loopback, and the daemon's own port is 8443.
  asunaTtsPort = 5066;

  # RVC conversion is the second warm stage: piper speaks (5066), this turns
  # the WAV into Asuna's voice (5067). Loopback only, like the TTS unit.
  asunaRvcPort = 5067;

  # The Python 3.11 environment for the RVC inference service. Every package
  # here was checked present in nixpkgs for python311: torch, faiss,
  # transformers, librosa, soundfile, numpy, pyworld, torchcrepe,
  # praat-parselmouth, av, ffmpeg-python, scipy. nixpkgs owns the versions.
  #
  # python311, not the daemon's python3: torch/faiss wheels here are built
  # for 3.11, and the service speaks HTTP to the daemon - it never imports
  # daemon code, so the two interpreters do not have to match.
  # torch's propagated fsspec pulls sphinx through nativeBuildInputs, and
  # nixpkgs marks sphinx unsupported on python 3.11, which aborts evaluation.
  # A local nixpkgs instance with that one problem downgraded to a warning
  # keeps every other package check strict. Same nixpkgs revision (pkgs.path).
  asunaRvcPkgs = import pkgs.path {
    overlays = pkgs.overlays ++ [
      # sniffio's tests import curio, which its checkInputs do not provide;
      # upstream's skip only covers python >= 3.12, so the build fails on
      # 3.11. Tests off, package itself intact.
      (final: prev: {
        python311 = prev.python311.override {
          packageOverrides = pf: pp: {
            sniffio = pp.sniffio.overridePythonAttrs (o: { doCheck = false; });
          };
        };
      })
    ];
    localSystem = pkgs.system;
    config = pkgs.config // {
      problems.handlers = (pkgs.config.problems.handlers or { }) // {
        sphinx.unsupportedPython = "warn";
      };
    };
  };
  asunaRvcPython = asunaRvcPkgs.python311.withPackages (ps: [
    ps.torch
    ps.faiss
    ps.transformers
    ps.librosa
    ps.soundfile
    ps.numpy
    ps.pyworld
    ps.torchcrepe
    ps.praat-parselmouth
    ps.av
    ps.ffmpeg-python
    ps.scipy
  ]);

  # Named after the interpreter, like asunaTtsSite above, so a nixpkgs bump
  # to python 3.12 does not leave a stale "python3.11" in PYTHONPATH.
  asunaRvcSite = "python${lib.versions.majorMinor asunaRvcPkgs.python311.version}";
in {
  home.sessionPath = [ "${config.home.homeDirectory}/.local/bin" ];

  home.packages = with pkgs; [
    whisper-cpp
    piper-tts
    fuzzel
    wyoming-openwakeword
    # asuna-companion is invoked via its #!/usr/bin/env python3 shebang,
    # so the `python3` that resolves on PATH at runtime is what actually
    # matters — a bare `python3` package here would leave asuna-textify's
    # imports (pdf2image, docx, pptx, openpyxl) unresolvable even though
    # they're declared as project dependencies elsewhere. withPackages
    # bakes them into this environment's python3 directly.
    #
    # numpy and aubio-ledfx are here for SekaiPop, not for Asuna: its
    # VisualizerService.qml spawns a bare "python3" to run
    # scripts/cava/sekai_analyzer.py, which imports numpy. They must ride in
    # this env rather than a second one — two python3.withPackages envs on the
    # same home.packages list collide in buildEnv over bin/idle3.*. On the Niri
    # session they are unused; Asuna gains ~40 MB of closure and no behaviour.
    (python3.withPackages (ps: with ps; [
      pdf2image
      python-docx
      python-pptx
      openpyxl
      numpy
      aubio-ledfx
    ]))
    curl
    nodejs
    libnotify
    grim
    # Runtime deps for asuna-textify.py's document conversion:
    #   poppler_utils — pdftoppm/pdftocairo, used by pdf2image to
    #     rasterize PDF pages (and, transitively, PPTX once LibreOffice
    #     has turned it into a PDF).
    #   libreoffice   — headless PPTX -> PDF conversion (python-pptx has
    #     no rendering engine of its own, only XML access). Pulls in a
    #     large closure; swap for libreoffice-still or a slimmed variant
    #     if that's a concern on this machine.
    poppler-utils
    libreoffice
  ];

  # === Wrapper script ===
  home.file.".local/bin/asuna" = {
    force = true;
    source = ../client/asuna.sh;
    executable = true;
  };

  # === Persona prompt ===
  home.file.".config/asuna/persona.md" = {
    force = true;
    source = ../prompts/persona.md;
  };

  # === AGENTS.md for OpenCode Tier 1 ===
  #
  # The SOURCE is tier1-instructions.md, not AGENTS.md: this repo is not the
  # deployed tree, and a root-level AGENTS.md here would be read as *developer*
  # instructions by any coding agent working on Asuna. The content is Asuna's
  # runtime prompt. Of the old deployed path only the AGENTS.md filename
  # stayed; the directory is ~/.config/asuna (it moved from ~/.config/perla
  # with the rebrand).
  home.file.".config/asuna/AGENTS.md" = {
    force = true;
    source = ../prompts/tier1-instructions.md;
  };

  # === Tier 2's Full Mode file-handling rules ===
  #
  # OpenCode's `instructions` config takes PATHS, not text (see the Tier 1
  # config below), so the block that used to be interpolated into
  # opencode-t2-config.nix is installed as a file and referenced from there.
  # files_dir is baked in here because the T2 config builder no longer owns
  # this text.
  home.file.".config/asuna/tier2-instructions.md" = {
    force = true;
    text = ''
      ---

      ## File handling (Full Mode)
      When asked to create a file (a document, script, export, whatever),
      save it under ${cfg.files_dir} by default unless the user names a different
      location. After creating a file the user should receive, call the
      `send_file` tool with its filename so it actually reaches them in the
      chat — writing the file alone does not deliver it.

      When asked to send, share, or deliver a file that already exists
      ("send me X", "can I get that file", "send /path/to/thing.png"), you
      MUST call the `send_file` tool — do not just describe, comment on, or
      answer questions about the file instead of sending it, and do not
      treat the request as answered until the tool has actually run.
      `send_file` never opens or reads the file's contents (this applies to
      every file type, including PDFs and images) — it only copies the raw
      bytes for download, so there is no file type you can't send. Never
      comment on, describe, or guess at a file's contents from its name
      alone; you have not seen them. `send_file` also searches Downloads,
      Documents, and Pictures in addition to ${cfg.files_dir}; if it comes back
      with multiple or no candidates, ask the user which one they meant
      rather than guessing, and if a specific path you tried comes back with
      no matches, say plainly that the path doesn't exist or the name
      doesn't match rather than inventing a different explanation.
    '';
  };

  # === OpenCode agent definition (provides Asuna identity at position 5 — overrides default prompt) ===
  xdg.configFile."opencode/agent/asuna.md" = {
    force = true;
    source = ../prompts/asuna-agent.md;
  };

# === OpenCode Tier 1 config (no superpowers — Obsidian MCP only) ===
      xdg.configFile."opencode/opencode-t1.json" = {
        force = true;
        text = builtins.toJSON {
          "$schema" = "https://opencode.ai/config.json";
          model = cfg.opencode_model;
          # Select the Asuna agent for every Tier 1 turn. Without this,
          # `opencode serve` falls back to its default primary agent
          # (`build`), so nothing under agent.asuna below ever applied.
          default_agent = "asuna";
          # Tier 1 restricts these at BOTH levels: top-level here and again
          # under agent.asuna below. default_agent makes the agent block
          # active, while the top-level block remains the baseline for any
          # agent selected without its own permissions. Keep the two in
          # sync: an agent-level `deny` overrides a top-level `ask` and
          # removes the tool from the request.
          #
          # Before default_agent existed, sessions ran as agent=build and
          # the agent.asuna restricts were dead config — Tier 1 was
          # restricted by instruction alone. Two consequences, both
          # observed live:
          #   1. It would happily write files inside the workspace, straight
          #      through the boundary AGENTS.md draws.
          #   2. Asked to write OUTSIDE the workspace (/tmp, /var/tmp), the
          #      tool sat at status=running forever, because an unanswered
          #      permission request has no UI to prompt in headless serve mode.
          #
          # WHY `bash` IS "ask" AND NOT "deny" — read before changing it.
          #
          # `deny` looks like the obvious safe answer, and it was: it makes
          # the tool error immediately, so the model reports the boundary in
          # ~3s instead of hanging. But it also REMOVES `bash` from the tool
          # list OpenCode sends, and the Zen free tier (every `opencode/*-free`
          # model, which is what `opencode_model` is) rejects any request whose
          # tool list omits `bash` or `read`:
          #
          #     403 FreeTierError: "OpenCode's free tier can only be used
          #     from within OpenCode"
          #
          # That message is a decoy — it names neither the account nor the
          # client nor the permissions, and it is why this file used to carry
          # a comment claiming the 403 "no longer applies". That re-test was a
          # FALSE NEGATIVE, taken while the gateway happened not to be
          # enforcing. The gate is applied intermittently and per-request, so
          # it presents as a flaky 403 rather than a clean failure: this exact
          # session ran ~200 turns cleanly and then started failing. Verified
          # against the live gateway with this config's exact permission set:
          # `bash: "deny"` → 403, `bash: "ask"` → 200.
          #
          # `ask` is the only value that keeps the tool in the list without
          # granting execution. The hang that used to make `ask` unusable is
          # handled on the daemon side instead: an unanswered permission is
          # auto-rejected after `permission_timeout_seconds`, so a refused
          # tool still surfaces in seconds and Tier 1 still never runs shell
          # unattended. The web companion already renders a permission card,
          # so an interactive user can approve within that window.
          permission = {
            edit = "deny";
            bash = "ask";
            webfetch = "deny";
            websearch = "deny";
            task = "deny";
            todowrite = "deny";
            lsp = "deny";
            skill = "deny";
          };
      # Identity and personality are a SYSTEM prompt, not a message. They used
      # to be pasted into the first user turn, which put them at position #1
      # of a conversation that can run to hundreds of messages — models weight
      # recent context and system-level instruction far above something buried
      # mid-history, so Asuna's voice faded the longer a chat went on. A
      # system prompt is re-sent every request and can't drift. Tier 1 then
      # layers its operational rules (AGENTS.md) on top.
      #
      # These entries are PATHS. OpenCode resolves every `instructions` item
      # as a file path, glob, or URL, and silently skips one that matches
      # nothing. Passing the file CONTENTS here (the old builtins.readFile
      # form) meant each 17KB blob was looked up as a path pattern, matched
      # nothing, and loaded no persona at all.
      instructions = [
        cfg.persona_prompt
        "${config.home.homeDirectory}/.config/asuna/AGENTS.md"
      ];
      agent = {
        asuna = {
          description = "${cfg.assistant_name} — personal AI assistant";
          mode = "primary";
          prompt = builtins.readFile ../prompts/asuna-agent.md;
          permission = {
            # "ask", not "deny" — see the free-tier note above. This block is
            # active now that default_agent selects this agent, so a deny
            # here would strip bash from the request and trigger the 403.
            bash = "ask";
            edit = "deny";
            webfetch = "deny";
            task = "deny";
            todowrite = "deny";
            websearch = "deny";
            lsp = "deny";
            skill = "deny";
          };
        };
      };
      provider = {
        ollama = {
          npm = "@ai-sdk/openai-compatible";
          name = "Ollama (local)";
          options = {
            baseURL = "http://localhost:11434/v1";
          };
          models = {
            "${cfg.ollama_model}" = {
              name = "${cfg.assistant_name} (local)";
            };
          };
        };
      };
      mcp = {
        obsidian = {
          type = "local";
          command = [ "${config.home.homeDirectory}/.local/bin/asuna-obsidian-mcp" ];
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
          command = [ "${config.home.homeDirectory}/.local/bin/asuna-view-screen-mcp" ];
          environment = {
          # OpenCode's McpLocalConfig type spells this `environment`; a bare
          # `env` is the lsp key and is silently ignored here, so the
          # server falls back to its own defaults.
            ASUNA_COMPANION_PORT = "8443";
          };
        };
        file = {
          type = "local";
          command = [ "${config.home.homeDirectory}/.local/bin/asuna-file-mcp" ];
          environment = {
          # OpenCode's McpLocalConfig type spells this `environment`; a bare
          # `env` is the lsp key and is silently ignored here, so the
          # server falls back to its own defaults.
            ASUNA_COMPANION_PORT = "8443";
            ASUNA_TIER = "1";
          };
        };
        reminders = {
          type = "local";
          command = [ "${config.home.homeDirectory}/.local/bin/asuna-reminders-mcp" ];
          environment = {
          # OpenCode's McpLocalConfig type spells this `environment`; a bare
          # `env` is the lsp key and is silently ignored here, so the
          # server falls back to its own defaults.
            ASUNA_COMPANION_PORT = "8443";
          };
        };
        system-action = {
          type = "local";
          command = [ "${config.home.homeDirectory}/.local/bin/asuna-system-action-mcp" ];
          environment = {
          # OpenCode's McpLocalConfig type spells this `environment`; a bare
          # `env` is the lsp key and is silently ignored here, so the
          # server falls back to its own defaults.
            ASUNA_COMPANION_PORT = "8443";
          };
        };
      };
    };
  };

  # === OpenCode Tier 2 config (full mode — superpowers + the SAME local
  # Asuna MCP servers as Tier 1: obsidian, view-screen, reminders,
  # system-action). No permission denies: this is the "Full Mode" tier that
  # Tier-1's AGENTS.md points to for file editing, code, and arbitrary
  # commands. Built by the pure opencode-t2-config.nix (testable on its
  # own); served to Tier 2 through its isolated config dir (asuna-t2-server
  # below), so the user's interactive ~/.config/opencode/opencode.json is
  # never touched. ===
  xdg.configFile."opencode/opencode-t2.json" = {
    force = true;
    text = (import ./opencode-t2-config.nix) {
      homeDirectory = config.home.homeDirectory;
      model = cfg.opencode_model;
      filesDir = cfg.files_dir;
    };
  };

  # === Sops: decrypt secrets at rebuild time ===
  sops = {
    defaultSopsFile = asunaSecretsDir + "/perla.yaml";
    age.sshKeyPaths = [ "${config.home.homeDirectory}/.ssh/id_ed25519" ];
    secrets."perla/obsidian_api_key" = {
      path = "${config.home.homeDirectory}/.config/asuna/secrets/obsidian-api-key";
      mode = "0400";
    };
  };

  # === Sops: token secrets (separate encrypted file) ===
  sops.secrets."perla/remote_token" = {
    sopsFile = asunaSecretsDir + "/perla-tokens.yaml";
    path = "${config.home.homeDirectory}/.config/asuna/secrets/remote-token";
    mode = "0400";
  };
  sops.secrets."perla/elevate_token" = {
    sopsFile = asunaSecretsDir + "/perla-tokens.yaml";
    path = "${config.home.homeDirectory}/.config/asuna/secrets/elevate-token";
    mode = "0400";
  };
  # Fixed token so asuna.sh (the local hotkey/voice client) authenticates to
  # asuna-companion as a trusted local caller instead of going through the
  # phone's gate-password flow. Never leaves the machine — only ever sent to
  # 127.0.0.1. Generate with e.g. `openssl rand -hex 32` and add under
  # perla/local_token in secrets/perla-tokens.yaml, same as the entries above.
  sops.secrets."perla/local_token" = {
    sopsFile = asunaSecretsDir + "/perla-tokens.yaml";
    path = "${config.home.homeDirectory}/.config/asuna/secrets/local-token";
    mode = "0400";
  };

  # Reload companion daemon when secrets change (SIGHUP re-reads token files)
  home.activation.reload-asuna = lib.mkAfter ''
    pkill -HUP -f asuna-companion || true
  '';

  # Ensure the default files directory exists so send_file/list_files and
  # anything Tier 2 creates have somewhere to land immediately after a
  # rebuild, without waiting on the companion daemon's own startup mkdir.
  home.activation.ensure-asuna-files-dir = lib.mkAfter ''
    mkdir -p "${cfg.files_dir}"
  '';

  # === One-time data migration from the old name ===
  #
  # Moves the user's data onto the new names. Idempotent: a path moves only
  # when the old one exists and the new one does not. When both exist with
  # content the user has data under each name, and merging or deleting either
  # would lose something - so warn loudly and skip. Nothing is ever merged.
  #
  # The old deployment tree (~/.config/perla, old binaries, units) and the
  # caches are deliberately NOT migrated: the tree is kept for rollback, the
  # MCP venvs embed absolute paths and would break, and the audio/voice files
  # are transient - the old cache directories can simply be deleted. Close
  # Obsidian before the first rebuild: renaming the vault under a running
  # Obsidian loses its tracking (the notes are not lost).
  home.activation.migrate-asuna-data = lib.mkAfter ''
    migrate_asuna() {
      local old="$1" new="$2"
      [ -e "$old" ] || return 0
      # An EMPTY target directory is an artifact, not user data: the
      # files-dir activation above creates ~/Asuna on every rebuild, and a
      # strict "target exists" check would then skip the ~/Perla move
      # forever. rmdir only ever removes an empty directory - a target with
      # anything in it still fails and is kept.
      if [ -d "$new" ]; then
        rmdir "$new" 2>/dev/null || true
      fi
      if [ ! -e "$new" ]; then
        mv "$old" "$new"
      else
        echo "WARNING: not migrating $old: $new already exists." >&2
        echo "         Both trees exist; reconcile them by hand. Nothing was moved or deleted." >&2
      fi
    }
    migrate_asuna "$HOME/Documents/Obsidian/PerlaNew" "$HOME/Documents/Obsidian/Asuna"
    migrate_asuna "$HOME/Perla" "$HOME/Asuna"
    migrate_asuna "$HOME/.local/share/perla-sent-files" "$HOME/.local/share/asuna-sent-files"
  '';

  # === Asuna environment file (sourced by wrapper script) ===
  home.file.".config/asuna/asuna.env" = {
    force = true;
    text = ''
      ASUNA_NAME="${cfg.assistant_name}"
      ASUNA_PERSONA="${cfg.persona_prompt}"
      ASUNA_MODEL="${cfg.opencode_model}"
      ASUNA_VAULT="${cfg.vault_path}"
      ASUNA_VOICE="${cfg.voice_model}"
      ASUNA_WHISPER_MODEL="${cfg.whisper_model}"
      ASUNA_WHISPER_LANG="${cfg.whisper_lang}"
      ASUNA_IDLE_MINUTES=${toString cfg.session_idle_timeout_minutes}
      ASUNA_AUDIO_INPUT="${cfg.audio_input}"
      # Client-side twin of the daemon's turn cap. asuna.sh sources this same
      # file, so both sides now derive their timeout from the one
      # `turn_timeout_seconds` setting. It used to be hardcoded as 300 in the
      # script while the daemon allowed 900 — so a long voice/hotkey request
      # hit the SHORTER client cap, curl bailed, and Asuna wrongly reported
      # "offline" while the daemon finished the turn into the void.
      ASUNA_TURN_TIMEOUT=${toString cfg.turn_timeout_seconds}
      ASUNA_PERMISSION_TIMEOUT=${toString cfg.permission_timeout_seconds}
    '';
  };

  # === Obsidian MCP bridge (reads API key from sops-decrypted file) ===
  home.file.".local/bin/asuna-obsidian-mcp" = {
    force = true;
    executable = true;
    text = ''
      #!/usr/bin/env bash
      set -euo pipefail
      SECRET="''${XDG_CONFIG_HOME:-$HOME/.config}/asuna/secrets/obsidian-api-key"
      if [ -f "$SECRET" ]; then
        OBSIDIAN_API_KEY="$(cat "$SECRET")"
        export OBSIDIAN_API_KEY
      else
        echo "ERROR: Obsidian API key not found at $SECRET" >&2
        exit 1
      fi
      export OBSIDIAN_BASE_URL="https://127.0.0.1:27124"
      export OBSIDIAN_VERIFY_SSL="false"
      # PINNED to 3.2.9 (confirmed current npm "latest" as of 2026-07-18).
      # Do not revert to a bare "obsidian-mcp-server" (unversioned npx -y).
      # cyanheads/obsidian-mcp-server has shipped multiple breaking rewrites
      # over its history with different tool/output-schema shapes each time.
      # An unpinned npx -y can silently resolve to a newer version than
      # whatever OpenCode's MCP client cached/validated against, producing
      # schema-mismatch errors (-32602) on every call, as seen in production.
      # Manually verified 2026-07-18: `npx -y obsidian-mcp-server@3.2.9`
      # starts cleanly and lists all 14 tools with no schema error at
      # startup. Tool-call-level behavior should still be spot-checked
      # (e.g. via `npx @modelcontextprotocol/inspector`) after any bump.
      exec npx -y obsidian-mcp-server@3.2.9
    '';
  };

  # === view_screen MCP server (lets the model decide for itself when it
  # needs to look at the screen, e.g. "what song is playing on my
  # screen" — no fixed phrase list to keep out of date). The actual
  # capture/lock-check logic lives entirely in the daemon
  # (daemon/asuna_companion/system.py, capture_screenshot(), already used by
  # the tier0 screenshot command);
  # this script only exposes it as a tool the model can call. ===
  home.file.".local/bin/asuna-view-screen-mcp-impl.py" = {
    force = true;
    source = ../mcp/asuna-view-screen-mcp.py;
  };

  home.file.".local/bin/asuna-view-screen-mcp" = {
    force = true;
    executable = true;
    text = ''
      #!/usr/bin/env bash
      set -euo pipefail
      # Self-contained venv so this doesn't depend on a system-wide `mcp`
      # package being packaged in nixpkgs (as of writing it isn't a
      # standard nixpkgs attribute). Built once, reused after.
      # PINNED to mcp<2: the 2.x release renamed FastMCP to MCPServer and
      # changed other APIs (see the mcp 2.x import error message itself,
      # which links to its own migration guide). Do not remove the pin —
      # an unpinned install can silently jump to 2.x and break this
      # script's `from mcp.server.fastmcp import FastMCP, Image` line.
      VENV_DIR="''${XDG_STATE_HOME:-$HOME/.local/state}/asuna/view-screen-mcp-venv"
      MARKER="$VENV_DIR/.mcp-1x-installed"
      if [ ! -f "$MARKER" ]; then
        rm -rf "$VENV_DIR"
        python3 -m venv "$VENV_DIR"
        "$VENV_DIR/bin/pip" install --quiet "mcp<2"
        touch "$MARKER"
      fi
      export ASUNA_COMPANION_PORT="''${ASUNA_COMPANION_PORT:-8443}"
      exec "$VENV_DIR/bin/python3" "$HOME/.local/bin/asuna-view-screen-mcp-impl.py"
    '';
  };

  # === file MCP server (send_file / list_files — lets Asuna find and
  # hand back existing files, and lets Tier 2 deliver files it creates,
  # without needing shell/write access in Tier 1). All resolution/
  # staging logic lives in the daemon (daemon/asuna_companion/transfer.py);
  # this script only proxies,
  # same thin shape as view-screen. ===
  home.file.".local/bin/asuna-file-mcp-impl.py" = {
    force = true;
    source = ../mcp/asuna-file-mcp.py;
  };

  home.file.".local/bin/asuna-file-mcp" = {
    force = true;
    executable = true;
    text = ''
      #!/usr/bin/env bash
      set -euo pipefail
      # Same self-contained venv pattern / mcp<2 pin as the other MCP
      # wrappers — see the view-screen wrapper comment above for why it
      # can't use a system `mcp`.
      VENV_DIR="''${XDG_STATE_HOME:-$HOME/.local/state}/asuna/file-mcp-venv"
      MARKER="$VENV_DIR/.mcp-1x-installed"
      if [ ! -f "$MARKER" ]; then
        rm -rf "$VENV_DIR"
        python3 -m venv "$VENV_DIR"
        "$VENV_DIR/bin/pip" install --quiet "mcp<2"
        touch "$MARKER"
      fi
      export ASUNA_COMPANION_PORT="''${ASUNA_COMPANION_PORT:-8443}"
      exec "$VENV_DIR/bin/python3" "$HOME/.local/bin/asuna-file-mcp-impl.py"
    '';
  };

  # === reminders MCP server (Lets Tier-1 Asuna create/cancel/list
  # reminders through a first-class tool instead of appending to
  # Reminders.md by hand — the file lives at the vault root, outside the
  # Tier-1 writable allowlist in AGENTS.md, which caused voice/quick
  # replies to refuse or silently fake reminder writes). The schema and
  # storage logic stay entirely in the daemon
  # (daemon/asuna_companion/reminders.py, _append_reminder /
  # _cancel_reminder via POST /api/reminders); this script only proxies
  # the tool calls, same thin shape as the view-screen MCP server. ===
  home.file.".local/bin/asuna-reminders-mcp-impl.py" = {
    force = true;
    source = ../mcp/asuna-reminders-mcp.py;
  };

  home.file.".local/bin/asuna-reminders-mcp" = {
    force = true;
    executable = true;
    text = ''
      #!/usr/bin/env bash
      set -euo pipefail
      # Same self-contained venv pattern / mcp<2 pin as the view-screen MCP
      # wrapper — see that comment for why it can't use a system `mcp`.
      VENV_DIR="''${XDG_STATE_HOME:-$HOME/.local/state}/asuna/reminders-mcp-venv"
      MARKER="$VENV_DIR/.mcp-1x-installed"
      if [ ! -f "$MARKER" ]; then
        rm -rf "$VENV_DIR"
        python3 -m venv "$VENV_DIR"
        "$VENV_DIR/bin/pip" install --quiet "mcp<2"
        touch "$MARKER"
      fi
      export ASUNA_COMPANION_PORT="''${ASUNA_COMPANION_PORT:-8443}"
      exec "$VENV_DIR/bin/python3" "$HOME/.local/bin/asuna-reminders-mcp-impl.py"
    '';
  };

  # === system_action MCP server (Replaces the old pre-LLM //word-substring//
  # tier0 dispatcher that lived in the monolithic daemon (now
  # daemon/asuna_companion/), which fired on accidental matches
  # like "code block" -> lock screen. Now EVERY message goes to the model, and
  # system actions (lock, shutdown, restart, suspend, mute, unmute, open_app,
  # open_folder) only run when the model deliberately calls this tool. The
  # allowlist + execution live in the daemon
  # (daemon/asuna_companion/system.py, execute_system_action behind
  # POST /api/internal/system-action); this script only proxies, same
  # thin shape as the reminders / view-screen MCP servers. ===
  home.file.".local/bin/asuna-system-action-mcp-impl.py" = {
    force = true;
    source = ../mcp/asuna-system-action-mcp.py;
  };

  home.file.".local/bin/asuna-system-action-mcp" = {
    force = true;
    executable = true;
    text = ''
      #!/usr/bin/env bash
      set -euo pipefail
      # Same self-contained venv pattern / mcp<2 pin as the other MCP wrappers
      # — see the view-screen wrapper comment for why it can't use a system `mcp`.
      VENV_DIR="''${XDG_STATE_HOME:-$HOME/.local/state}/asuna/system-action-mcp-venv"
      MARKER="$VENV_DIR/.mcp-1x-installed"
      if [ ! -f "$MARKER" ]; then
        rm -rf "$VENV_DIR"
        python3 -m venv "$VENV_DIR"
        "$VENV_DIR/bin/pip" install --quiet "mcp<2"
        touch "$MARKER"
      fi
      export ASUNA_COMPANION_PORT="''${ASUNA_COMPANION_PORT:-8443}"
      exec "$VENV_DIR/bin/python3" "$HOME/.local/bin/asuna-system-action-mcp-impl.py"
    '';
  };

  # === wake word listener script ===
  home.file.".local/bin/asuna-wakeword-listener" = {
    force = true;
    executable = true;
    text = ''
      #!/usr/bin/env python3
      """Wyoming protocol listener for openWakeWord detection events."""
      import socket, struct, subprocess, time, sys

      HOST = '127.0.0.1'
      PORT = 10400

      def read_frame(sock):
          header = sock.recv(12)
          if len(header) < 12:
              return None
          payload_type, payload_size = struct.unpack('>BI', header[8:12])
          payload = b""
          while len(payload) < payload_size:
              chunk = sock.recv(payload_size - len(payload))
              if not chunk:
                  return None
              payload += chunk
          return {'type': payload_type, 'payload': payload}

      def main():
          sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
          sock.settimeout(30)
          try:
              sock.connect((HOST, PORT))
          except ConnectionRefusedError:
              time.sleep(2)
              return

          audio_start = struct.pack('>BHI', 0x01, 0x00, 0)  # audio-start
          sock.sendall(audio_start)
          print('asuna-wakeword-listener: connected', flush=True)

          while True:
              frame = read_frame(sock)
              if frame is None:
                  break
              if frame['type'] == 0x05:  # detection
                  print('asuna-wakeword-listener: wake word detected', flush=True)
                  subprocess.Popen(
                      ['asuna', 'voice'],
                      stdout=subprocess.DEVNULL,
                      stderr=subprocess.DEVNULL
                  )

      if __name__ == '__main__':
          while True:
              try:
                  main()
              except Exception as e:
                  print(f'asuna-wakeword-listener: error {e}', flush=True)
                  time.sleep(3)
    '';
  };

  # === Companion backend — the single unified daemon ===
  # Owns OpenCode sessions (one per tier, shared by every surface), STT,
  # TTS, tier0 direct dispatch, and vault logging. asuna.sh (local
  # hotkey/voice) and the phone both talk to this over HTTP — asuna.sh via
  # 127.0.0.1 with local-token auth, phone via Tailscale with the
  # gate-password -> session-token flow. This is what makes a Tier 1
  # conversation started on the phone continue seamlessly from the laptop
  # hotkey: there's exactly one OpenCode session per tier, not one per
  # surface.
  # The entrypoint is a thin launcher; the daemon itself is a package. It is
  # installed under ~/.local/lib/asuna (NOT site-packages) because the launcher
  # puts that directory on sys.path itself, which keeps the deployment path
  # independent of the interpreter that happens to be on PATH.
  home.file.".local/bin/asuna-companion" = {
    force = true;
    source = ../daemon/asuna-companion.py;
    executable = true;
  };

  # recursive: home.file normally takes a single file; this source is a
  # directory, so every module in it is linked under the same target path.
  home.file.".local/lib/asuna/asuna_companion" = {
    force = true;
    source = ../daemon/asuna_companion;
    recursive = true;
  };

  # === Document converter (sibling module) ===
  # The launcher (daemon/asuna-companion.py) exports ASUNA_TEXTIFY_PATH
  # pointing at this file next to it, and the daemon
  # (daemon/asuna_companion/uploads.py) loads it by path at runtime —
  # it's deployed as a plain .py file (not executable, not on PATH)
  # because it's a library, not an entrypoint: PDF/PPTX get rasterized
  # into page-image PNGs and merged into the same attach path as a user-
  # uploaded image; DOCX/XLSX/ODT/IPYNB get extracted as text and inlined
  # into the prompt the same way a .py/.md upload already is. Missing
  # this file (or a missing runtime dependency it needs) degrades
  # gracefully — the daemon catches the import failure and just
  # disables document-format uploads rather than failing to start.
  #
  # Runtime dependencies this module needs, NOT yet declared anywhere in
  # this config — add them wherever this machine's Python environment for
  # asuna-companion is assembled:
  #   Python packages: pypdf2image (pdf2image), python-docx, python-pptx,
  #     openpyxl
  #   System packages: poppler_utils (pdftoppm/pdftocairo, used by
  #     pdf2image for PDF rendering), libreoffice (headless PPTX->PDF
  #     conversion — pulls in a large closure; consider libreoffice-fresh
  #     vs libreoffice-still, or a slimmed derivation, if closure size
  #     matters on this machine)
  # Without these, .pdf/.pptx/.docx/.xlsx/.ipynb/.odt uploads report a
  # clear "converter isn't available" error but every other upload type
  # (plain text/code, images) keeps working.
  home.file.".local/bin/asuna-textify.py" = {
    force = true;
    source = ../tools/asuna-textify.py;
  };

  # The ASSEMBLED page lands here, not the marker-bearing source: the path is
  # hardcoded in the daemon (daemon/asuna_companion/sessions.py,
  # SessionManager._start_server) and cannot be renamed.
  home.file.".config/asuna/asuna-companion.html" = {
    force = true;
    text = companionHtml;
  };

  # === Profile picture (avatar shown in the companion UI: gate screen,
  # header, and favicon) ===
  home.file.".config/asuna/asuna.jpg" = {
    force = true;
    source = ../ui/asuna.jpg;
  };

  # === Avatar page + VRM model ===
  #
  # The page (index.html), its bundle and styles are served publicly at
  # /call, /call/avatar.js and /call/avatar.css - code with no private data.
  # The VRM is served at /api/avatar/vrm behind the bearer token and is
  # deployed from the repo file: the flake only sees git-tracked files, so
  # asuna_yuuki.vrm must be committed (by name) for this to evaluate.
  # dist/avatar.js is the committed esbuild output (ui/avatar/build.sh).
  home.file.".config/asuna/avatar/index.html" = {
    force = true;
    source = ../ui/avatar/index.html;
  };
  home.file.".config/asuna/avatar/avatar.js" = {
    force = true;
    source = ../ui/avatar/dist/avatar.js;
  };
  home.file.".config/asuna/avatar/avatar.css" = {
    force = true;
    source = ../ui/avatar/src/style.css;
  };
  home.file.".config/asuna/avatar/asuna.vrm" = {
    force = true;
    source = ../asuna_yuuki.vrm;
  };

  # === T1 OpenCode server (restricted — Obsidian MCP only, no shell) ===
  home.file.".local/bin/asuna-t1-server" = {
    force = true;
    executable = true;
    text = ''
      #!/usr/bin/env bash
      set -euo pipefail
      # Persistent, reusable config dir — NOT mktemp -d. This runs under a
      # systemd service with Restart=on-failure, so a fresh mktemp -d here
      # leaked one full copy of ~/.config/opencode into /tmp on every
      # (re)start, with nothing ever cleaning it up.
      config_home="''${XDG_RUNTIME_DIR:-/tmp}/asuna/t1-config"
      mkdir -p "$config_home/opencode"
      if [ ! -f "$config_home/.synced" ] || [ "$HOME/.config/opencode" -nt "$config_home/.synced" ]; then
        cp -r "$HOME/.config/opencode/"* "$config_home/opencode/"
        cp "$HOME/.config/opencode/opencode-t1.json" "$config_home/opencode/opencode.json"
        touch "$config_home/.synced"
      fi
      export XDG_CONFIG_HOME="$config_home"
      # OpenCode v2 requires basic auth on every route; one fixed password,
      # shared with the companion daemon (ASUNA_OPENCODE_PASSWORD), so it
      # doesn't have to scrape a random per-start password out of the journal.
      export OPENCODE_SERVER_PASSWORD="${cfg.opencode_password}"
      exec opencode serve --port 13101
    '';
  };

  # === T2 OpenCode server (full mode — superpowers + the same local MCPs
  # as Tier 1, from its own isolated config dir). Spawned on demand by the
  # companion daemon (daemon/asuna_companion/sessions.py,
  # SessionManager._start_server), NOT a systemd service — the exact lifecycle Tier 2 had when it ran plain
  # `opencode serve --port ...` against the hand-managed config, only with
  # the hand-managed config replaced by the repo-managed opencode-t2.json. ===
  home.file.".local/bin/asuna-t2-server" = {
    force = true;
    executable = true;
    text = ''
      #!/usr/bin/env bash
      set -euo pipefail
      # Persistent, reusable config dir — NOT mktemp -d. This is spawned by
      # a daemon that (re)starts servers on demand, so a fresh mktemp -d
      # here would leak one full copy of ~/.config/opencode into /tmp every
      # time, with nothing ever cleaning it up. Same rationale as
      # asuna-t1-server.
      port="''${1:-13102}"
      config_home="''${XDG_RUNTIME_DIR:-/tmp}/asuna/t2-config"
      mkdir -p "$config_home/opencode"
      if [ ! -f "$config_home/.synced" ] || [ "$HOME/.config/opencode" -nt "$config_home/.synced" ]; then
        cp -r "$HOME/.config/opencode/"* "$config_home/opencode/"
        cp "$HOME/.config/opencode/opencode-t2.json" "$config_home/opencode/opencode.json"
        touch "$config_home/.synced"
      fi
      export XDG_CONFIG_HOME="$config_home"
      # Same fixed v2 basic-auth password shared with the daemon — see the
      # t1 server above.
      export OPENCODE_SERVER_PASSWORD="${cfg.opencode_password}"
      exec opencode serve --port "$port"
    '';
  };

  systemd.user.services.asuna-t1 = {
    Unit = {
      Description = "${cfg.assistant_name} Tier 1 OpenCode server";
      After = [ "pipewire.service" ];
    };
    Service = {
      Type = "simple";
      ExecStart = "%h/.local/bin/asuna-t1-server";
      Restart = "on-failure";
      RestartSec = 5;
    };
    Install.WantedBy = [ "default.target" ];
  };

  # === Noctalia dmenu entry ===
  # Noctalia substitutes {selection} into exec, so picking "Tier 1"/"Tier 2"
  # in the /asuna launcher menu passes the tier straight to `asuna voice` —
  # no second menu, no separate hotkey hop. (The old "asuna hotkey" exec
  # ignored the selection and re-opened asuna's own menu: the double prompt.)
  programs.noctalia.settings = {
    shell.launcher.dmenu.entry.asuna = {
      command = "printf 'Tier 1\nTier 2\n'";
      label = cfg.assistant_name;
      prefix = "/asuna";
      glyph = "user";
      global = true;
      exec = "asuna voice \"{selection}\"";
    };
  };

  # === Wake word service ===
  systemd.user.services.asuna-wakeword = {
    Unit = {
      Description = "${cfg.assistant_name} wake word detection";
      After = [ "pipewire.service" ];
    };
    Service = {
      Type = "simple";
      ExecStart = "${pkgs.wyoming-openwakeword}/bin/wyoming-openwakeword --uri 'tcp://127.0.0.1:10400'";
      Restart = "on-failure";
      RestartSec = 5;
    };
    Install.WantedBy = [ "default.target" ];
  };

  systemd.user.services.asuna-wakeword-listener = {
    Unit = {
      Description = "${cfg.assistant_name} wake word listener";
      After = [ "asuna-wakeword.service" "pipewire.service" ];
      BindsTo = [ "asuna-wakeword.service" ];
    };
    Service = {
      Type = "simple";
      ExecStart = "%h/.local/bin/asuna-wakeword-listener";
      Restart = "on-failure";
      RestartSec = 5;
    };
    Install.WantedBy = [ "default.target" ];
  };

  # === Companion web API service ===
  #
  # The tts unit is pulled in with Wants, NOT the stronger coupling below.
  # If piper is broken the daemon must still boot and answer text — it
  # degrades to audio:null for that turn. A hard coupling would let a dead
  # synthesis unit stop the whole assistant from starting.
  #
  # (This rationale lives ABOVE the attribute for a reason:
  # tests/test_tts_warm.sh brace-matches this block as raw text, comments
  # included, and greps it for the coupling keyword. Naming that keyword in a
  # comment *inside* the block makes the "does not hard-depend" assertion
  # fail. It did. Move it back in here and the suite goes red again.)
  systemd.user.services.asuna-companion = {
    Unit = {
      Description = "${cfg.assistant_name} companion web API";
      Wants = [ "asuna-tts.service" "asuna-rvc.service" ];
      After = [ "pipewire.service" "asuna-t1.service" "asuna-tts.service" "asuna-rvc.service" ];
    };
    Service = {
      Type = "simple";
      Environment = [
        # The package is linked read-only from the Nix store; writing
        # __pycache__ next to it can never succeed, so do not try.
        "PYTHONDONTWRITEBYTECODE=1"
        "ASUNA_NAME=${cfg.assistant_name}"
        "ASUNA_PERSONA=${cfg.persona_prompt}"
        "ASUNA_MODEL=${cfg.opencode_model}"
        "ASUNA_VAULT=${cfg.vault_path}"
        "ASUNA_WHISPER_MODEL=${cfg.whisper_model}"
        "ASUNA_WHISPER_LANG=${cfg.whisper_lang}"
        "ASUNA_AUDIO_DIR=%h/.local/share/asuna-audio"
        "ASUNA_VOICE_DIR=%h/.local/share/asuna-voice"
        "ASUNA_VRM=${cfg.vrm_model}"
        "ASUNA_COMPANION_PORT=8443"
        "ASUNA_TTS_URL=http://127.0.0.1:${toString asunaTtsPort}/synthesize"
        "ASUNA_RVC_ENABLED=${if cfg.rvc_enabled then "1" else "0"}"
        "ASUNA_RVC_URL=${cfg.rvc_url}"
        "ASUNA_RVC_TIMEOUT=${toString cfg.rvc_timeout_seconds}"
        # ASUNA_VOICE was present in asuna.env but NOT here, so the daemon has
        # been silently falling back to its hardcoded default. asuna.env is read
        # only by asuna.sh; the unit's Environment is what the daemon reads.
        "ASUNA_VOICE=${cfg.voice_model}"
        "ASUNA_TURN_TIMEOUT=${toString cfg.turn_timeout_seconds}"
        "ASUNA_PERMISSION_TIMEOUT=${toString cfg.permission_timeout_seconds}"
        "ASUNA_OPENCODE_PASSWORD=${cfg.opencode_password}"
        "ASUNA_GATE_PASSWORD=${cfg.gate_password}"
        "ASUNA_FILES_DIR=${cfg.files_dir}"
        "ASUNA_EXTRA_SEARCH_DIRS=${lib.concatStringsSep ":" cfg.extra_search_dirs}"
        "ASUNA_FS_READ_EXCLUDE=${lib.concatStringsSep ":" cfg.fs_read_exclude_paths}"
      ];
      ExecStart = "%h/.local/bin/asuna-companion";
      Restart = "on-failure";
      RestartSec = 5;
    };
    Install.WantedBy = [ "default.target" ];
  };

  # === Warm speech synthesis service ===
  #
  # The voice model is loaded ONCE here and stays resident, instead of being
  # re-loaded by a fresh `piper` process on every turn (~2.3 s per reply).
  # piper.http_server is Flask's development server — adequate because this
  # binds 127.0.0.1, serves one user, and the daemon serialises synthesis to a
  # single worker. It would not be acceptable on a shared interface.
  #
  # The .onnx itself is NOT Nix-managed: it is a download, not a build, and
  # lives in ~/.local/share/piper-tts/voices/. Hence the literal path with %h
  # rather than a ${pkgs...} reference — the unit reads the file the user
  # already has, and fails loudly if it is missing instead of quietly
  # substituting an empty voice.
  systemd.user.services.asuna-tts = {
    Unit = {
      Description = "${cfg.assistant_name} speech synthesis";
    };
    Service = {
      Type = "simple";
      Environment = [ "PYTHONPATH=${asunaTtsEnv}/lib/${asunaTtsSite}/site-packages" ];
      ExecStart = "${pkgs.python3}/bin/python3 -m piper.http_server --host 127.0.0.1 --port ${toString asunaTtsPort} -m %h/.local/share/piper-tts/voices/${cfg.voice_model}.onnx --length-scale 1.1";
      Restart = "on-failure";
      RestartSec = 5;
    };
    Install.WantedBy = [ "default.target" ];
  };

  # === RVC voice conversion ===
  #
  # The warm service that turns piper's WAV into Asuna's voice. The module is
  # deployed under ~/.local/lib/asuna (the server puts that on PYTHONPATH) and
  # the entrypoint under ~/.local/bin, like the daemon.
  home.file.".local/lib/asuna/asuna_rvc" = {
    force = true;
    source = ../tools/asuna_rvc;
    recursive = true;
  };

  home.file.".local/bin/asuna-rvc-server" = {
    force = true;
    source = ../tools/asuna-rvc-server.py;
    executable = true;
  };

  # The .pth and the FAISS index are user data shipped inside YuukiAsuna.zip,
  # not build products. Unzip on activation only when either file is missing
  # (idempotent), ignoring __MACOSX/ metadata, and never delete the archive.
  # -n, never -o: the file that is still there must not be overwritten by the
  # archive just because its sibling is missing.
  home.activation.asuna-rvc-model = lib.mkAfter ''
    rvc_models="${dirOf cfg.rvc_model}"
    if [ ! -f "${cfg.rvc_model}" ] || [ ! -f "${cfg.rvc_index}" ]; then
      mkdir -p "$rvc_models"
      ${pkgs.unzip}/bin/unzip -n -q "${../YuukiAsuna.zip}" -x '__MACOSX/*' -d "$rvc_models"
    fi
  '';

  # === Warm RVC conversion service ===
  #
  # piper (asuna-tts) synthesises the sentence; this second warm stage
  # converts it to Asuna's voice. Loading HuBERT, net_g, the FAISS index and
  # rmvpe costs seconds to tens of seconds, so it happens once here, not per
  # turn. The model itself is user data (see the activation above); the
  # HuBERT/rmvpe assets are downloaded by the server on first start.
  #
  # The companion WANTS this unit (never Requires): a dead RVC service must
  # degrade to piper audio, not stop the assistant from answering.
  systemd.user.services.asuna-rvc = {
    Unit = {
      Description = "${cfg.assistant_name} RVC voice conversion";
      # An offline first boot fails while the HuBERT/rmvpe assets cannot be
      # downloaded; without a start limit systemd would restart it forever.
      # Park in `failed` after a few tries instead.
      StartLimitIntervalSec = 300;
      StartLimitBurst = 5;
    };
    Service = {
      Type = "simple";
      Environment = [
        "PYTHONDONTWRITEBYTECODE=1"
        "PYTHONPATH=${asunaRvcPython}/lib/${asunaRvcSite}/site-packages:${config.home.homeDirectory}/.local/lib/asuna"
        "ASUNA_RVC_MODEL=${cfg.rvc_model}"
        "ASUNA_RVC_INDEX=${cfg.rvc_index}"
        "ASUNA_RVC_ASSETS=${cfg.rvc_assets}"
        "ASUNA_RVC_F0_METHOD=${cfg.rvc_f0_method}"
        "ASUNA_RVC_INDEX_RATE=${toString cfg.rvc_index_rate}"
        "ASUNA_RVC_PROTECT=${toString cfg.rvc_protect}"
        "ASUNA_RVC_PITCH=${toString cfg.rvc_pitch}"
      ];
      # The interpreter is explicit: the deployed script's shebang is
      # /usr/bin/env python3, which in a user unit is the system python, not
      # the 3.11 environment torch/faiss were built against.
      ExecStart = "${asunaRvcPython}/bin/python3 %h/.local/bin/asuna-rvc-server --host 127.0.0.1 --port ${toString asunaRvcPort}";
      Restart = "on-failure";
      RestartSec = 5;
    };
    Install.WantedBy = [ "default.target" ];
  };

  # === Daily memory promotion ===
  systemd.user.services.asuna-promote = {
    Unit.Description = "${cfg.assistant_name} daily memory promotion";
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/asuna text 2 'Review today''s short-term memory. Promote durable facts to long-term. Archive entries older than ${toString cfg.memory_prune_days} days.'";
    };
  };

  systemd.user.timers.asuna-promote = {
    Unit.Description = "${cfg.assistant_name} daily memory promotion timer";
    Timer = {
      OnCalendar = "daily";
      Persistent = true;
    };
    Install.WantedBy = [ "timers.target" ];
  };

  # === Reminder checker ===
  # Scans Reminders.md every 5 min and fires anything due — unprompted, no
  # active conversation needed. Calls asuna-companion's local speak endpoint
  # for TTS plus notify-send, so it depends on the companion daemon being up
  # (not a hard dependency — if the daemon's down the checker just logs a
  # warning and the desktop notification still fires).
  home.file.".local/bin/asuna-reminder-check" = {
    force = true;
    source = ../tools/asuna-reminder-check.py;
    executable = true;
  };

  systemd.user.services.asuna-reminder-check = {
    Unit = {
      Description = "${cfg.assistant_name} reminder check";
      After = [ "pipewire.service" "asuna-companion.service" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/asuna-reminder-check";
    };
  };

  systemd.user.timers.asuna-reminder-check = {
    Unit.Description = "${cfg.assistant_name} reminder check timer";
    Timer = {
      OnCalendar = "*:0/5"; # every 5 minutes
      Persistent = true;    # catches up on missed ticks after sleep/reboot —
                             # this is what makes "missed" reminders actually
                             # fire once the machine wakes back up
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
