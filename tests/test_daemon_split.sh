#!/usr/bin/env bash
# Architecture test for the daemon split.
#
# The daemon is being moved out of one file into daemon/perla_companion/. This
# test is what keeps a series of "extract module X" commits honest:
#
#   1. EXPECTED pins a few sentinel definitions to the module that owns them,
#      so a later task cannot quietly move (or lose) them.
#   2. Every top-level definition must appear EXACTLY ONCE across the package.
#      A split that copies a function instead of moving it leaves two copies
#      that drift apart; this fails on the duplicate, not months later.
#   3. Relative imports may only follow ALLOWED_IMPORTS edges, which encodes
#      the layering: a low-level module must not reach up into the web layer
#      just because the import happens to work at runtime.
#   4. `import perla_companion` must succeed with PYTHONPATH=daemon, which is
#      the launcher's half of the contract and catches a module that only
#      imports when the cwd happens to contain the package.
#
# EXPECTED and ALLOWED_IMPORTS grow as modules are extracted. An empty
# ALLOWED_IMPORTS entry means "this module has no relative imports at all".
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

exec python3 - "$REPO" <<'PY'
import ast
import os
import subprocess
import sys
from pathlib import Path

repo = Path(sys.argv[1])
pkg = repo / "daemon" / "perla_companion"

EXPECTED = {"daemon": ["CompanionHandler", "main"]}
ALLOWED_IMPORTS = {"daemon": []}

failures = 0


def check(good, name, detail=""):
    global failures
    if good:
        print(f"PASS {name}")
    else:
        failures += 1
        print(f"FAIL {name}" + (f" {detail}" if detail else ""))


modules = {}
for path in sorted(pkg.glob("*.py")):
    if path.name == "__init__.py":
        continue
    modules[path.stem] = ast.parse(path.read_text(), filename=str(path))


def top_level_defs(tree):
    for node in tree.body:
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            yield node


# 1. Each sentinel is defined at the top level of the module that owns it.
for module, sentinels in EXPECTED.items():
    tree = modules.get(module)
    if tree is None:
        check(False, f"module {module} exists", f"{module}.py is missing")
        continue
    defined = {node.name for node in top_level_defs(tree)}
    for sentinel in sentinels:
        check(sentinel in defined, f"{sentinel} is defined in {module}.py")

# 2. No top-level definition exists in two modules (or twice in one).
owners = {}
for module, tree in modules.items():
    for node in top_level_defs(tree):
        owners.setdefault(node.name, []).append(module)
for name, where in sorted(owners.items()):
    check(len(where) == 1, f"top-level definition {name} appears exactly once",
          f"defined in: {', '.join(where)}")

# 3. Relative imports stay inside the allowed edges for their module.
for module, tree in modules.items():
    allowed = set(ALLOWED_IMPORTS.get(module, []))
    for node in ast.walk(tree):
        if not isinstance(node, ast.ImportFrom) or not node.level:
            continue
        targets = [node.module] if node.module else [a.name for a in node.names]
        for target in targets:
            root = target.split(".")[0]
            check(root in allowed, f"{module}.py may import .{root}",
                  f"allowed from {module}: {sorted(allowed) or 'none'}")

# 4. The package imports with PYTHONPATH=daemon (bytecode off so the check does
# not leave __pycache__ in the working tree).
env = dict(os.environ, PYTHONPATH="daemon", PYTHONDONTWRITEBYTECODE="1")
proc = subprocess.run([sys.executable, "-c", "import perla_companion"],
                      cwd=repo, env=env, capture_output=True, text=True)
check(proc.returncode == 0, "import perla_companion succeeds with PYTHONPATH=daemon",
      proc.stderr.strip())

print(f"\n{len(modules)} module(s) checked")
sys.exit(1 if failures else 0)
PY
