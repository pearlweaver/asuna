#!/usr/bin/env bash
# Guards HOW the persona reaches the model.
#
# THE BUG. Both tiers passed builtins.readFile output into OpenCode's
# `instructions` list. That key takes PATHS (or globs/URLs), not text: every
# entry is resolved as a path pattern, so a 17KB prompt matched nothing and
# was skipped silently. The model saw the stock OpenCode prompt instead of
# Perla's, with no warning anywhere.
#
# The second half: agent.perla was never selected (no default_agent), so its
# permission block was dead config. Selecting it makes the agent's
# `bash: deny` active, which strips bash from the tool list and trips the Zen
# free-tier 403 documented in perla.nix. Both the top-level and the agent
# block must therefore keep bash at "ask".
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$HERE/.."
NIX="$REPO/nix/perla.nix"
T2="$REPO/nix/opencode-t2-config.nix"
AGENT="$REPO/prompts/perla-agent.md"

pass=0; fail=0
ok()  { echo "  PASS  $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1"; echo "        $2"; fail=$((fail + 1)); }

echo "=== 1. the configs reference installed files, and select the agent ==="
facts=$(python3 - "$NIX" "$T2" "$AGENT" <<'PY'
import re, sys
nix, t2, agent = [open(p).read() for p in sys.argv[1:]]

def delimited_after(text, marker, open_ch, close_ch):
    """The delimited block starting at the first open_ch after marker."""
    i = text.find(marker)
    if i < 0:
        return None
    j = text.find(open_ch, i)
    if j < 0:
        return None
    depth = 0
    for k in range(j, len(text)):
        if text[k] == open_ch:
            depth += 1
        elif text[k] == close_ch:
            depth -= 1
            if depth == 0:
                return text[j:k + 1]
    return None

def block_after(text, marker):
    return delimited_after(text, marker, "{", "}")

def list_after(text, marker):
    return delimited_after(text, marker, "[", "]")

def emit(name, good):
    print(("yes" if good else "no ") + "\t" + name)

t1 = block_after(nix, 'xdg.configFile."opencode/opencode-t1.json"')
emit("the Tier 1 config block is present in perla.nix", t1 is not None)
t1 = t1 or ""

emit("Tier 1 selects the perla agent (default_agent)",
     re.search(r'default_agent\s*=\s*"perla"', t1) is not None)

instr = list_after(t1, "instructions = [") or ""
emit("Tier 1 instructions entries are paths, not inline text",
     "builtins.readFile" not in instr)
emit("Tier 1 lists the installed persona path",
     "cfg.persona_prompt" in instr)
emit("Tier 1 lists the installed AGENTS.md path",
     ".config/perla/AGENTS.md" in instr)

perla = block_after(block_after(t1, "agent = {") or "", "perla = {") or ""
perm = block_after(perla, "permission = {") or ""
m = re.search(r'bash\s*=\s*"([^"]+)"', perm)
emit("the perla agent's bash permission keeps the tool (ask)",
     bool(m) and m.group(1) == "ask")

frontmatter = agent.split("---", 2)[1] if agent.startswith("---") else ""
m = re.search(r'^\s*bash:\s*(\S+)', frontmatter, re.M)
emit("perla-agent.md's bash permission is ask",
     bool(m) and m.group(1) == "ask")

tier2 = block_after(nix, 'home.file.".config/perla/tier2-instructions.md"') or ""
emit("tier2-instructions.md is installed by perla.nix", bool(tier2))
emit("tier2-instructions.md carries the Full Mode rules",
     "File handling (Full Mode)" in tier2)
emit("tier2-instructions.md has files_dir filled in",
     "cfg.files_dir" in tier2 and "filesDir" not in tier2)

t2instr = list_after(t2, "instructions = [") or ""
emit("Tier 2 instructions entries are paths, not inline text",
     "builtins.readFile" not in t2instr)
emit("Tier 2 lists the installed persona path",
     ".config/perla/persona.md" in t2instr)
emit("Tier 2 lists the installed tier2-instructions.md path",
     ".config/perla/tier2-instructions.md" in t2instr)
PY
)
tab=$'\t'
while IFS="$tab" read -r good name; do
  [ -n "$name" ] || continue
  [ "$good" = "yes" ] && ok "$name" || bad "$name" "assertion failed"
done <<<"$facts"

echo
echo "=== 2. the generated Tier 2 JSON carries paths (skipped without nix) ==="
if command -v nix-instantiate >/dev/null 2>&1; then
  # The expression evaluates to a JSON string, so --json encodes it twice:
  # json.loads once gives the config text, twice gives the attrset.
  generated=$(nix-instantiate --eval --strict --json -E \
    "(import $T2 { homeDirectory = \"/home/u\"; model = \"m\"; })" 2>/dev/null \
    | python3 -c '
import json, sys
try:
    cfg = json.loads(json.load(sys.stdin))
except Exception:
    print("bad"); raise SystemExit
want = ["/home/u/.config/perla/persona.md",
        "/home/u/.config/perla/tier2-instructions.md"]
print("yes" if cfg.get("instructions") == want else "no")
')
  [ "$generated" = "yes" ] \
    && ok "the evaluated Tier 2 config lists the two installed paths" \
    || bad "the evaluated Tier 2 config lists the two installed paths" \
           "got: $generated"
else
  echo "  SKIP  nix-instantiate not available"
fi

echo
echo "=================================="
echo "  $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
