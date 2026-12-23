# Asuna

Asuna is a local AI companion — a voice/text assistant living on this laptop,
reachable from a hotkey, a wake word, a web UI, and a phone over Tailscale.

This repo is Asuna's home. The machine that runs it is configured by
`~/nixos-config`, which consumes this repo as a flake input and imports
`nix/asuna.nix` (see [Deploying](#deploying)).

## Layout

| Path | What it is |
|---|---|
| `nix/` | Deployment. `asuna.nix` is the home-manager module (installed files, env vars, the MCP servers, the systemd units, the sops secret declarations); `asuna-config.nix` holds the settings, which reach the daemon purely as `ASUNA_*` environment variables; `opencode-t2-config.nix` builds Tier 2's OpenCode config. See [`nix/README.md`](nix/README.md) for the deployed-path map. |
| `daemon/` | The daemon. `asuna-companion.py` is the thin launcher; `asuna_companion/` is the package it starts (OpenCode sessions, STT, the clip voice catalog, the Drive, vault logging, reminders). See [`daemon/asuna_companion/README.md`](daemon/asuna_companion/README.md) for module ownership. |
| `client/` | `asuna.sh`, the local hotkey/voice client. |
| `mcp/` | The four local MCP servers (`asuna-*-mcp.py`: view-screen, file, reminders, system-action). |
| `tools/` | `asuna-textify.py` (document converter loaded by the daemon as a sibling file) and `asuna-reminder-check.py` (the reminder delivery job). |
| `ui/` | The web companion UI sources (`asuna-companion.html/css/js`, assembled into one file at build time) and `asuna.jpg`, the avatar shown in the companion UI. |
| `prompts/` | `asuna-agent.md`, `persona.md` and `tier1-instructions.md` (see [The prompts are not dev docs](#the-prompts-are-not-dev-docs)). |
| `assets/` | Data the deployment installs: `voices/asuna/` is the recorded voice catalog (330 WAVs + `translations_index.csv`). |
| `tests/` | The test suite (see [Tests](#tests)). |
| `docs/` | Design and plan notes under `docs/superpowers/`; gitignored scratch, not part of the deployed tree. |
| `flake.nix` | Exposes `homeManagerModules.default` so the module can be consumed as an input. |

**The daemon reads no Nix config at runtime** — it reads `os.environ`. A new
setting is a Nix change in `nix/asuna-config.nix`, not a code change.

## Deploying

The sops-encrypted secrets stay in the machine config (`~/nixos-config/secrets`),
so `nix/asuna.nix` is a *curried* module: the outer call supplies the secrets
directory, the inner one is the actual home-manager module. `~/nixos-config`
imports it from `home/home.nix` (and the chillpill / sekaipop profiles) as:

```nix
(import "${inputs.asuna}/nix/asuna.nix" { asunaSecretsDir = ../secrets; })
```

with the input declared in its `flake.nix` as
`asuna.url = "path:/home/thedreamdev/perla-app";`.

**After changing anything here — or committing in this repo — refresh the lock
before rebuilding.** A flake input is pinned by content hash (which includes
the repo's git state), so `rebuild-home` alone keeps using the last locked
copy:

```sh
cd ~/nixos-config
nix flake update asuna
rebuild-home          # or rebuild-home-sekaipop / rebuild-chillpill / rebuild-noctalia
```

This is home-manager only: there is no NixOS-side Asuna. Runtime paths
(`~/.local/bin/asuna*`, `~/.config/asuna/…`, the systemd units) are unchanged by
living in a separate repo.

## The central design idea: one brain, two sessions

The daemon (`daemon/asuna_companion/`) is **the only process holding
conversation state.** This replaced an older split where `asuna.sh` talked to
OpenCode directly and kept its own session file, while the daemon only served
the phone — which meant a Tier 1 conversation started on your phone was a
*different* session from the one your laptop hotkey continued.

Now:

- Every surface — hotkey, wake word, web UI, phone — is a **client** of the one
  daemon's HTTP API. `asuna.sh` is a thin local client: it captures mic audio,
  does hotkey/dmenu integration, and plays back audio locally, and nothing else.
- **Exactly two OpenCode sessions exist, ever:** Tier 1 and Tier 2. Never one per
  surface. A phone-started conversation and a laptop-started conversation are
  the same session.
- OpenCode session idle timeout is 10 minutes (`session_idle_timeout_minutes`);
  a single turn may run up to 900s (`turn_timeout_seconds`).

**Do not add a third session, and do not let a client cache session state.** That
is the whole architectural point, and reintroducing it is the most likely
regression you could cause.

### Request flow

```
surface (asuna.sh / web UI / phone)
  → POST /api/voice | /api/text      (local: LOCAL_TOKEN, trusted on 127.0.0.1)
                                  (remote: gate-password → session token → /api/elevate)
  → process_message(message, tier, source, …)
      → whisper-cli        (STT, voice only)
      → fold in file bodies / images
      → POST to opencode serve :13101 (tier 1) or :13102 (tier 2)
      → an ask() → /api/question, or a permission → /api/permission
         (the turn stays parked; the client answers and the turn resumes)
      → clips              (one recorded reaction, voice only)
      → log_request(...)   (appends to the vault's Conversations/)
      → is_memory_worthy(...) (maybe write Short-Term memory)
```

Note that **OpenCode has no document-ingestion channel.** Uploaded text files are
folded into the prompt text by `format_text_attachments`; images go as real
vision attachments. That's why the log needs `attachment_manifest_line` to strip
the file bodies back out before filing (see [The vault](#the-vault)).

## The tier model

| Tier | Name | Config | Port | What it is |
|---|---|---|---|---|
| 1 | voice / quick | inline `xdg.configFile."opencode/opencode-t1.json"` in `nix/asuna.nix` | `13101` | Restricted. `default_agent = "asuna"`; top-level and agent-level `deny` on `edit`, `webfetch`, `websearch`, `task`, `todowrite`, `lsp`, `skill`, with `bash: "ask"` (see below). Keeps the Obsidian MCP + the local MCPs; no superpowers. |
| 2 | "Full Mode" | `nix/opencode-t2-config.nix` → `opencode-t2.json` | `13102` | Unrestricted. Superpowers + the same local MCPs + edit/bash. |

Two details that are easy to break:

- **Tier 1's denies are set at both levels.** `default_agent = "asuna"` selects
  the Asuna agent, and the same permissions are repeated at the top level as
  the baseline for any agent without its own block. Historically Tier-1
  `opencode serve` sessions ran as `agent=build` (no agent was selected), so a
  deny nested under `agent.asuna` was never consulted on a single real turn —
  Tier 1 was restricted by *instruction alone*. Both failure modes were
  observed live:
  1. it would write files inside the workspace, straight through the boundary
     the Tier 1 prompt draws;
  2. asked to write *outside* the workspace (`/tmp`), the tool never returned
     at all — it sat at `status=running` forever, because an unanswered
     permission request has no UI to prompt in headless serve mode, so the user
     waited out the full 900s turn timeout with no reply and no error.

  An explicit top-level `deny` makes the tool error immediately, so the model
  reports the boundary in ~3s instead of hanging. **But `bash` is now `"ask"`,
  not `"deny"`, and that is not a regression — read this before "fixing" it.**

  The Zen free tier rejects any request whose tool list omits `bash` or
  `read`: HTTP 403 `FreeTierError: "OpenCode's free tier can only be used from
  within OpenCode"`. Denying a tool removes it from that list, so pairing
  `opencode_model` (a `*-free` model) with `bash: "deny"` made **every Tier 1
  turn** a candidate for rejection. Verified against the live gateway with
  this config's exact permission set: `bash: "deny"` → 403, `bash: "ask"` →
  200. `ask` is the only value that keeps the tool in the list without
  granting execution.

  The hang that made `ask` unusable is handled daemon-side instead: an
  unanswered permission is auto-rejected after
  `permission_timeout_seconds` (default 90), so a refused tool still surfaces
  in seconds. **The earlier claim in `nix/asuna.nix` that this 403 "no longer
  applies" was a false negative** — it was re-tested while the gateway
  happened not to be enforcing. The gate is applied *intermittently and
  per-request*, so it presents as a flaky 403, not a clean failure: the same
  Tier 1 session ran ~200 turns cleanly and then began failing. Don't trust a
  single clean turn as proof that a permission change is safe.

  Other top-level denies are unaffected — `edit`/`glob`/`grep`/`webfetch`/
  `task` may be denied freely; only `bash` and `read` are gate-relevant.
- **Tier 2 is served through an isolated config dir** (`asuna-t2-server` copies
  the t2 config into a scratch `XDG_CONFIG_HOME`). This is deliberate: your
  interactive `~/.config/opencode/opencode.json` must never be touched. Note the
  two server units use a **persistent** config dir, not `mktemp -d`, because
  they run under `Restart=on-failure`.

Tier 2 is what users are told to use for file editing, code, and arbitrary
commands; Tier 1's own prompt explicitly refuses those and points at it.

### The persona is a prompt, not a message

`prompts/persona.md` (18 KB) and `prompts/tier1-instructions.md` (12 KB,
deployed as `~/.config/asuna/AGENTS.md`) are listed by **path** in Tier 1's
`instructions` array. OpenCode resolves each entry as a file path, glob, or
URL and silently skips ones that match nothing, so inline text never loads.
Tier 2 lists `prompts/persona.md` and `tier2-instructions.md` the same way. It
is a system prompt rather than a first message on purpose: a persona sent as
a message can fade as the conversation grows. Editing `prompts/persona.md`
changes the daemon's persona hash, which is how a long-lived session
self-corrects.

## The prompts are not dev docs

`prompts/tier1-instructions.md` is **Asuna's own runtime system prompt** — the Tier 1
operational instructions, deployed to `~/.config/asuna/AGENTS.md` (the source
is renamed here so that a root-level `AGENTS.md` in this repo is not mistaken
for developer instructions; only the AGENTS.md filename stayed, the directory
moved to `~/.config/asuna` with the rebrand). It tells the
model what Asuna may and may not do. Editing it changes what the assistant is
told, not what the code does. The same applies to `prompts/persona.md`
(identity/voice) and `prompts/asuna-agent.md` (the OpenCode agent definition).

If you were sent to fix Asuna's behaviour, check whether the bug is in the
prompt or in the code before editing either.

## The safety model (this is the part to preserve)

Asuna runs a model on a machine that holds SSH keys. The design is
**allowlist-shaped, never denylist-shaped**, and the comments say so repeatedly.
When adding a capability, follow the existing shape:

- **System actions are an explicit tool call, never keyword matching.** The old
  tier-0 dispatcher fired on substrings — "block" locked the screen, "commute"
  muted audio, "sleep well" suspended the machine. That is gone. `SYSTEM_ACTIONS`
  is a fixed tuple (`lock`, `shutdown`, `restart`, `suspend`, `mute`, `unmute`,
  `mute_mic`, `unmute_mic`, `play_pause`, `next_track`, `prev_track`,
  `open_app`, `open_folder`) and an action runs only when the model calls the
  tool with that exact name. `unlock` is deliberately absent.
- **Scoped commands select from a hardcoded argv table.** `run_scoped_command`
  takes a *name* that indexes `SCOPED_COMMANDS` (`disk_usage`, `memory_usage`,
  `uptime`, `tail_companion_log`, …). "No caller-supplied text ever becomes part
  of the argv." The one parameterized command, `restart_named_service`, has the
  argument *select among real units* — it is regex-validated against existing
  `systemd --user` units and never becomes a shell string.
- **The Drive denylist has one source of truth.** `fs_read_exclude_paths` in
  `nix/asuna-config.nix` (`.ssh`, `.gnupg`, `.config/sops`, `.password-store`,
  browser profiles, and the vault's `Memory/Long-Term`) is colon-joined into
  `ASUNA_FS_READ_EXCLUDE` and enforced by the Drive browser — with a hardcoded
  fallback in the daemon so it is never silently empty. Edit the Nix list, not
  the daemon copy.
- **Open apps detached** (`setsid <app> &`). Bare `&` has been observed to crash
  Noctalia immediately on launch.

## The five local MCP servers

Each runs in its **own self-contained venv pinned to `mcp<2`** (2.x renamed
`FastMCP` → `MCPServer`, which breaks the imports). Sixth server is the Obsidian
bridge, pinned to `obsidian-mcp-server@3.2.9` — do not revert it to bare
`npx -y`, which silently drifts.

| Server | Source | Tools |
|---|---|---|
| obsidian | external, `npx` | vault read/write (gives the model its memory) |
| view-screen | `mcp/asuna-view-screen-mcp.py` | `view_screen` |
| file | `mcp/asuna-file-mcp.py` | `send_file`, `list_files` |
| reminders | `mcp/asuna-reminders-mcp.py` | `create_reminder`, `list_reminders`, `cancel_reminder` |
| system-action | `mcp/asuna-system-action-mcp.py` | `system_action` |

They all reach the daemon's `/api/internal/*` routes with `ASUNA_COMPANION_PORT`
(default `8443`). Only `/api/internal/restart` is exempt from auth — deliberate
and local-only, so a broken session can be recovered.

`send_file` **never reads file contents**, for any type. It copies raw bytes. The
Tier 1 prompt is explicit about this so the model never hedges on a PDF.

## The vault

`~/Documents/Obsidian/Asuna`, a real Obsidian vault:

```
Conversations/    one appended block per turn, written ONLY by the daemon
Memory/Short-Term/ recent facts; the model may write here
Memory/Long-Term/ curated; read-only to Tier 1, promoted by the daily job
Memory/Archive/   pruned after memory_prune_days (14)
Command Log/      Scoped-command results
Reminders.md      owned by the reminders MCP, fired by asuna-reminder-check
```

**`Conversations/` has exactly one writer — the daemon.** An earlier nightly job
also wrote to it, producing a duplicate block per turn that it then read back
and complained about. Never add a second writer. The log format is fixed:
`## HH:MM — Tier N (source)`.

Uploaded file bodies are **not** filed here. `process_message` keeps
`typed_message` and passes `attachment_manifest_line(...)` to `log_request`, so
the day file records `[attached: main.cpp (18 KB) — contents not logged]` while
the model still receives the real file. `is_memory_worthy` is likewise checked
against the typed text, so a source file containing the word "remember" can't
trigger a spurious memory write.

## Runtime services (`systemd --user`)

| Unit | Role |
|---|---|
| `asuna-companion` | **the daemon.** Owns both OpenCode sessions, STT, the clip voice catalog, the Drive, and vault logging. Port `8443`. |
| `asuna-t1` | persistent `opencode serve --port 13101` |
| `asuna-wakeword` | `wyoming-openwakeword` on `tcp://127.0.0.1:10400` |
| `asuna-wakeword-listener` | feeds the wake-word server, default phrase `hey_jarvis` |
| `asuna-promote` (timer) | daily Tier 2 job: short-term → long-term memory |
| `asuna-reminder-check` (timer) | every 5 min, fires due reminders as desktop notifications |

There is **no `asuna-t2` unit** — Tier 2 is spawned on demand by the daemon.

Asuna also reaches an Obsidian MCP server at `https://127.0.0.1:27124`
(self-signed → `OBSIDIAN_VERIFY_SSL=false`).

Check state with `systemctl --user status asuna-companion asuna-t1`. Both use
`Restart=on-failure` with `RestartSec = 5`, and the daemon re-reads its token
files on `SIGHUP` — which is how a secrets change takes effect **without a
restart**, so `systemctl --user reload-or-restart` is usually unnecessary.

### The daemon's HTTP surface

`do_GET`: `/api/health`, `/api/avatar`, `/api/voice/*`, `/api/clip/*`,
`/api/screenshot/*`, `/api/files/*`, `/api/history/days`, `/api/history/day`,
`/api/session/check`, `/api/scoped-commands`, `/api/reminders`,
`/api/drive/{list,download,view}`.

`do_POST`: `/api/gate`, `/api/text`, `/api/voice`, `/api/elevate`,
`/api/question`, `/api/permission`, `/api/transcribe`,
`/api/interrupt`, `/api/quick-action`, `/api/scoped-command`,
`/api/internal/{restart,screenshot,send-file,list-files,system-action}`,
`/api/drive/{mkdir,delete,restore,copy,move,upload,add-to-chat}`.

Everything except `/api/health` and `/api/gate` passes through `check_auth()`
(Bearer token). `/api/question` and `/api/permission` are the *resume* half of
parked turns: the model asked something, the client answered, the turn continues.

## The single-file UI build (read this before touching HTML/CSS/JS)

There is no bundler. `nix/asuna.nix` assembles `ui/asuna-companion.html` +
`ui/asuna-companion.css` + `ui/asuna-companion.js` into a **single**
`~/.config/asuna/asuna-companion.html` at build time, using
`builtins.replaceStrings` on the markers `/* @@ASUNA_CSS@@ */` and
`// @@ASUNA_JS@@`.

Consequences an agent will trip over:

- **The marker strings must appear exactly once.** `replaceStrings` replaces
  *every* occurrence — a second `@@ASUNA_CSS@@` silently duplicates the whole
  stylesheet.
- **Never put the CSS/JS bodies in inline Nix `''...''` strings.** The JS has 95
  `${}` template literals that Nix would try to interpolate. They are read with
  `builtins.readFile`; keep it that way.
- **Do not strip/trim the bodies or append a trailing newline.** The CSS begins
  with four significant spaces and the JS with a blank line, and neither file
  ends in a newline; all of that is significant to the splice, and
  `test_html_build.sh` checks byte-equality.
- **All three sources must be committed.** `builtins.readFile` on an untracked
  path inside the flake fails to evaluate.
- After any UI change: deploy (see [Deploying](#deploying)), then run the tests.
  `test_html_build.sh` compares the *deployed* file against the sources, so it
  fails on a not-yet-rebuilt tree — that failure is expected pre-deploy, not a
  real defect.

## Tests

`bash tests/run.sh` runs every `tests/test_*.sh` and prints a summary. It is the
only test infrastructure in this repo.

The runner deliberately reports `0 passed` loudly rather than looking like a
pass, so a green exit code is never mistaken for coverage.

The house style, which new tests must follow: **every assertion is
mutation-tested.** Introduce a defect in the code, confirm the suite goes red,
revert. A test that has never been observed failing is not evidence. Watch for
a stub that makes the assertion vacuous — a DOM double which performs the very
behaviour under test will pass even when the real code is deleted.

`selection_dom_test.js` drives real functions in a jsdom harness. Two things
that cost time there: `const` declared inside `eval` does not survive the call
(extract-and-rewrite helpers to `window` properties), and jsdom has no layout
engine, so it can verify structure, classes, ordering, and the CSS cascade, but
**not pixel geometry or visual appearance**. For geometry, assert on the CSS
cascade by parsing the stylesheet and resolving the last matching `width`
declaration — that is how the sent-image row was verified.

One suite reaches outside this repo: `test_scales.sh` checks that the fonts the
stylesheet names are installed by `~/nixos-config/system/modules/fonts.nix`.
`NIXOS_CONFIG` overrides the checkout location.

## Conventions

- The daemon is a package, `daemon/asuna_companion/`, one module per domain;
  module boundaries are the files themselves, with `# ===` banner comments and
  long docstrings inside them, not classes everywhere.
- `asuna-textify.py` rasterizes/converts uploaded documents. It is deployed as a
  **sibling** of the launcher and loaded by explicit path
  (`ASUNA_TEXTIFY_PATH`, exported by the launcher) — the launcher is installed
  as an extensionless `~/.local/bin/asuna-companion`, so a normal import can't
  work.
  The import is optional: if it fails, the daemon still starts and only document
  uploads report "not available".
- `asuna.sh` is the local hotkey/voice client and sources the same env file the
  daemon uses, with a **client-side twin of the turn cap**. If the two disagree
  you get truncated turns — change both.
- There is no synthesized speech any more: Asuna's voice is the recorded clip
  catalog (`assets/voices/asuna`, deployed to `ASUNA_CLIPS_DIR`). The model may
  end a reply with one `[[reaction:tag]]`; the daemon strips it and attaches
  `clip: "/api/clip/<id>"` to the payload. Whisper STT is unchanged.

## Gotchas

- **`asuna-textify.py` needs its deps declared in the module** if you touch
  document conversion; today they are an acknowledged gap, not an oversight you
  introduced. Its runtime deps (`pypdf2image`, `python-docx`, `python-pptx`,
  `openpyxl`, `poppler-utils`, …) are commented in `nix/asuna.nix` as a known gap.
  If a `.pdf`/`.pptx`/`.docx` upload silently fails to convert, that is why.
- `nix/asuna.nix` hardcodes `/home/thedreamdev/...` in several places (the sops key
  path, the `audio_input` ALSA device, fastfetch's asset path), so the config is
  **not relocatable**.
- Deferred known gaps: real microphone testing, `always` permission
  persistence, stale sessions carrying old `Conversations/` instructions,
  daemon route smoke tests. Don't assume these are done.
- The repo is consumed as a locked flake input: edits here are invisible to
  `rebuild-home` until `nix flake update asuna` runs in `~/nixos-config`.
