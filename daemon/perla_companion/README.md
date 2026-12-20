# perla_companion

The Perla daemon, split by domain. `daemon/perla-companion.py` is the thin
launcher: it puts `~/.local/lib/perla` on `sys.path`, points
`PERLA_TEXTIFY_PATH` at its sibling `perla-textify.py`, and calls
`perla_companion.main.main()`. `__init__.py` stays empty on purpose — the
package has no aggregate API of its own.

## Module ownership

| Module | Owns |
|---|---|
| `config` | Every env-derived constant, path and default (`PORT`, model, voice, vault, files dirs, OpenCode ports/auth, timeout knobs) |
| `auth` | Secret loading, mutable token globals, SIGHUP reload, `SessionTokenStore` |
| `sessions` | `SessionManager`, server spawn/health, per-tier session cache |
| `turns` | `_Turn`, turn registry, worker/await/finalize, question and permission polling and auto-dismiss, interrupt, `_parse_message_response`, `run_opencode_turn` |
| `uploads` | Image, text and document decoding, extension tables, `format_text_attachments`, `attachment_manifest_line`, `build_opencode_body` |
| `speech` | `speech_text` and its markdown helpers, TTS transport, `speak_locally`, `transcribe_audio` |
| `transfer` | `send_file` search/staging/list, the last-staged tracker |
| `drive` | Every `drive_*` helper and the exclusion boundary |
| `system` | Screen lock/screenshot, desktop-file resolution, system actions, scoped commands, service helpers |
| `history` | `log_request`, history file parsing and day listing, memory-mismatch logging |
| `reminders` | Read-only reminder view and reminder mutations |
| `conversation` | `process_message` and the small intent predicates around it |
| `web` | `CompanionHandler` |
| `main` | Cleanup threads, server construction, `main()` |

## Layering rule

Imports point only downward: a module may import a module below it in the
dependency order, never one above it, and never the launcher. `config` is the
bottom layer; the domain modules sit on it; `turns` builds on
`sessions`/`uploads`/`transfer`; `conversation` orchestrates the domain
modules; `web` is the top of the graph (the handler routes into every domain);
`main` only wires `web` to the server.

The exact allowed edges are `ALLOWED_IMPORTS` in
`tests/test_daemon_split.sh` — that list, not this paragraph, is the source of
truth. Add an edge there deliberately, not because an import happened to work
at runtime.

Mutable globals (`LOCAL_TOKEN`, `ELEVATE_TOKEN`, `session_mgr`, `_turns`) are
read through their module (`auth.LOCAL_TOKEN`, `sessions.session_mgr`), never
imported by value, so a SIGHUP reload or a new turn is visible everywhere.
