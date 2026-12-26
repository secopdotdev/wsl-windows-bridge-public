#!/usr/bin/env bash
# Proves the held-connection bypass of Chrome's per-connection Allow prompt, against the SCRAP Chrome (no prompt there; only the
# endpoint differs from real mode, via WIN_CHROME_REAL_HOLD_ENDPOINT). NOT proven here: the real Chrome's default context and
# long-idle keepalive across the portproxy; see docs/drive-windows-chrome-real.md.
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P); repo="$here/.."
hold="$repo/bin/win-chrome-real-hold"; wrap="$repo/bin/playwright-mcp-windows"; probe="$repo/tools/browser-real-agent/probe-cookies.mjs"
fails=0
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fails=$((fails+1)); fi; }
nocheck() { if eval "$2"; then echo "FAIL $1 (wrong input accepted)"; fails=$((fails+1)); else echo "PASS $1"; fi; }
k1=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n'); k2=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n'); k3=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n'); k4=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
uid=$(id -u)
cleanup() { for k in $k1 $k2 $k3 $k4; do "$hold" stop "$k" >/dev/null 2>&1; rm -rf -- "/tmp/pwh-$uid-$k"; done; "$repo/bin/win-chrome-kill" --owner-pid $$ >/dev/null 2>&1; }
trap cleanup EXIT

cdp=$("$repo/bin/win-chrome-ensure" --owner-pid $$ </dev/null | jq -er 'select(.ready) | .cdp_url') || { echo "FAIL scrap chrome not ready"; exit 1; }
export WIN_CHROME_REAL_HOLD_ENDPOINT="$cdp"
# seed a marker cookie in the scrap Chrome's default context (a separate, prompt-free CDP connection)
node --input-type=module -e "
import { chromium } from '$repo/node_modules/playwright-core/index.mjs';
const b = await chromium.connectOverCDP('$cdp'); await b.contexts()[0].addCookies([{name:'heldmarker',value:'1',url:'https://example.com/'}]); await b.close();" || { echo "FAIL seed"; exit 1; }

# --- input validation
nocheck "bad key rejected"                    "$hold ensure nothex >/dev/null 2>&1"
nocheck "unknown subcommand rejected"         "$hold frob $k1 >/dev/null 2>&1"
nocheck "wrapper: --hold without --mode real rejected"  "$wrap --hold $k1 >/dev/null 2>&1"
nocheck "wrapper: bad hold key rejected"      "$wrap --mode real --hold zz >/dev/null 2>&1"
nocheck "wrapper: unknown arg rejected"       "$wrap --bogus >/dev/null 2>&1"
mkdir -m 755 "/tmp/pwh-$uid-$k4"
nocheck "state dir with mode 755 refused"     "$hold ensure $k4 >/dev/null 2>&1"
rm -rf -- "/tmp/pwh-$uid-$k4"

# --- status before; ensure; reuse
check "status: nothing running"               "jq -e '.running|not' <<<\"\$($hold status $k1)\" >/dev/null"
e1=$("$hold" ensure "$k1"); p1=$(jq -r .holder_pid <<<"$e1")
check "ensure: ready with socket dir"         "jq -e '.ready and (.sockets_dir|test(\"^/tmp/pwh-\"))' <<<'$e1' >/dev/null"
check "state dir is 0700, owned by me"        "[[ \$(stat -c '%u %a' /tmp/pwh-$uid-$k1) == '$uid 700' ]]"
check "second ensure reuses the same holder"  "[[ \$($hold ensure $k1 | jq -r .holder_pid) == $p1 ]]"

# --- wrapper sessions attach through the holder: same context, no own CDP connection
sess() { node "$probe" "$wrap" --mode real --hold "$k1"; }
r1=$(sess); r2=$(sess)
check "session 1 sees the held context's cookie" "jq -e '.tools==25 and (.cookies|contains(\"heldmarker\"))' <<<'$r1' >/dev/null"
check "session 2 (new MCP process) too, no re-approval" "jq -e '.tools==25 and (.cookies|contains(\"heldmarker\"))' <<<'$r2' >/dev/null"
check "holder unchanged across sessions"      "[[ \$($hold ensure $k1 | jq -r .holder_pid) == $p1 ]]"
HOLD_MS=4000 node "$probe" "$wrap" --mode real --hold "$k1" >/dev/null & sp=$!; sleep 3
args=$(ps -eo args | grep -F -- "--endpoint real-$k1" | grep -v grep)
check "MCP runs with --endpoint real-$k1"     "[[ -n '$args' ]]"
nocheck "MCP has NO --cdp-endpoint (opens no Chrome connection)" "grep -q -- '--cdp-endpoint' <<<'$args'"
wait $sp

