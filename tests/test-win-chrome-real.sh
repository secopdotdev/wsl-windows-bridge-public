#!/usr/bin/env bash
# Tests bin/win-chrome-real. Needs the operator's real Chrome up with chrome://inspect remote debugging
# enabled and scripts/setup-windows-chrome-real-portproxy.ps1 applied (case 1 is the live end-to-end check).
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
bin="$here/../bin/win-chrome-real"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fails=0
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fails=$((fails+1)); fi; }

# 1. right input: live real Chrome -> ready + ws_url
out=$("$bin" --no-launch); rc=$?
check "live: exit 0"           "[[ $rc -eq 0 ]]"
check "live: ready+ws_url"     "jq -e '.ready==true and .mode==\"real\" and (.ws_url|test(\"^ws://(localhost|[0-9.]+):[0-9]+/devtools/browser/\"))' <<<'$out' >/dev/null"

# 2. empty input: no DevToolsActivePort and --no-launch -> not ready, distinct reason
out=$(WIN_CHROME_REAL_APF="$tmp/missing" "$bin" --no-launch); rc=$?
check "missing file: exit nonzero" "[[ $rc -ne 0 ]]"
check "missing file: reason"       "jq -e '.ready==false and .reason==\"no_devtools_active_port\"' <<<'$out' >/dev/null"

# 3. wrong input: file points at a closed port -> NAT: bridge_unreachable, mirrored: chrome_not_serving
printf '9999\n/devtools/browser/x\n' > "$tmp/apf"
out=$(WIN_CHROME_REAL_APF="$tmp/apf" "$bin" --no-launch); rc=$?
check "closed port: exit nonzero" "[[ $rc -ne 0 ]]"
want=bridge_unreachable; [[ $(/usr/bin/wslinfo --networking-mode) == mirrored ]] && want=chrome_not_serving
check "closed port: reason"       "jq -e '.ready==false and .reason==\"$want\"' <<<'$out' >/dev/null"

# 3b. Chrome open but debug server "off" (simulated by a missing file) and no --no-launch: must refuse, never launch or kill
out=$(WIN_CHROME_REAL_APF="$tmp/missing" "$bin" 2>/dev/null); rc=$?
check "running w/o server: exit nonzero" "[[ $rc -ne 0 ]]"
check "running w/o server: reason"       "jq -e '.ready==false and .reason==\"chrome_running_without_debug\"' <<<'$out' >/dev/null"

# 4. bad flag
"$bin" --bogus >/dev/null 2>&1; check "bad flag: exit 64" "[[ $? -eq 64 ]]"

(( fails == 0 )) && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
