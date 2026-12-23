#!/usr/bin/env bash
# Audits the Nix source tree: every `source = ...;` in a Nix file must
# resolve to a file that exists, and the source directories the deployment
# reads from must be present.
#
# Paths are resolved relative to EACH NIX FILE's own directory on purpose:
# asuna.nix lives in nix/ and refers to its siblings as ../ui/..., so a
# repo-root-relative check would silently pass for the wrong reason.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

exec python3 - "$REPO" <<'PY'
import re
import sys
from pathlib import Path

repo = Path(sys.argv[1])
failures = 0


def check(good, name, detail=""):
    global failures
    if good:
        print(f"PASS {name}")
    else:
        failures += 1
        print(f"FAIL {name}" + (f" {detail}" if detail else ""))


# Root-level Nix files plus everything under nix/ (asuna.nix lives there).
nix_files = sorted(repo.glob("*.nix"))
nix_dir = repo / "nix"
if nix_dir.is_dir():
    nix_files += sorted(nix_dir.rglob("*.nix"))

# `source = ./...` and `source = ../...`: resolve each against the Nix file
# that contains it, never against the repo root.
source_re = re.compile(r"source\s*=\s*((?:\.\.?/)[^;\s]+)\s*;")
audited = 0
for nix_file in nix_files:
    text = nix_file.read_text()
    for match in source_re.finditer(text):
        audited += 1
        rel = match.group(1)
        target = nix_file.parent / rel
        check(target.exists(), f"{nix_file.relative_to(repo)}: source = {rel}",
              f"-> {target} does not exist")

# A regex that matched nothing would make the audit above vacuously green.
check(audited > 0, "found at least one `source = ...;` to audit",
      "the regex matched nothing, so the source audit checked nothing")

# Deployment targets are a contract with the rest of the machine: systemd
# units, the client script, the MCP wrappers and the UI all reference these
# exact paths, so renaming or dropping one breaks something outside this
# repo. Check them by name in asuna.nix, independently of the source audit.
asuna_nix = repo / "nix" / "asuna.nix"
declared = asuna_nix.read_text() if asuna_nix.is_file() else ""
for target in (
    ".local/bin/asuna-companion",
    ".local/bin/asuna-textify.py",
    ".local/bin/asuna-rvc-server",
    ".config/asuna/asuna-companion.html",
    ".config/asuna/persona.md",
    ".config/asuna/AGENTS.md",
    ".config/asuna/tier2-instructions.md",
    ".config/asuna/asuna.jpg",
    ".config/asuna/avatar/index.html",
    ".config/asuna/avatar/avatar.js",
    ".config/asuna/avatar/avatar.css",
    ".config/asuna/avatar/asuna.vrm",
    ".local/lib/asuna/asuna_companion",
    ".local/lib/asuna/asuna_rvc",
):
    check(f'home.file."{target}"' in declared,
          f"deployment target {target} is still declared")

for expected in ("nix", "ui", "prompts", "mcp", "tools", "client"):
    check((repo / expected).is_dir(), f"source directory {expected}/ exists")

check((repo / "flake.nix").is_file(), "flake.nix exists at the repo root")

# The root is the front door, not a dumping ground: flake.nix, README.md,
# LICENSE, and directories like docs/. Anything else with a source-file
# extension belongs in a subdirectory.
root_allowed = {"flake.nix", "README.md"}
root_source_suffixes = (".sh", ".md", ".nix", ".html", ".css", ".js", ".jpg", ".py")
stray = sorted(
    entry.name
    for entry in repo.iterdir()
    if entry.is_file()
    and entry.suffix in root_source_suffixes
    and entry.name not in root_allowed
)
check(not stray, "repo root has no stray source files",
      f"move these into a subdirectory: {', '.join(stray)}")

print(f"\n{audited} source path(s) audited")
sys.exit(1 if failures else 0)
PY
