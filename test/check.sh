#!/usr/bin/env bash
# Type-checks window.luau, runs the tests against a fake Tern and checks CHANGELOG.md.
# Needs luau and luau-lsp: on PATH, at $LUAU_LSP, or in ~/.cache/luau-lsp/.
set -euo pipefail
cd "$(dirname "$0")/.."

lsp=${LUAU_LSP:-$(command -v luau-lsp || echo "$HOME/.cache/luau-lsp/luau-lsp")}
[ -x "$lsp" ] || { echo "luau-lsp not found (set LUAU_LSP or install it to ~/.cache/luau-lsp/)" >&2; exit 1; }

echo "== type check"
# luau-lsp's new solver rejects types/tern.d.luau ("Recursive type being used with different
# parameters") and then knows no `tern` at all, so the check runs on the old solver.
rc=0
out=$("$lsp" analyze --platform=standard --flag:LuauSolverV2=false --definitions=@tern=types/tern.d.luau window.luau 2>&1) || rc=$?
diagnostics=$(printf '%s\n' "$out" | grep -v '^\[INFO\]' || true)
loaded=$(printf '%s\n' "$out" | grep -c '^\[INFO\] Loading definitions file: @tern' || true)
if [ "$loaded" -ne 1 ] || [ "$rc" -ne 0 ] || [ -n "$diagnostics" ]; then
	printf '%s\n' "$out"
	echo "luau-lsp exited $rc" >&2
	exit 1
fi
echo "ok"

echo "== tests"
luau test/run.luau -a "$(cat window.luau)" "$(cat plugin.toml)"

echo "== changelog"
# Every release heading `## X.Y.Z (date)` has notes (a line besides `###` headings), and
# `## Unreleased` exists: release.yml publishes a tag's notes from its section.
awk '
	function close_section() {
		if (version != "" && !body) { print "CHANGELOG.md: no notes under ## " version; bad = 1 }
		version = ""; body = 0
	}
	/^## / { close_section() }
	/^## Unreleased$/ { unreleased = 1; next }
	/^## [0-9]+\.[0-9]+\.[0-9]+ \(/ { version = $2; next }
	/^## / { print "CHANGELOG.md: not `## X.Y.Z (date)` or `## Unreleased`: " $0; bad = 1; next }
	version != "" && /[^[:space:]]/ && !/^###/ { body = 1 }
	END {
		close_section()
		if (!unreleased) { print "CHANGELOG.md: no ## Unreleased section"; bad = 1 }
		exit bad
	}
' CHANGELOG.md
echo "ok"
