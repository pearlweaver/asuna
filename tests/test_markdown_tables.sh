#!/usr/bin/env bash
# Tests markdown table rendering in the web UI.
#
# Testable without a DOM: renderMarkdown returns out.join("") (a plain
# string), so it is extracted from the real source and called directly.
# No jsdom, no deps.
#
# (The daemon half of this suite - table speech - is gone: Asuna has no
# synthesized voice any more, see asuna_companion.clips.)
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
JS="$HERE/../ui/asuna-companion.js"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

pass=0; fail=0
ok()  { echo "  PASS  $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1"; echo "        $2"; fail=$((fail + 1)); }

# ---------------------------------------------------------------- extract JS
# renderMarkdown is defined at indent 4 and closes at indent 4; every nested
# block is deeper, so the first /^    }$/ after the definition is its end.
python3 - "$JS" "$WORK/render.js" <<'PY'
import sys
lines = open(sys.argv[1]).read().split("\n")
start = next(i for i, l in enumerate(lines) if l.strip() == "function renderMarkdown(text) {")
end = next(i for i in range(start + 1, len(lines)) if lines[i] == "    }")
body = "\n".join(lines[start:end + 1])
assert "return out.join" in body, "extraction missed the return"
open(sys.argv[2], "w").write(body + "\n")
print(f"  extracted renderMarkdown: {end - start + 1} lines")
PY

render() {  # render <markdown> -> html on stdout
  MD="$1" node -e '
    const fs = require("fs");
    const src = fs.readFileSync(process.argv[1], "utf8");
    const renderMarkdown = eval("(" + src + ")");
    process.stdout.write(renderMarkdown(process.env.MD));
  ' "$WORK/render.js"
}

contains() { grep -qF -- "$2" <<<"$1"; }

# ============================================================ RENDERER
echo
echo "=== renderer: a GFM table becomes a real <table> ==="
html=$(render '| Name | Qty |
| --- | --- |
| Apples | 3 |
| Pears | 7 |')
contains "$html" "<table" && ok "emits a <table>" || bad "emits a <table>" "got: ${html:0:120}"
contains "$html" "<th>Name</th>" && ok "header cells become <th>" || bad "header cells become <th>" "got: ${html:0:160}"
contains "$html" "<td>Apples</td>" && ok "body cells become <td>" || bad "body cells become <td>" "got: ${html:0:200}"
contains "$html" 'class="prose-table-wrap"' && ok "wrapped for horizontal scroll" || bad "wrapped for horizontal scroll" "no prose-table-wrap"

echo
echo "=== renderer: alignment is honoured ==="
html=$(render '| L | C | R |
| :--- | :---: | ---: |
| a | b | c |')
# Left is the HTML default, so the renderer omits the class for it rather than
# emitting a redundant prose-align-left. Assert that, not the class.
head_row=$(sed -n 's/.*<thead><tr>\(.*\)<\/tr>.*/\1/p' <<<"$html")
contains "$head_row" '<th>L</th>' && ok "left column carries no alignment class (it is the default)" \
  || bad "left column carries no alignment class (it is the default)" "head row: $head_row"
contains "$head_row" 'prose-align-center' && ok "center alignment" || bad "center alignment" "head row: $head_row"
contains "$head_row" 'prose-align-right' && ok "right alignment" || bad "right alignment" "head row: $head_row"
# Alignment must reach the body cells too, not just the header.
body_row=$(sed -n 's/.*<tbody><tr>\(.*\)<\/tr>.*/\1/p' <<<"$html")
contains "$body_row" 'prose-align-right' && ok "alignment is applied to body cells as well" \
  || bad "alignment is applied to body cells as well" "body row: $body_row"

echo
echo "=== renderer: inline formatting and escapes inside cells ==="
html=$(render '| A | B |
| --- | --- |
| **bold** | `code` |')
contains "$html" "<strong>bold</strong>" && ok "bold inside a cell renders" || bad "bold inside a cell renders" "got: ${html:0:200}"
contains "$html" "<code>code</code>" && ok "code inside a cell renders" || bad "code inside a cell renders" "got: ${html:0:200}"
html=$(render '| A |
| --- |
| x \| y |')
contains "$html" "x | y" && ok "escaped pipe stays a literal pipe" || bad "escaped pipe stays a literal pipe" "got: ${html:0:200}"
html=$(render 'A | B
--- | ---
1 | 2')
contains "$html" "<table" && ok "works without edge pipes" || bad "works without edge pipes" "got: ${html:0:160}"

echo
echo "=== renderer: a table inside a code block stays code ==="
html=$(render 'Here:

```
| Not | A table |
| --- | --- |
| x | y |
```')
contains "$html" "<pre" && ok "fenced block still renders as <pre>" || bad "fenced block still renders as <pre>" "got: ${html:0:160}"
contains "$html" "<table" && bad "no table is emitted inside a fence" "a <table> leaked out of the code block" \
  || ok "no table is emitted inside a fence"
html=$(render '    | Not | A table |
    | --- | --- |
    | x | y |')
contains "$html" "<table" && bad "indented code block is not read as a table" "a <table> leaked out" \
  || ok "indented code block is not read as a table"

echo
echo "=== renderer: pipes alone must not become a table ==="
html=$(render 'Use a | b | c for pipes.')
contains "$html" "<table" && bad "a single piped line is not a table" "got: ${html:0:120}" \
  || ok "a single piped line is not a table"
html=$(render '| a | b |
not a delimiter |')
contains "$html" "<table" && bad "a header with no delimiter row is not a table" "got: ${html:0:120}" \
  || ok "a header with no delimiter row is not a table"
html=$(render '| Name |
| --- |')
contains "$html" "<table" && ok "a header-only table (no body rows) still renders" \
  || bad "a header-only table (no body rows) still renders" "got: ${html:0:120}"

echo
echo "=== renderer: cell text is escaped, not injected ==="
html=$(render '| A |
| --- |
| <img src=x onerror=alert(1)> |')
contains "$html" "<img" && bad "raw HTML in a cell is escaped" "an <img> tag survived: ${html:0:160}" \
  || ok "raw HTML in a cell is escaped"

echo
echo "=================================="
echo "  $pass passed, $fail failed"
[ "$fail" = 0 ] || exit 1
