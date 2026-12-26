#!/usr/bin/env bash
# Offline tests for bin/win-chrome-doctor, the launch-position flags of bin/win-chrome-ensure and the watcher's auto-relaunch
# (docs/chrome-window-visibility.md). Every launcher is a sandbox copy whose chrome.exe, port, owner registry, locks, logs, win-pwsh
# and resolver are stand-ins, and WSL_INTEROP is dropped: nothing here connects to, starts or stops a real Chrome or Windows process.
#   REPO_UNDER_TEST=<tree>  points every check at another copy of bin/ and tools/ (negative controls).
set -u
unset WSL_INTEROP
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P); repo=${REPO_UNDER_TEST:-$here/..}
tmp=$(mktemp -d)
pids=()
cleanup() {
  local p f
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done
  for f in "$tmp"/*/*.pid; do [[ -s $f ]] && kill "$(cat "$f")" 2>/dev/null; done
  rm -rf "$tmp"
}
trap cleanup EXIT
fails=0
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fails=$((fails+1)); fi; }
free_port() { python3 -I -c 'import socket;s=socket.socket();s.bind(("localhost",0));print(s.getsockname()[1])'; }
reason_is() { [[ $(jq -r .reason <<<"$out" 2>/dev/null) == "$1" ]]; }

# Physical px, the layout of docs/chrome-window-visibility.md: two portrait monitors left of and above a landscape primary.
mon() { printf '{"L":%s,"T":%s,"R":%s,"B":%s,"wL":%s,"wT":%s,"wR":%s,"wB":%s,"dpi":120,"primary":%s}' "$1" "$2" "$3" "$4" "$1" "$2" "$3" "$4" "$5"; }
primary=$(mon 0 0 3840 2160 true)
portraits="[$primary,$(mon -2160 -3116 0 724 false),$(mon -4320 -3116 -2160 724 false)]"
landscape="[$primary]"
s1='-4320 -3116 -2160 -1836'; s2='-2160 -3116 0 -1836'
win() { printf '{"pid":%s,"state":"%s","L":%s,"T":%s,"R":%s,"B":%s}' "$1" "$2" "$3" "$4" "$5" "$6"; }

# $1 = dir that becomes a repo of sandboxed launchers. Sets PORT.
sandbox() {
  local r=$1 n
  mkdir -p "$r/bin" "$r/tools" "$r/path" "$r/wsl" "$r/state-chrome-owners"
  PORT=$(free_port)
  for n in win-chrome-ensure win-chrome-kill win-chrome-watch win-chrome-doctor; do
    [[ -e $repo/bin/$n ]] || continue
    sed -e "s|/mnt/c/Program Files/Google/Chrome/Application/chrome.exe|$r/path/chrome|g" \
        -e "s|^readonly CDP_PORT=19222|readonly CDP_PORT=$PORT|" \
        -e "s|/tmp/wsl-windows-bridge|$r/state|g" -e "s|/tmp/win-chrome-ensure-chrome.log|$r/chrome.log|" \
        -e "s|/tmp/win-chrome-watch.log|$r/watch.log|" -e "s|^readonly INTEROP_DIR=.*|readonly INTEROP_DIR=$r/wsl|" \
        -e 's|seq 1 30|seq 1 8|' -e 's|sleep 5$|sleep 0.2|' "$repo/bin/$n" >"$r/bin/$n"
    chmod +x "$r/bin/$n"
  done
  for n in chrome-doctor.mjs chrome-slots.mjs win-monitors.ps1 win-chrome-profile-windows.ps1; do
    [[ -e $repo/tools/$n ]] && cp "$repo/tools/$n" "$r/tools/$n"
  done
  if grep -l 'Program Files/Google\|/tmp/wsl-windows-bridge\|^readonly CDP_PORT=19222' "$r"/bin/*; then echo "FAIL sandbox $r still reaches real paths"; exit 1; fi
  printf '#!/usr/bin/env bash\nprintf "{\\"windows_target\\":\\"localhost\\"}\\n"\n' >"$r/bin/resolve-windows-host"
  # stand-in chrome.exe: records its arguments and serves HTTP on the sandbox port, which is all ensure waits for
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" >"%s/chrome.args"\necho $$ >"%s/chrome.pid"\nexec python3 -I -m http.server %s --bind localhost --directory "%s/wsl"\n' "$r" "$r" "$PORT" "$r" >"$r/path/chrome"
  cat >"$r/bin/win-pwsh" <<'EOF'
#!/usr/bin/env bash
# stand-in for bin/win-pwsh: answers by the kind of script it is given and records the kind and text
r=$(dirname -- "$0")/..
rc=0
case "$*" in
  *EnumDisplayMonitors*) kind=monitors
    if [[ -n ${STUB_MON_HANG-} ]]; then echo $$ >"$r/hang.pid"; exec sleep 20; fi
    sleep "${STUB_MON_DELAY:-0}"; out=$(cat "$r/monitors" 2>/dev/null); rc=${STUB_MON_EXIT:-0} ;;
  *EnumWindows*) kind=windows; out=$(cat "$r/windows" 2>/dev/null); rc=${STUB_WIN_EXIT:-0} ;;
  *taskkill*) kind=kill; out='{"killed":true,"reason":"ok","stragglers_killed":0}' ;;
  *) kind=listing; out=$(cat "$r/listing" 2>/dev/null); rc=${STUB_PS_EXIT:-0} ;;
esac
echo "$kind" >>"$r/pwsh.log"
printf '%s\n' "$*" >>"$r/pwsh.txt"
jq -cn --arg s "$out" --argjson rc "$rc" '{stdout:($s+"\r\n"),stderr:"",exit_code:$rc}'
EOF
  chmod +x "$r/bin/resolve-windows-host" "$r/bin/win-pwsh" "$r/path/chrome"
}

# --- shared slot geometry (tools/chrome-slots.mjs) ----------------------------------------------------------------------------
vis=$(node -e "import('$repo/tools/chrome-slots.mjs').then(m=>console.log(m.slotList($portraits).map(s=>[s.vis.L,s.vis.T,s.vis.R,s.vis.B].join(',')).join(' ')))" 2>/dev/null)
check "slots: the six documented visible frames, left portrait first" "[[ \$vis == '-4320,-3116,-2160,-1836 -2160,-3116,0,-1836 -4320,-1836,-2160,-556 -2160,-1836,0,-556 -4320,-556,-2160,724 -2160,-556,0,724' ]]"
healer=$(SLOTS_DIR="$tmp/slots" timeout 30 node "$repo/tools/chrome-slot-window.mjs" list "http://localhost:$(free_port)" 2>&1); rc=$?
check "slots: the healer still loads (it fails only on the closed port, not on an import)" "[[ $rc -ne 0 && \$healer == *'fetch failed'* && \$healer != *ERR_MODULE* && \$healer != *SyntaxError* ]]"

# The watcher only relaunches once the real healer has exited. A fake CDP endpoint drops the socket on the first command.
node -e "
const http=require('http'),crypto=require('crypto');
const srv=http.createServer((q,r)=>r.end(JSON.stringify({webSocketDebuggerUrl:'ws://localhost:'+srv.address().port+'/x'})));
srv.on('upgrade',(q,s)=>{const a=crypto.createHash('sha1').update(q.headers['sec-websocket-key']+'258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
  s.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: '+a+'\r\n\r\n');s.once('data',()=>s.destroy());});
srv.listen(0,'localhost',()=>console.log(srv.address().port));" >"$tmp/cdp.port" 2>/dev/null &
pids+=($!)
for _ in $(seq 1 50); do [[ -s $tmp/cdp.port ]] && break; sleep 0.1; done
out=$(SLOTS_DIR="$tmp/slots" timeout 30 node "$repo/tools/chrome-slot-window.mjs" watch "http://localhost:$(cat "$tmp/cdp.port")" 1 2>&1); rc=$?
check "healer: ends by itself when Chrome drops the CDP socket" "[[ $rc -ne 0 && $rc -ne 124 && \$out == *'CDP socket'* ]]"

# --- bin/win-chrome-doctor ----------------------------------------------------------------------------------------------------
d=$tmp/d; sandbox "$d"
doctor() {   # $1 = monitors JSON, $2 = windows JSON; rest = arguments
  printf '%s\n' "$1" >"$d/monitors"; printf '%s\n' "$2" >"$d/windows"; rm -f "$d/pwsh.log" "$d/pwsh.txt"
  out=$("$d/bin/win-chrome-doctor" "${@:3}" 2>"$d/err"); rc=$?
}
jqt() { jq -e "$1" <<<"$out" >/dev/null 2>&1; }

doctor "$portraits" "[$(win 11 normal $s1),$(win 11 normal -2159 -3115 0 -1837)]"
check "doctor: two windows in slots 1 and 2 (1 px rounding) -> exit 0 ok" "[[ $rc -eq 0 ]] && jqt '.ok and .reason==\"ok\" and ([.windows[].slot]==[1,2]) and all(.windows[]; .in_slot and .inside_monitor)'"
check "doctor: each window has bounds, monitor index, state and pid" "jqt '.windows[0]|.bounds=={left:-4320,top:-3116,right:-2160,bottom:-1836} and .monitor==2 and .state==\"normal\" and .pid==11' && jqt '(.monitors|length)==3 and .monitors[2].index==2 and .monitors[2].portrait'"
check "doctor: stdout is exactly one JSON object" "[[ \$(jq -s length <<<\"\$out\") == 1 ]]"
check "doctor: read-only, only the monitor and window queries, no kill, no launch" "[[ \$(sort '$d/pwsh.log' | tr '\n' ' ') == 'monitors windows ' ]] && ! grep -qiE 'taskkill|Stop-Process|SetWindowPos|MoveWindow|ShowWindow|Start-Process' '$d/pwsh.txt' && [[ ! -e '$d/chrome.args' ]]"
check "doctor: asks for the automation profile" "grep -qF -- '--user-data-dir=C:\\tmp\\playwright-chrome-profile' '$d/pwsh.txt' && ! grep -q '__PROFILE__' '$d/pwsh.txt'"

doctor "$portraits" "[$(win 11 normal $s1),$(win 11 normal 100 100 1700 1100)]"
check "doctor: a window on the landscape primary -> exit 5, inside a monitor, no slot" "[[ $rc -eq 5 ]] && jqt '(.ok|not) and .reason==\"window_misplaced\" and (.windows[1]|.inside_monitor and .monitor==0 and .slot==null and .in_slot==false) and .windows[0].in_slot'"
doctor "$portraits" "[$(win 11 normal -4320 -3116 -2160 -1500)]"
check "doctor: right corner, wrong size -> exit 5" "[[ $rc -eq 5 ]] && jqt '.windows[0]|.slot==null and .inside_monitor'"
doctor "$portraits" "[$(win 11 normal 9000 9000 9800 9600)]"
check "doctor: off every monitor -> exit 5, monitor null" "[[ $rc -eq 5 ]] && jqt '.windows[0]|.monitor==null and (.inside_monitor|not)'"
doctor "$portraits" "[$(win 11 normal -500 100 900 900)]"
check "doctor: straddling two monitors -> exit 5, not inside one" "[[ $rc -eq 5 ]] && jqt '.windows[0]|(.inside_monitor|not) and .monitor==0'"
doctor "$portraits" "[$(win 11 minimized -32000 -32000 -31840 -31972)]"
check "doctor: minimized -> exit 5" "[[ $rc -eq 5 ]] && jqt '.windows[0].state==\"minimized\"'"
doctor "$portraits" "[$(win 11 maximized $s1)]"
check "doctor: maximized is out of slot" "[[ $rc -eq 5 ]]"
doctor "$landscape" "[$(win 11 normal 100 100 1700 1100)]"
check "doctor: no portrait monitor, window on screen -> exit 0, slot null" "[[ $rc -eq 0 ]] && jqt '.windows[0]|.slot==null and .in_slot==null and .inside_monitor'"
doctor "$landscape" "[$(win 11 normal 3000 100 4400 1100)]"
check "doctor: no portrait monitor, window hanging off -> exit 5" "[[ $rc -eq 5 ]]"
doctor "$portraits" "[]"
check "doctor: no window -> exit 4 no_window" "[[ $rc -eq 4 ]] && reason_is no_window && jqt '.ok==false and .windows==[]'"

STUB_WIN_EXIT=1 doctor "$portraits" "[]"
check "doctor: window query fails -> exit 69, never 'no window'" "[[ $rc -eq 69 ]] && reason_is query_failed"
STUB_MON_EXIT=1 doctor "$portraits" "[]"
check "doctor: monitor query fails -> exit 69" "[[ $rc -eq 69 ]] && reason_is query_failed"
doctor "$portraits" "not json"
check "doctor: garbage from Windows -> exit 69" "[[ $rc -eq 69 ]] && reason_is query_failed"
doctor "[]" "[$(win 11 normal $s1)]"
check "doctor: an empty monitor list -> exit 69" "[[ $rc -eq 69 ]] && reason_is query_failed"
doctor "$portraits" "[]" --fix
check "doctor: unknown argument -> exit 64, nothing queried" "[[ $rc -eq 64 ]] && reason_is usage && [[ ! -e '$d/pwsh.log' ]]"
WIN_CHROME_DOCTOR_PROFILE="C:\\tmp\\x'; calc; '" doctor "$portraits" "[]"
check "doctor: a profile override that is not a plain path -> exit 64, nothing sent to PowerShell" "[[ $rc -eq 64 && ! -e '$d/pwsh.log' ]]"
WIN_CHROME_DOCTOR_PROFILE='C:\tmp\gg-signin-0123456789abcdef' doctor "$portraits" "[]"
check "doctor: profile override is used" "grep -qF -- '--user-data-dir=C:\\tmp\\gg-signin-0123456789abcdef' '$d/pwsh.txt'"
mkdir -p "$tmp/link"; ln -s "$d/bin/win-chrome-doctor" "$tmp/link/win-chrome-doctor" 2>/dev/null
printf '%s\n' "$portraits" >"$d/monitors"; printf '[%s]\n' "$(win 11 normal $s2)" >"$d/windows"
out=$("$tmp/link/win-chrome-doctor" 2>/dev/null); rc=$?
check "doctor: works through a symlink" "[[ $rc -eq 0 ]] && jqt '.windows[0].slot==2'"

# --- launch position (bin/win-chrome-ensure) ----------------------------------------------------------------------------------
# A launch never waits for Windows to say where the monitors are: it uses the slot 1 rectangle cached by the launch before it and
# refreshes that cache detached.
e=$tmp/e; sandbox "$e"
cache=$e/state-chrome-owners.slot1; rect='-3462 -2493 1740 1030'
stop_chrome() { local p _; [[ -s $e/chrome.pid ]] || return 0; p=$(cat "$e/chrome.pid"); kill "$p" 2>/dev/null; for _ in $(seq 1 30); do kill -0 "$p" 2>/dev/null || break; sleep 0.1; done; rm -f "$e/chrome.pid"; }
ensure() {   # arguments for ensure; a fresh launch each time, the registry is left as the caller set it
  stop_chrome; rm -f "$e/chrome.args" "$e/pwsh.log"
  out=$(WIN_CHROME_WATCH=0 timeout 60 "$e/bin/win-chrome-ensure" "$@" </dev/null 2>"$e/err"); rc=$?
}
wait_for() { local _; for _ in $(seq 1 50); do eval "$1" && return 0; sleep 0.1; done; return 1; }
cached() { wait_for "[[ \$(cat '$cache' 2>/dev/null) == '$1' ]]"; }
answered() { wait_for "grep -qx monitors '$e/pwsh.log' 2>/dev/null"; sleep 0.5; }   # the refresh got its answer and acted on it
launched() { [[ $rc -eq 0 ]] && jq -e '.ready and .action=="launched"' <<<"$out" >/dev/null; }
launched_plain() { launched && ! grep -q -- '--window-' "$e/chrome.args"; }
launched_placed() { launched && grep -qxF -- '--window-position=-3462,-2493' "$e/chrome.args" && grep -qxF -- '--window-size=1740,1030' "$e/chrome.args"; }
: >"$e/listing"
printf '%s\n' "$portraits" >"$e/monitors"
STUB_MON_DELAY=1.5 ensure --owner-pid $$
check "launch: without a cached slot nothing waits for the monitors -> launched as before" launched_plain
check "launch: the slot 1 rectangle is cached afterwards" "cached '$rect'"
STUB_MON_EXIT=1 ensure --owner-pid $$
check "launch: a new window is told to start in the cached slot 1" launched_placed
check "launch: the URL argument stays last" "[[ \$(tail -n 1 '$e/chrome.args') == about:blank ]]"
answered
check "launch: a failed monitor query keeps the cached slot" "[[ \$(cat '$cache') == '$rect' ]]"
printf 'garbage\n' >"$e/monitors"; ensure --owner-pid $$; answered
check "launch: a garbage monitor answer keeps the cached slot" "[[ \$(cat '$cache') == '$rect' ]]"
printf '%s\n' "$landscape" >"$e/monitors"; ensure --owner-pid $$
check "launch: no portrait monitor any more -> the cached slot is dropped" "wait_for '[[ ! -e \$cache ]]'"
ensure --owner-pid $$
check "launch: no portrait monitor -> launched as before" launched_plain
answered
printf '[{"L":0,"T":0,"R":100,"B":900}]\n' >"$e/monitors"; ensure --owner-pid $$; answered
check "launch: a monitor without dpi -> nothing half-made is cached" "launched_plain && [[ ! -e '$cache' ]]"
# the cache is in /tmp: only four integers are ever taken from it, and nothing in it is evaluated
bad_ok=1
for bad in "1 2 3 4; touch $e/pwned" "a[\$(touch $e/pwned)] 0 1 1" "\$(touch $e/pwned) 0 1 1" '1 2 3' '1 2 3 4 5' '1.5 0 10 10' '0 0 -5 10' \
  '--window-position=1,1 --window-size=2,2' '1234567 0 10 10' $'1 2 3 4\n5 6 7 8' ''; do
  printf '%s\n' "$bad" >"$cache"; STUB_MON_EXIT=1 ensure --owner-pid $$
  launched_plain && [[ ! -e $e/pwned ]] || { bad_ok=0; echo "  cache content taken: $bad"; }
done
check "launch: a cache that is not four integers is ignored, never evaluated" "(( bad_ok ))"
answered; rm -f "$cache"; mkfifo "$cache"; start=$SECONDS; STUB_MON_EXIT=1 ensure --owner-pid $$
check "launch: a cache that is not a regular file is not read" "launched_plain && (( SECONDS - start < 12 ))"
answered; rm -f "$cache"
printf '%s\n' "$portraits" >"$e/monitors"
# A launch itself takes as long as this host takes to start Chrome, so the hung query is timed against the same launch with a query
# that answers at once. The query hangs 20 s: waiting for it, or a query holding stdout or stderr, ends far beyond the margin.
timed_launch() {   # $1 = stand-in setting for the monitor query; sets out, rc and took (ms)
  local start
  stop_chrome; rm -f "$e/chrome.args" "$e/hang.pid"; start=$(date +%s%N)
  out=$(env "$1" WIN_CHROME_WATCH=0 timeout 60 "$e/bin/win-chrome-ensure" --owner-pid $$ </dev/null 2>&1); rc=$?
  took=$(( ($(date +%s%N) - start) / 1000000 ))
}
timed_launch STUB_MON_EXIT=1; base=$took
check "launch: the launch timed for comparison came up" launched_plain
rm -f "$e/pwsh.log"; answered
timed_launch STUB_MON_HANG=1
check "launch: a hung monitor query delays nothing (${took} ms, ${base} ms with an instant answer) and holds neither stdout nor stderr" "launched_plain && (( took < base + 2000 ))"
wait_for "[[ -s '$e/hang.pid' ]]"; hang=$(cat "$e/hang.pid" 2>/dev/null)
check "launch: the refresh still running does not hold the owner lock" "kill -0 $hang && flock -n '$e/state-chrome-owners.lock' true && ! ls -l /proc/$hang/fd | grep -q 'state-chrome-owners.lock'"
kill "$hang" 2>/dev/null
out=$(WIN_CHROME_WATCH=0 "$e/bin/win-chrome-ensure" --owner-pid $$ </dev/null 2>/dev/null); sleep 1; rm -f "$e/pwsh.log"
out=$(WIN_CHROME_WATCH=0 "$e/bin/win-chrome-ensure" --owner-pid $$ </dev/null 2>/dev/null); sleep 0.5
check "launch: a reused Chrome asks Windows nothing" "jq -e '.action==\"reused\"' <<<'$out' >/dev/null && [[ ! -e '$e/pwsh.log' ]]"

# --- ensure --relaunch (what the watcher calls) -------------------------------------------------------------------------------
owners=$e/state-chrome-owners; tomb=$owners.killed
refused() { [[ $rc -eq 5 ]] && reason_is relaunch_refused && [[ ! -e $e/chrome.args && ! -e $e/pwsh.log ]]; }
reset_owners() { rm -rf "$owners" "$tomb"; mkdir -p "$owners"; }
reset_owners; ensure --owner-pid $$ --relaunch
check "relaunch: an owner that was released (no marker) is refused" "refused && [[ ! -e '$owners/$$' ]]"
reset_owners; echo keep >"$owners/$$"; : >"$tomb"; ensure --owner-pid $$ --relaunch
check "relaunch: refused after a deliberate kill" "refused && [[ -e '$tomb' ]]"
sleep 0 & dead=$!; wait "$dead"; reset_owners; : >"$owners/$dead"; ensure --owner-pid "$dead" --relaunch
check "relaunch: a dead owner is refused" refused
reset_owners; echo keep >"$owners/$$"; touch -d '4 hours ago' "$owners/$$"; before=$(stat -c %Y "$owners/$$")
echo "$rect" >"$cache"; ensure --owner-pid $$ --relaunch
check "relaunch: a live registered owner gets Chrome back, placed in slot 1" "[[ $rc -eq 0 ]] && jq -e '.ready and .action==\"launched\"' <<<'$out' >/dev/null && grep -q -- '--window-position=' '$e/chrome.args'"
check "relaunch: the owner registry is left exactly as it was" "[[ \$(cat '$owners/$$') == keep && \$(stat -c %Y '$owners/$$') == '$before' ]] && ! grep -qx kill '$e/pwsh.log'"
reset_owners; echo keep >"$owners/$$"
printf '321 "C:\\chrome.exe" --remote-debugging-port=%s --user-data-dir=C:\\tmp\\playwright-chrome-profile about:blank\n' "$(sed -n 's/^readonly CDP_PORT=//p' "$e/bin/win-chrome-ensure")" >"$e/listing"
ensure --owner-pid $$ --relaunch
check "relaunch: a Chrome that is still running is not launched again (unreachable is not gone)" "[[ $rc -eq 5 ]] && reason_is chrome_already_running && [[ ! -e '$e/chrome.args' ]]"
: >"$e/listing"
reset_owners; : >"$tomb"; ensure --owner-pid $$
check "ensure: an ordinary ensure clears the deliberate-kill note" "[[ $rc -eq 0 && ! -e '$tomb' && -e '$owners/$$' ]]"
stop_chrome
ensure --owner-pid $$ --relaunch --bogus
check "relaunch: wrong argument -> exit 64" "[[ $rc -eq 64 ]]"

# the ownerless sweep tells kill that the lock is already held
mv "$e/bin/win-chrome-kill" "$e/kill.real"
printf '#!/usr/bin/env bash\necho "$* held=${WIN_CHROME_KILL_LOCK_HELD-}" >>"%s/killed-by-sweep"\n' "$e" >"$e/bin/win-chrome-kill"; chmod +x "$e/bin/win-chrome-kill"
reset_owners; "$e/path/chrome" about:blank >/dev/null 2>&1 & pids+=($!)
for _ in $(seq 1 50); do curl -s -o /dev/null -m 1 "http://localhost:$(sed -n 's/^readonly CDP_PORT=//p' "$e/bin/win-chrome-ensure")/" && break; sleep 0.1; done
out=$(WIN_CHROME_WATCH=0 "$e/bin/win-chrome-ensure" --owner-pid $$ </dev/null 2>/dev/null)
check "ensure: its own ownerless sweep calls kill --force with the lock marked held" "grep -qxF -- '--force held=1' '$e/killed-by-sweep'"
mv "$e/kill.real" "$e/bin/win-chrome-kill"; stop_chrome

# a relaunch is checked again once Chrome is up: an owner that left or a kill that gave up on the lock meanwhile must not leave it running
sed -i "s|^exec python3|[[ -r $e/on-launch ]] \&\& . $e/on-launch\nexec python3|" "$e/path/chrome"
down() { ! curl -s -o /dev/null -m 1 "http://localhost:$PORT/"; }
relaunch_during() {   # $1 = what happens while the relaunched Chrome is starting; $owner is the owner it is for
  reset_owners; sleep 100 & owner=$!; pids+=("$owner"); echo keep >"$owners/$owner"; printf '%s\n' "$1" >"$e/on-launch"
  ensure --owner-pid "$owner" --relaunch; rm -f "$e/on-launch"
}
undone() { [[ $rc -eq 5 ]] && reason_is relaunch_refused && down; }
relaunch_during "rm -f '$owners/'*"
check "relaunch: the last owner releasing its marker during the launch -> the launch is undone" undone
relaunch_during "kill \$(ls '$owners')"
check "relaunch: the last owner dying during the launch -> the launch is undone" undone
relaunch_during ": >'$tomb'"
check "relaunch: a deliberate kill noted during the launch -> the launch is undone" "undone && [[ -e '$tomb' ]]"
relaunch_during "echo keep >'$owners/$$'; rm -f \$(ls -d '$owners/'* | grep -v '/$$\$')"
check "relaunch: its owner leaving while another live owner remains -> Chrome is kept" "launched && ! down"
stop_chrome; reset_owners

# --- bin/win-chrome-kill leaves the deliberate-kill note ----------------------------------------------------------------------
k=$tmp/k; sandbox "$k"; kowners=$k/state-chrome-owners; ktomb=$kowners.killed
kill_() { rm -f "$k/pwsh.log"; out=$("$k/bin/win-chrome-kill" "$@" </dev/null 2>"$k/err"); rc=$?; }
: >"$kowners/$$"; : >"$kowners/1"; kill_ --owner-pid $$
check "kill: other owners remain -> exit 7, no note, nothing killed" "[[ $rc -eq 7 && ! -e '$ktomb' && ! -e '$k/pwsh.log' ]]"
rm -f "$kowners/1"; : >"$kowners/$$"; kill_ --owner-pid $$
check "kill: last owner -> killed and noted" "[[ $rc -eq 0 && -e '$ktomb' ]] && grep -qx kill '$k/pwsh.log'"
rm -f "$ktomb"; : >"$kowners/$$"; kill_ --force
check "kill: --force notes it even with owners still registered" "[[ $rc -eq 0 && -e '$ktomb' && -e '$kowners/$$' ]]"
rm -f "$ktomb"
flock "$k/state-chrome-owners.lock" sleep 3 & holder=$!; sleep 0.5; start=$(date +%s%N); kill_ --force; took=$(( ($(date +%s%N) - start) / 1000000 )); wait "$holder"
check "kill: --force waits out a launch holding the lock, then kills" "[[ $rc -eq 0 ]] && (( took > 1500 )) && grep -qx kill '$k/pwsh.log'"
flock "$k/state-chrome-owners.lock" sleep 3 & holder=$!; sleep 0.5; start=$(date +%s%N); WIN_CHROME_KILL_LOCK_HELD=1 kill_ --force; took=$(( ($(date +%s%N) - start) / 1000000 )); wait "$holder"
check "kill: --force from ensure (lock held) does not wait on itself" "[[ $rc -eq 0 ]] && (( took < 1500 ))"
sed -i 's|flock -w 30 200|flock -w 1 200|' "$k/bin/win-chrome-kill"
flock "$k/state-chrome-owners.lock" sleep 3 & holder=$!; sleep 0.5; kill_ --force; wait "$holder"
check "kill: --force still kills if the lock never comes free" "[[ $rc -eq 0 ]] && grep -qx kill '$k/pwsh.log' && grep -q 'killing anyway' '$k/err'"
rm -f "$ktomb"; printf '#!/usr/bin/env bash\nexit 69\n' >"$k/bin/win-pwsh"; kill_ --force
check "kill: a kill that never reached Windows leaves no note" "[[ $rc -eq 74 && ! -e '$ktomb' ]]"

# the note is written before Windows is asked, so neither a failing PowerShell nor the caller's timeout can lose it
cat >"$k/bin/win-pwsh" <<EOF
#!/usr/bin/env bash
[[ -e "$ktomb" ]] && : >"$k/note-first"
sleep "\${STUB_SLEEP:-0}"
[[ -z \${STUB_WRAPPER_EXIT-} ]] || exit "\$STUB_WRAPPER_EXIT"
jq -cn --arg o '{"killed":true,"reason":"ok","stragglers_killed":0}' --arg e "\${STUB_STDERR-}" --argjson rc "\${STUB_CHILD_EXIT:-0}" '{stdout:\$o,stderr:\$e,exit_code:\$rc}'
EOF
chmod +x "$k/bin/win-pwsh"
rm -f "$ktomb" "$k/note-first"; kill_ --force
check "kill: the note is already there when Windows is asked" "[[ $rc -eq 0 && -e '$k/note-first' ]]"
rm -f "$ktomb"; STUB_CHILD_EXIT=1 kill_ --force
check "kill: PowerShell failing after the query started (exit 1) keeps the note" "[[ $rc -eq 74 && -e '$ktomb' ]]"
rm -f "$ktomb"; : >"$kowners/$$"; STUB_CHILD_EXIT=1 kill_ --owner-pid $$
check "kill: the same for the last owner's kill" "[[ $rc -eq 74 && -e '$ktomb' ]]"
rm -f "$ktomb"; STUB_WRAPPER_EXIT=74 kill_ --force
check "kill: a wrapper failure that may have reached Windows keeps the note" "[[ $rc -eq 74 && -e '$ktomb' ]]"
rm -f "$ktomb"; STUB_SLEEP=3 timeout 1 "$k/bin/win-chrome-kill" --force </dev/null >/dev/null 2>&1; rc=$?
check "kill: the caller's timeout stopping the kill keeps the note" "[[ $rc -eq 124 && -e '$ktomb' ]]"
rm -f "$ktomb"; STUB_WRAPPER_EXIT=64 kill_ --force
check "kill: a wrapper usage error never reached Windows -> no note" "[[ $rc -eq 74 && ! -e '$ktomb' ]]"
STUB_CHILD_EXIT=1 STUB_STDERR='UtilBindVsockAnyPort: socket failed 1' kill_ --force
check "kill: host interop denied never reached Windows -> no note" "[[ $rc -eq 69 && ! -e '$ktomb' ]]"
: >"$ktomb"; STUB_WRAPPER_EXIT=69 kill_ --force
check "kill: a kill that never reached Windows leaves an earlier note alone" "[[ $rc -eq 74 && -e '$ktomb' ]]"
rm -f "$ktomb"; sed -i 's|flock -w 10 200|flock -w 1 200|' "$k/bin/win-chrome-kill"; : >"$kowners/$$"
flock "$k/state-chrome-owners.lock" sleep 3 & holder=$!; sleep 0.5; kill_ --owner-pid $$; wait "$holder"
check "kill: --owner-pid giving up on the lock still releases its own marker, and notes nothing" "[[ $rc -eq 69 && ! -e '$kowners/$$' && ! -e '$ktomb' ]] && reason_is flock_timeout"

# --- auto-relaunch (bin/win-chrome-watch) --------------------------------------------------------------------------------------
w=$tmp/w; sandbox "$w"; wowners=$w/state-chrome-owners
# node: the healer. It ends at once unless $w/node.stay exists. ensure: records how it was called and answers per $w/ensure.mode.
printf '#!/usr/bin/env bash\necho "$*" >>"%s/node.log"\n[[ -e "%s/node.stay" ]] && { echo $$ >"%s/node.pid"; exec sleep 30; }\nexit 1\n' "$w" "$w" "$w" >"$w/path/node"
cat >"$w/bin/win-chrome-ensure" <<EOF
#!/usr/bin/env bash
echo "\$* watch=\${WIN_CHROME_WATCH-}" >>"$w/ensure.log"
[[ -e /proc/\$\$/fd/9 ]] && : >"$w/fd9.leaked"
case \$(cat "$w/ensure.mode") in
  ok) : >"$w/node.stay"; echo '{"ready":true,"cdp_url":"http://localhost:1/relaunched","action":"launched"}' ;;
  flap) echo '{"ready":true,"cdp_url":"http://localhost:1","action":"launched"}' ;;
  refuse) : >"$wowners.killed"; echo '{"ready":false,"reason":"relaunch_refused"}'; exit 5 ;;
  leaver) rm -f "$wowners/\$2"; echo ok >"$w/ensure.mode"; echo '{"ready":false,"reason":"relaunch_refused"}'; exit 5 ;;
  *) echo '{"ready":false,"reason":"timeout"}'; exit 5 ;;
esac
EOF
chmod +x "$w/path/node" "$w/bin/win-chrome-ensure"
sleep 60 & owner=$!; pids+=("$owner")
reset_watch() { rm -rf "$wowners" "$wowners.killed" "$w/node.log" "$w/node.stay" "$w/node.pid" "$w/ensure.log" "$w/fd9.leaked" "$w/watch.err"; mkdir -p "$wowners"; : >"$wowners/$owner"; echo "$1" >"$w/ensure.mode"; }
watch_start() { PATH="$w/path:$PATH" "$w/bin/win-chrome-watch" "${1:-http://localhost:1}" 1 </dev/null >"$w/watch.err" 2>&1 & wpid=$!; pids+=("$wpid"); }
ended() { local _; for _ in $(seq 1 100); do kill -0 "$wpid" 2>/dev/null || return 0; sleep 0.1; done; kill "$wpid" 2>/dev/null; return 1; }
calls() { [[ -e $w/ensure.log ]] && wc -l <"$w/ensure.log" || echo 0; }

reset_watch ok; watch_start
for _ in $(seq 1 50); do [[ -s $w/node.pid ]] && break; sleep 0.1; done; sleep 0.5
check "watch: Chrome gone with a live owner -> ensure --relaunch for that owner, once" "[[ \$(calls) -eq 1 ]] && grep -qxF -- '--owner-pid $owner --relaunch watch=0' '$w/ensure.log'"
check "watch: then heals the relaunched Chrome at the URL ensure gave" "grep -q 'watch http://localhost:1/relaunched' '$w/node.log' && kill -0 $wpid"
check "watch: the relaunched Chrome cannot inherit the watcher's lock" "[[ ! -e '$w/fd9.leaked' ]]"
rm -f "$wowners/$owner"
check "watch: owner released -> the watcher ends and relaunches nothing more" "ended && [[ \$(calls) -eq 1 ]] && ! kill -0 \"\$(cat '$w/node.pid')\" 2>/dev/null"

reset_watch fail; watch_start; ended; ok=$?
check "watch: a relaunch that keeps failing stops after 3 attempts and says so" "[[ $ok -eq 0 && \$(calls) -eq 3 ]] && grep -q 'giving up' '$w/watch.err'"
reset_watch flap; watch_start; ended; ok=$?
check "watch: a Chrome that keeps disappearing is relaunched 3 times at most" "[[ $ok -eq 0 && \$(calls) -eq 3 ]] && grep -q 'giving up' '$w/watch.err'"
reset_watch refuse; watch_start; ended; ok=$?
check "watch: ensure refusing (deliberate kill) is not retried" "[[ $ok -eq 0 && \$(calls) -eq 1 ]]"
reset_watch ok; rm -f "$wowners/$owner"; watch_start; ended; ok=$?
check "watch: no owner -> no relaunch" "[[ $ok -eq 0 && \$(calls) -eq 0 ]]"
reset_watch ok; rm -f "$wowners/$owner"; : >"$wowners/$dead"; watch_start; ended; ok=$?
check "watch: only a dead owner left -> no relaunch" "[[ $ok -eq 0 && \$(calls) -eq 0 ]]"
reset_watch ok; WIN_CHROME_RELAUNCH=0 watch_start; ended; ok=$?
check "watch: WIN_CHROME_RELAUNCH=0 opts out" "[[ $ok -eq 0 && \$(calls) -eq 0 ]]"
reset_watch leaver; sleep 60 & other=$!; pids+=("$other"); : >"$wowners/$other"; watch_start
for _ in $(seq 1 100); do [[ -s $w/node.pid ]] && break; sleep 0.1; done; sleep 0.5
check "watch: the picked owner leaving during the relaunch -> relaunch for the other live owner" "[[ \$(calls) -eq 2 ]] && [[ \$(awk '{print \$2}' '$w/ensure.log' | sort -u | wc -l) -eq 2 ]] && kill -0 $wpid"
kill "$wpid" "$other" 2>/dev/null; ended
reset_watch leaver; watch_start; ended; ok=$?
check "watch: refused with no live owner left -> ends" "[[ $ok -eq 0 && \$(calls) -eq 1 ]]"
up=$(free_port); python3 -I -m http.server "$up" --bind localhost --directory "$w/wsl" >/dev/null 2>&1 & server=$!; pids+=("$server")
for _ in $(seq 1 50); do curl -s -o /dev/null -m 1 "http://localhost:$up/" && break; sleep 0.1; done
healers() { [[ -e $w/node.log ]] && wc -l <"$w/node.log" || echo 0; }
reset_watch ok; watch_start "http://localhost:$up"
for _ in $(seq 1 100); do (( $(healers) >= 5 )) && break; sleep 0.1; done
check "watch: a healer that ends while Chrome answers is started again, as often as needed, without a relaunch" "(( \$(healers) >= 5 )) && [[ \$(calls) -eq 0 ]] && kill -0 $wpid"
kill "$server"; wait "$server" 2>/dev/null
for _ in $(seq 1 100); do [[ -s $w/node.pid ]] && break; sleep 0.1; done
check "watch: Chrome dying after such a healer error is still relaunched" "[[ \$(calls) -eq 1 ]] && kill -0 $wpid"
rm -f "$wowners/$owner"
check "watch: owner released after that -> the watcher ends" ended
reset_watch ok; : >"$w/node.stay"; watch_start; for _ in $(seq 1 50); do [[ -s $w/node.pid ]] && break; sleep 0.1; done; kill -TERM "$wpid"
check "watch: TERM stops the watcher and its healer without a relaunch" "ended && [[ \$(calls) -eq 0 ]] && ! kill -0 \"\$(cat '$w/node.pid')\" 2>/dev/null"

(( fails == 0 )) && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
