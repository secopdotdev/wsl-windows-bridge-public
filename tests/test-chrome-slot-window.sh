#!/usr/bin/env bash
# Proves tools/chrome-slot-window.mjs against the live scrap Chrome (:19222). Opens/closes only its own test-owner contexts, but `heal`
# adopts the default (non-owner) window into a free slot, so that window ends the run parked in slot 5.
# Ground truth = Win32 DWM *visible* frame rects (tools/win-chrome-windows.ps1), not Chrome's self-report. Tolerance: 1 px (DIP->px rounding).
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P); repo=$here/..
U=http://$("$repo/bin/resolve-windows-host" | jq -r .windows_target):19222
export SLOTS_DIR=$(mktemp -d); N="node $repo/tools/chrome-slot-window.mjs"; fails=0
ok() { printf 'PASS %s\n' "$1"; }; bad() { printf 'FAIL %s\n' "$1"; fails=$((fails+1)); }
# expected visible frames: contiguous thirds of each portrait monitor, outer edges ON the monitor edges
S1="-4320,-3116,-2160,-1836"; S2="-2160,-3116,0,-1836"; S3="-4320,-1836,-2160,-556"; S4="-2160,-1836,0,-556"; S5="-4320,-556,-2160,724"; S6="-2160,-556,0,724"
vis() { "$repo/bin/win-pwsh" -Command "$(cat "$repo/tools/win-chrome-windows.ps1")" | jq -r .stdout | sed -n 's/.*visible=\([-0-9,]*\) inset.*/\1/p'; }
has() {  # has <L,T,R,B>: some visible frame within 1 px on every edge
  vis | awk -F, -v w="$1" 'BEGIN{split(w,e,",")} {d=0; for(i=1;i<=4;i++){x=$i-e[i]; if(x<0)x=-x; if(x>1)d=1} if(!d){f=1}} END{exit !f}'; }
mv() { node -e "import('$repo/node_modules/playwright-core/index.mjs').then(async({chromium})=>{const b=await chromium.connectOverCDP('$U');const s=await b.newBrowserCDPSession();
  const e=JSON.parse(require('fs').readFileSync('$SLOTS_DIR/$1.json'));const m='$2';
  await s.send('Browser.setWindowBounds',{windowId:e.windowId,bounds:m==='min'?{windowState:'minimized'}:{left:+m,top:+'${3:-0}',width:900,height:600,windowState:'normal'}});await b.close()})"; }
cleanup() { for f in "$SLOTS_DIR"/*.json; do [[ -e $f ]] && ! grep -q '"contextId":"default"' "$f" && $N close "$U" "$(basename "$f" .json)" >/dev/null 2>&1; done; rm -rf "$SLOTS_DIR"; }
trap cleanup EXIT
curl -s -m 3 -o /dev/null "$U/json/version" || { echo "SKIP: scrap Chrome not up at $U"; exit 77; }
# bin/win-chrome-ensure starts bin/win-chrome-watch; it heals the same windows from its own state dir and would fight this test's SLOTS_DIR.
# It exits by itself when the last owner is gone, or stop it (ensure restarts it): pkill -f '^bash .*bin/win-chrome-watch'
if ps -eo args | grep -q '^bash .*bin/win-chrome-watch'; then echo "SKIP: bin/win-chrome-watch is running (would race this test); stop it first: pkill -f '^bash .*bin/win-chrome-watch'"; exit 77; fi
# preflight: park every existing (default-context) window mid-primary so a leftover slot placement cannot fake a result
node -e "import('$repo/node_modules/playwright-core/index.mjs').then(async({chromium})=>{const b=await chromium.connectOverCDP('$U');const s=await b.newBrowserCDPSession();
  for(const t of (await s.send('Target.getTargets')).targetInfos.filter(t=>t.type==='page')){const {windowId}=await s.send('Browser.getWindowForTarget',{targetId:t.targetId});
  await s.send('Browser.setWindowBounds',{windowId,bounds:{left:100,top:100,width:900,height:600,windowState:'normal'}})}await b.close()})"
slot() { $N open "$U" "$1" | jq -r .slot; }

a=$(slot tA); b=$(slot tB); c=$(slot tC); d=$(slot tD)
[[ "$a $b $c $d" == "1 2 3 4" ]] && ok "four owners -> slots 1 2 3 4" || bad "slots were: $a $b $c $d"
n=0; for w in "$S1" "$S2" "$S3" "$S4"; do n=$((n+1)); has "$w" && ok "slot $n visible frame $w (full monitor edge, contiguous rows)" || bad "slot $n not at $w"; done
$N open "$U" tA >/dev/null 2>&1 && bad "duplicate owner accepted" || ok "duplicate owner rejected"
$N close "$U" tB >/dev/null; e=$(slot tE); [[ $e == 2 ]] && ok "freed slot 2 reused (FIFO)" || bad "reuse gave slot $e"
$N list "$U" | jq -e 'map(.owner)|contains(["tA","tC","tD","tE"])' >/dev/null && ok "other owners survive one owner's close" || bad "owners lost"

# self-heal: moved / minimized windows are detected and put back; Chrome's saved placement cannot stick
mv tA 100 100; sleep 1; has "$S1" && bad "setup: tA did not move" || ok "setup: tA moved off slot 1"
$N heal "$U" >/dev/null; sleep 1; has "$S1" && ok "heal restored tA to slot 1" || bad "tA not restored"
mv tD min; sleep 1; $N heal "$U" >/dev/null; sleep 1; has "$S4" && ok "heal restored minimized tD" || bad "tD not restored from minimize"
$N watch "$U" 1 >"$SLOTS_DIR/watch.log" 2>&1 & wp=$!
sleep 2; mv tC 300 300; sleep 6; kill $wp 2>/dev/null; has "$S3" && ok "watch self-healed tC within 6 s" || bad "watch did not heal tC"
$N list "$U" | jq -e 'map(select(.owner|startswith("default-")))|length==1' >/dev/null && ok "default window adopted into a slot" || bad "default window not adopted"

# six windows, sixth in slot 6 at the monitor's bottom-right edge, seventh refused
f=$(slot tF); [[ $f == 6 ]] && ok "sixth window gets slot 6" || bad "sixth window slot=$f"
sleep 1; has "$S6" && ok "slot 6 visible frame $S6" || bad "slot 6 not at $S6"
$N open "$U" tG >/dev/null 2>&1 && bad "7th window accepted (cap broken)" || ok "7th window refused (max 6)"
(( fails == 0 )) && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
