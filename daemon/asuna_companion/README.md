# asuna_companion

The Asuna daemon, split by domain. `daemon/asuna-companion.py` is the thin
launcher: it puts `~/.local/lib/asuna` on `sys.path`, points
`ASUNA_TEXTIFY_PATH` at its sibling `asuna-textify.py`, and calls
`asuna_companion.main.main()`. `__init__.py` stays empty on purpose — the
package has no aggregate API of its own.

## Module ownership

| Module | Owns |
|---|---|
| `config` | Every env-derived constant, path and default (`PORT`, model, clips dir, vault, files dirs, OpenCode ports/auth, timeout knobs) |
| `settings` | The runtime settings overlay (`RuntimeSettings`, `runtime_settings`): validated, atomically persisted values the app edits via `/api/settings`; the env values stay the defaults |
| `auth` | Secret loading, mutable token globals, SIGHUP reload, `SessionTokenStore` |
| `sessions` | `SessionManager`, server spawn/health, per-tier session cache |
| `turns` | `_Turn`, turn registry, worker/await/finalize, question and permission polling and auto-dismiss, interrupt, `_parse_message_response`, `run_opencode_turn` |
| `uploads` | Image, text and document decoding, extension tables, `format_text_attachments`, `attachment_manifest_line`, `build_opencode_body` |
| `clips` | The recorded voice catalog: index loading/validation, reaction-tag map, `resolve`, `clip_path`, `extract_reaction` |
| `speech` | `transcribe_audio` and the whisper transcript cleaning |
| `transfer` | `send_file` search/staging/list, the last-staged tracker |
| `drive` | Every `drive_*` helper and the exclusion boundary |
| `system` | Screen lock/screenshot, desktop-file resolution, system actions, scoped commands, service helpers |
| `history` | `log_request`, history file parsing and day listing, memory-mismatch logging |
| `morning` | The 07:30 greeting's prompt, offline fallback and catch-up policy (the job in tools/asuna-morning.py delivers it) |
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
