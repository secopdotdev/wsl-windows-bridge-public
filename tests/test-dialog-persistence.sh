#!/usr/bin/env bash
# Regression: JS dialogs must stay handleable while bin/win-chrome-watch runs (a Playwright-attached watcher auto-dismissed them in
# --isolated contexts). Starts the scrap Chrome under its own owner pid; needs Windows host + network (exit 77 = skip).
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P); repo="$here/.."; owner=$$
fails=0; chk() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fails=$((fails+1)); fi; }
ps -eo args | grep -q '^bash .*bin/win-chrome-watch' && { echo "SKIP: a watcher is already running (stop it or let its Chrome exit)"; exit 77; }
cleanup() { "$repo/bin/win-chrome-kill" --owner-pid "$owner" >/dev/null 2>&1; }
trap cleanup EXIT
start() { WIN_CHROME_WATCH=$1 "$repo/bin/win-chrome-ensure" --owner-pid "$owner" </dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["cdp_url"]) if d.get("ready") else sys.exit(1)'; }

url=$(start 1) || { echo "SKIP: scrap Chrome not available"; exit 77; }; sleep 3
chk "watcher (raw WebSocket) is running"            "pgrep -f 'chrome-slot-window.mjs watch' >/dev/null"
chk "isolated dialog still handleable after 5s"      "node $repo/tools/dialog-probe.mjs $url iso 5 2>&1 | tail -1 | grep -q 'OK(empty)'"
chk "default-context dialog handleable after 5s"     "node $repo/tools/dialog-probe.mjs $url def 5 2>&1 | tail -1 | grep -q 'OK(empty)'"
echo;[[ $fails -eq 0 ]] && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
