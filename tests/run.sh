#!/usr/bin/env bash
# Tests LibExfiltrator outside the game:
#  1. the library as addon code in a Lua with WoW's taint and secret values (elune with secret-value support; under
#     plain Lua 5.1 nothing is secret), with stubbed frames: preview, export, queued exports
#  2. what it drew, against the decoder's model of the same test capture, and its plain-text export
#  3. the decoder on rendered pages of that capture
# Usage: tests/run.sh   (LUA51=... for the Lua, default lua5.1; PYTHON=... for a Python with Pillow, default python3)
set -euo pipefail
cd "$(dirname "$0")/.."
LUA51="${LUA51:-lua5.1}"
PYTHON="${PYTHON:-python3}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
for config in "1920 1080 500" "1717 931 15000" "1280 720 50"; do
	set -- $config
	"$LUA51" tests/harness.lua "$work/dump.txt" "$1" "$2" "export $3" | tail -1
	"$PYTHON" tests/compare.py "$work/dump.txt" "$1" "$2" "$3"
	python3 -I tests/check_plain.py "$work/dump.txt" "$3"
done
"$PYTHON" tools/decode.py --render "$work/pages" 1717x931 15000 52
"$PYTHON" tools/decode.py --test "$work"/pages/*.png
# the decoder refuses pages of two captures, and prints nothing of an incomplete capture unless asked to
"$PYTHON" tools/decode.py --render "$work/other" 1717x931 50 52 sim2 >/dev/null
if "$PYTHON" tools/decode.py "$work/pages/page1.png" "$work/other/page1.png" >"$work/out" 2>"$work/err"; then
	echo "pages of two captures were decoded as one"; exit 1
fi
grep -q "2 captures" "$work/err" && [[ ! -s "$work/out" ]] || { echo "pages of two captures: wrong message or output"; cat "$work/err"; exit 1; }
if "$PYTHON" tools/decode.py "$work/pages/page1.png" >"$work/out" 2>"$work/err"; then
	echo "an incomplete capture was decoded without complaint"; exit 1
fi
[[ ! -s "$work/out" ]] || { echo "an incomplete capture printed records"; exit 1; }
"$PYTHON" tools/decode.py --partial "$work/pages/page1.png" >"$work/out" 2>/dev/null || true
[[ -s "$work/out" ]] || { echo "--partial printed nothing"; exit 1; }
echo "decoder: refuses two captures, prints an incomplete one only with --partial"
echo "all tests passed"