# --- stop / restart / crash
"$hold" stop "$k1" >/dev/null
check "stop: not ready, socket gone"          "jq -e '.ready|not' <<<\"\$($hold status $k1)\" >/dev/null && ! compgen -G '/tmp/pwh-$uid-$k1/s/browser/*' >/dev/null"
e2=$("$hold" ensure "$k1"); p2=$(jq -r .holder_pid <<<"$e2")
check "ensure after stop starts a new holder" "[[ -n $p2 && $p2 != $p1 ]]"
kill -9 "$p2"; sleep 0.5
check "status after kill -9: not ready"       "jq -e '.ready|not' <<<\"\$($hold status $k1)\" >/dev/null"
e3=$("$hold" ensure "$k1")
check "ensure after kill -9 recovers"         "jq -e '.ready and .holder_pid != $p2' <<<'$e3' >/dev/null"

# --- concurrent ensures start exactly one holder
for i in 1 2 3; do "$hold" ensure "$k2" > "/tmp/pwh-test-$$-$i" & done; wait
n=$(cat /tmp/pwh-test-$$-[123] | jq -r .holder_pid | sort -u | wc -l); rm -f /tmp/pwh-test-$$-[123]
check "3 concurrent ensures -> one holder"    "[[ $n -eq 1 ]]"
nh=$(pgrep -fc "holder.mjs .* real-$k2") ; check "exactly one holder process for the key" "[[ $nh -eq 1 ]]"

# --- idle TTL: ends an idle holder, but a live session's stamp refresh keeps it
WIN_CHROME_REAL_HOLD_TTL=3 HOLDER_TICK_MS=500 "$hold" ensure "$k3" >/dev/null; sleep 6
check "idle past TTL: holder exits and cleans up" "jq -e '.running|not' <<<\"\$($hold status $k3)\" >/dev/null && ! compgen -G '/tmp/pwh-$uid-$k3/s/*' >/dev/null"
WIN_CHROME_REAL_HOLD_TTL=3 HOLDER_TICK_MS=500 "$hold" ensure "$k3" >/dev/null
WIN_CHROME_REAL_HOLD_TTL=3 WIN_CHROME_REAL_HOLD_REFRESH=1 HOLD_MS=7000 node "$probe" "$wrap" --mode real --hold "$k3" >/dev/null; 
# HOLDER_TICK_MS/TTL only matter to the holder started above; the session ran 7 s (> TTL) refreshing the stamp
check "active session keeps holder alive past TTL" "jq -e '.running' <<<\"\$($hold status $k3)\" >/dev/null"
sleep 6
check "...and it expires once the session ends" "jq -e '.running|not' <<<\"\$($hold status $k3)\" >/dev/null"

# --- connect failure: no zombie holder, wrapper fails fast and clearly
k5=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
t0=$SECONDS
o=$(WIN_CHROME_REAL_HOLD_ENDPOINT=http://127.0.0.1:1 "$hold" ensure "$k5" --wait 15); rc=$?
check "dead endpoint: ready:false holder_exited, nonzero" "[[ $rc -ne 0 ]] && jq -e '.ready==false and .reason==\"holder_exited\"' <<<'$o' >/dev/null"
check "dead endpoint: no holder left, fast"   "! pgrep -f 'holder.mjs .* real-$k5' >/dev/null && (( SECONDS - t0 < 15 ))"
w=$(WIN_CHROME_REAL_HOLD_ENDPOINT=http://127.0.0.1:1 WIN_CHROME_REAL_HOLD_WAIT=10 "$wrap" --mode real --hold "$k5" 2>&1 </dev/null); wrc=$?
check "wrapper exits nonzero with the envelope" "[[ $wrc -ne 0 ]] && grep -q holder_exited <<<'$w'"
"$hold" stop "$k5" >/dev/null; rm -rf -- "/tmp/pwh-$uid-$k5"
echo "fails=$fails"; exit $((fails>0))
