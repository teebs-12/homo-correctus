#!/bin/sh
# Homo Correctus: run all tests outside REAPER. Run from anywhere.
cd "$(dirname "$0")/.." || exit 1
LUA="${LUA:-$(command -v lua5.4 || echo "$HOME/.local/bin/lua5.4")}"
status=0
for t in tests/engine_test.lua tests/session_test.lua tests/waveview_test.lua tests/solo_test.lua; do
  if "$LUA" "$t" > /tmp/hc_test_out.txt 2>&1; then echo "ok   $t"; else echo "FAIL $t"; cat /tmp/hc_test_out.txt; status=1; fi
done
exit $status
