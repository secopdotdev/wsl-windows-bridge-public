#!/usr/bin/env bash
# Offline tests for the outage fixes. Never launches or kills Chrome,
# never elevates, never changes netsh/services/tasks. Windows is only touched through bin/win-pwsh to RUN THE POWERSHELL PARSER and pure
# logic with mocks, plus read-only TCP connects to the WSL gateway address.
#
# Every check can be pointed at a different (e.g. pre-fix) file to prove it fails there -- the negative controls:
#   WCR_UNDER_TEST=<win-chrome-real>  ENSURE_UNDER_TEST=<win-chrome-ensure>  HEAL_UNDER_TEST=<heal .ps1>  INSTALL_UNDER_TEST=<installer .ps1>
#   TESTS=wcr,ensure,help,symlink,ps,psstatic  (default: all but psstatic)  restricts which groups run. psstatic = parse-only checks of the two .ps1 files (safe on pre-fix files).
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo="$here/.."
wcr_src=${WCR_UNDER_TEST:-$repo/bin/win-chrome-real}
ensure_src=${ENSURE_UNDER_TEST:-$repo/bin/win-chrome-ensure}
heal_src=${HEAL_UNDER_TEST:-$repo/scripts/heal-windows-chrome-cdp-portproxy.ps1}
install_src=${INSTALL_UNDER_TEST:-$repo/scripts/install-windows-cdp-heal-task.ps1}
groups=${TESTS:-wcr,ensure,help,symlink,ps}
tmp=$(mktemp -d)
pids=()
cleanup() { local p; for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done; for f in "$tmp"/*.pid; do [[ -s $f ]] && kill "$(cat "$f")" 2>/dev/null; done; rm -rf "$tmp"; }
trap cleanup EXIT
fails=0
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fails=$((fails+1)); fi; }
has() { [[ ,$groups, == *,$1,* ]]; }

# --- shared helpers -----------------------------------------------------------------------------------------------------
free_port() { python3 -I -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])'; }
start_listener() {   # accepts and closes; sets LPORT. Stands in for the portproxy listener on the "Windows host". Not a subshell: the pid must reach cleanup().
  local pf=$tmp/listener.port
  python3 -I -c '
import socket
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1",0)); s.listen(16)
print(s.getsockname()[1], flush=True)
while True:
    c,_=s.accept(); c.close()' >"$pf" 2>/dev/null </dev/null &
  pids+=($!)
  for _ in $(seq 1 50); do [[ -s $pf ]] && break; sleep 0.1; done
  LPORT=$(cat "$pf")
}
lock_free() { flock -n "$1" true; }   # 0 = nobody holds it

# --- static: syntax + shellcheck ----------------------------------------------------------------------------------------
if has wcr || has ensure; then
  for f in "$wcr_src" "$ensure_src"; do
    check "bash -n $(basename "$f")" "bash -n '$f'"
    check "shellcheck (warning+) $(basename "$f")" "shellcheck -S warning -e SC1007 '$f'"   # SC1007 is the pre-existing CDPATH= idiom in win-chrome-ensure
  done
fi

# --- win-chrome-real: truthful readiness + fd hygiene --------------------------------------------------------------------
if has wcr; then
  mkdir -p "$tmp/w"
  cp "$wcr_src" "$tmp/w/win-chrome-real"; chmod +x "$tmp/w/win-chrome-real"
  # the real launch line is not exercised against Chrome: the exe path is swapped for a stand-in that stays alive and writes DevToolsActivePort
  sed -i "s|/mnt/c/Program Files/Google/Chrome/Application/chrome.exe|$tmp/w/fake-chrome|" "$tmp/w/win-chrome-real"
  check "wcr: chrome.exe path swapped for the stand-in (test is not launching Chrome)" "grep -q '$tmp/w/fake-chrome' '$tmp/w/win-chrome-real' && ! grep -q 'Program Files/Google' '$tmp/w/win-chrome-real'"
  printf '#!/usr/bin/env bash\nprintf "{\\"windows_target\\":\\"127.0.0.1\\"}\\n"\n' >"$tmp/w/resolve-windows-host"
  cat >"$tmp/w/win-pwsh" <<'EOF'
#!/usr/bin/env bash
# stand-in for bin/win-pwsh: answers the three queries win-chrome-real makes
case "$*" in
  *BeginConnect*)  jq -cn --arg s "${STUB_LOOPBACK-closed}" '{stdout:($s+"\n"),stderr:"",exit_code:0}' ;;
  *Get-CimInstance*) jq -cn '{stdout:"0\n",stderr:"",exit_code:0}' ;;
  *) jq -cn '{stdout:"\n",stderr:"",exit_code:0}' ;;
esac
EOF
  printf '#!/usr/bin/env bash\necho $$ >"$FAKE_PIDFILE"\nprintf "%%s\\n/devtools/browser/x\\n" "$FAKE_PORT" >"$FAKE_APF"\nexec sleep 60\n' >"$tmp/w/fake-chrome"
  chmod +x "$tmp/w/resolve-windows-host" "$tmp/w/win-pwsh" "$tmp/w/fake-chrome"
  start_listener; port=$LPORT
  check "wcr: stub listener is up (stands in for the portproxy accepting)" "[[ -n '$port' ]] && timeout 2 bash -c 'exec 3<>/dev/tcp/127.0.0.1/$port'"

  # 1. THE reported bug: stale DevToolsActivePort + portproxy accepts, but nothing serves Windows loopback (Chrome closed)
  printf '%s\n/devtools/browser/x\n' "$port" >"$tmp/stale.apf"
  out=$(STUB_LOOPBACK=closed WIN_CHROME_REAL_APF="$tmp/stale.apf" "$tmp/w/win-chrome-real" --no-launch 2>/dev/null); rc=$?
  check "wcr: Chrome closed (stale APF, portproxy accepts) -> exit 5, not ready:true" "[[ $rc -eq 5 ]]"
  check "wcr: Chrome closed -> reason chrome_not_serving" "jq -e '.ready==false and .reason==\"chrome_not_serving\"' <<<'$out' >/dev/null"
  # 2. right input: Windows loopback answers -> ready
  out=$(STUB_LOOPBACK=open WIN_CHROME_REAL_APF="$tmp/stale.apf" "$tmp/w/win-chrome-real" --no-launch 2>/dev/null); rc=$?
  check "wcr: Chrome serving on loopback -> exit 0 ready:true with ws_url" "[[ $rc -eq 0 ]] && jq -e '.ready==true and .mode==\"real\" and (.ws_url|test(\"^ws://127.0.0.1:$port/devtools/browser/\"))' <<<'$out' >/dev/null"
  # 3. wrong input: win-pwsh unusable (empty answer) must not read as serving
  out=$(STUB_LOOPBACK="" WIN_CHROME_REAL_APF="$tmp/stale.apf" "$tmp/w/win-chrome-real" --no-launch 2>/dev/null); rc=$?
  check "wcr: loopback check yields nothing -> not ready" "[[ $rc -ne 0 ]]"
  # 4. bridge check still first: closed port
  closed=$(free_port); printf '%s\n/devtools/browser/x\n' "$closed" >"$tmp/closed.apf"
  out=$(STUB_LOOPBACK=open WIN_CHROME_REAL_APF="$tmp/closed.apf" "$tmp/w/win-chrome-real" --no-launch 2>/dev/null); rc=$?
  check "wcr: portproxy unreachable -> bridge_unreachable (unchanged)" "[[ $rc -ne 0 ]] && jq -e '.reason==\"bridge_unreachable\"' <<<'$out' >/dev/null"

  # 5. fd leak (A7 simulation): launch under win-chrome-real-hold's lock shape (fd 9) and win-chrome-ensure's mutex (fd 200); the stand-in outlives the script
  rm -f "$tmp/real.apf"
  lock9=$tmp/hold.lock; lock200=$tmp/mutex.lock
  (
    flock -w 5 9 || exit 75
    flock -w 5 200 || exit 75
    STUB_LOOPBACK=open FAKE_PORT=$port FAKE_APF="$tmp/real.apf" FAKE_PIDFILE="$tmp/fake.pid" WIN_CHROME_REAL_APF="$tmp/real.apf" "$tmp/w/win-chrome-real" >"$tmp/launch.out" 2>/dev/null
  ) 9>"$lock9" 200>"$lock200"; rc=$?
  check "wcr launch: script ran to completion through the launch path" "[[ $rc -eq 0 ]] && jq -e '.ready==true and .action==\"launched\"' '$tmp/launch.out' >/dev/null"
  check "wcr launch: launched exe is still running after the script returned (precondition for a leak)" "[[ -s '$tmp/fake.pid' ]] && kill -0 \"\$(cat '$tmp/fake.pid')\""
  check "wcr launch: fd 9 (hold lock) is NOT inherited by the launched exe" "lock_free '$lock9'"
  check "wcr launch: fd 200 (ensure mutex) is NOT inherited by the launched exe" "lock_free '$lock200'"
fi

# --- win-chrome-ensure: keep the 200>&- fix honest (early-exit path) ---------------------------------------------------
if has ensure; then
  mkdir -p "$tmp/e"
  cp "$ensure_src" "$tmp/e/win-chrome-ensure"; chmod +x "$tmp/e/win-chrome-ensure"
  ln -s "$repo/bin/win-chrome-kill" "$tmp/e/win-chrome-kill"
  eport=$(free_port)
  sed -i -e "s|/mnt/c/Program Files/Google/Chrome/Application/chrome.exe|$tmp/e/fake-chrome|" \
         -e "s|^readonly CDP_PORT=19222|readonly CDP_PORT=$eport|" \
         -e "s|^readonly OWNERS_DIR=.*|readonly OWNERS_DIR=$tmp/e/owners|" \
         -e "s|^readonly LOCK_FILE=.*|readonly LOCK_FILE=$tmp/e/mutex.lock|" \
         -e "s|/tmp/win-chrome-ensure-chrome.log|$tmp/e/chrome.log|" \
         -e 's|seq 1 30|seq 1 2|' "$tmp/e/win-chrome-ensure"
  # The stand-in Chrome counts as started once it has written its pid. Wait for that before the port poll: the shortened poll lasts
  # about 1 s, and on a slow host the listing after it could still be the one from before the launch.
  sed -i "/^  chrome_relay=/a\\  for _ in \$(seq 1 600); do [[ -s $tmp/fake.pid ]] && break; sleep 0.1; done" "$tmp/e/win-chrome-ensure"
  check "ensure: exe, port, lock, owners dir and log swapped for scratch ones (test touches nothing real)" "! grep -q 'Program Files/Google\|/tmp/wsl-windows-bridge\|/tmp/win-chrome-ensure' '$tmp/e/win-chrome-ensure' && grep -q 'seq 1 2' '$tmp/e/win-chrome-ensure' && grep -q 'seq 1 600.*fake.pid' '$tmp/e/win-chrome-ensure'"
  printf '#!/usr/bin/env bash\nprintf "{\\"windows_target\\":\\"127.0.0.1\\"}\\n"\n' >"$tmp/e/resolver"
  # stand-ins. fake-chrome records its arguments and pid (cleanup() kills it) and whether it inherited the mutex fd.
  # win-pwsh: the process listing is $tmp/e/before until the stand-in Chrome has started, then $tmp/e/after, where @NONCE@
  # becomes the per-launch switch the stand-in was really given. It records every command text and the interop socket.
  {
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" >"%s"\necho $$ >"%s"\n' "$tmp/fake.args" "$tmp/fake.pid"
    printf '[[ -e /proc/$$/fd/200 ]] && : >"%s"\n' "$tmp/e/fd200.leaked"
    printf '[[ -n ${STUB_SERVE-} ]] && exec python3 -I -m http.server %s --bind 127.0.0.1 --directory "%s"\nexec sleep 60\n' "$eport" "$tmp/e"
  } >"$tmp/e/fake-chrome"
  cat >"$tmp/e/win-pwsh" <<'EOF'
#!/usr/bin/env bash
d=$(dirname -- "$0"); t=$d/..
printf '%s\n' "$*" >>"$d/query.log"
printf '%s\n' "${WSL_INTEROP-unset}" >>"$d/interop.log"
rc=${STUB_PS_EXIT:-0}; out=''
if [[ $* == *taskkill* ]]; then
  printf '%s\n' "$*" >>"$d/kill.log"; rc=${STUB_KILL_EXIT:-0}
else
  if [[ -n ${STUB_PS_FLAKY-} && ! -e $d/flaked ]]; then : >"$d/flaked"; rc=1; fi
  if [[ -s $t/fake.pid ]]; then out=$(cat "$d/after"); else out=$(cat "$d/before"); fi
  nonce=$(grep -e '^--wsl-bridge-launch=' "$t/fake.args" 2>/dev/null)
  out=${out//@NONCE@/$nonce}
fi
jq -cn --arg s "$out" --argjson rc "$rc" '{stdout:$s,stderr:"",exit_code:$rc}'
EOF
  chmod +x "$tmp/e/resolver" "$tmp/e/fake-chrome" "$tmp/e/win-pwsh"
  mkdir -p "$tmp/e/wsl"
  python3 -I -c 'import socket,sys
for n in ("1_interop","own_interop"): socket.socket(socket.AF_UNIX).bind(sys.argv[1]+"/"+n)' "$tmp/e/wsl"
  sed -i "s|^readonly INTEROP_DIR=.*|readonly INTEROP_DIR=$tmp/e/wsl|" "$tmp/e/win-chrome-ensure"
  exe='"C:\Program Files\Google\Chrome\Application\chrome.exe"'
  ours="$exe --remote-debugging-port=$eport --user-data-dir=C:\\tmp\\playwright-chrome-profile --no-first-run about:blank"
  foreign="$exe --user-data-dir=\"C:\\tmp\\playwright-chrome-profile\""
  other="$exe --user-data-dir=C:\\tmp\\playwright-chrome-profile-2"
  stop_fake() { [[ -s $tmp/fake.pid ]] && kill "$(cat "$tmp/fake.pid")" 2>/dev/null; rm -f "$tmp/fake.pid"; }
  ensure_run() {   # $1 = listing before the launch, $2 = listing after it
    stop_fake
    rm -rf "$tmp/e/kill.log" "$tmp/e/query.log" "$tmp/e/interop.log" "$tmp/e/flaked" "$tmp/e/fd200.leaked" "$tmp/e/owners" "$tmp/fake.args"
    printf '%s\n' "$1" >"$tmp/e/before"; printf '%s\n' "$2" >"$tmp/e/after"
    out=$(WIN_CHROME_WATCH=0 WIN_CHROME_ENSURE_RESOLVE_WINDOWS_HOST_OVERRIDE="$tmp/e/resolver" timeout 60 "$tmp/e/win-chrome-ensure" --owner-pid $$ </dev/null 2>"$tmp/e/err"); rc=$?
  }
  gone() { local _; for _ in $(seq 1 30); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.1; done; return 1; }
  reason() { [[ $(jq -r .reason <<<"$out" 2>/dev/null) == "$1" ]]; }

  # nothing listens on $eport, so ensure launches the stand-in, never sees CDP come up, and takes the exit-5 timeout path
  ensure_run "111 $ours" "$(printf '111 %s\r\n222 %s @NONCE@\r\n333 %s\r\n777 %s\r\n888 %s --wsl-bridge-launch=other' "$ours" "$ours" "$exe" "$ours" "$ours")"
  check "ensure timeout: exit 5, reason timeout" "[[ $rc -eq 5 ]] && reason timeout"
  check "ensure timeout: the process it started is gone" "[[ -s '$tmp/fake.pid' ]] && gone \"\$(cat '$tmp/fake.pid')\""
  check "ensure timeout: the launch carries a nonce switch" "grep -qE '^--wsl-bridge-launch=[0-9a-f-]{8,}$' '$tmp/fake.args'"
  check "ensure timeout: kills the Windows Chrome carrying this launch's nonce (222)" "grep -q '/PID 222 ' '$tmp/e/kill.log'"
  check "ensure timeout: leaves earlier (111), operator's (333), someone else's new (777) and another launch's (888)" "! grep -qE '/PID (111|333|777|888) ' '$tmp/e/kill.log'"
  check "ensure query: PowerShell gets the quoted WQL filter" "grep -qF -- '-Filter \"Name='\\''chrome.exe'\\''\"' '$tmp/e/query.log'"
  first_nonce=$(grep -e '^--wsl-bridge-launch=' "$tmp/fake.args")
  ensure_run "" ""
  check "ensure: each launch gets its own nonce" "[[ -n '$first_nonce' ]] && ! grep -qxF -- '$first_nonce' '$tmp/fake.args'"
  STUB_KILL_EXIT=1 ensure_run "" "222 $ours @NONCE@"
  check "ensure: a failed taskkill is reported with its pid" "reason timeout && grep -q 'could not kill.*222' '$tmp/e/err'"
  STUB_PS_FLAKY=1 ensure_run "" ""
  check "ensure: one transient query failure is retried" "reason timeout && [[ -e '$tmp/fake.args' ]]"
  ensure_run "900 $exe --user-data-dir=C:/tmp/playwright-chrome-profile" ""
  check "ensure foreign: forward-slash profile spelling is recognised" "reason foreign_chrome_on_profile && [[ ! -e '$tmp/fake.pid' ]]"
  WSL_INTEROP="$tmp/e/gone" ensure_run "" ""
  check "ensure: without a usable WSL_INTEROP, win-pwsh gets the fallback socket" "grep -qxF '$tmp/e/wsl/1_interop' '$tmp/e/interop.log' && ! grep -vqxF '$tmp/e/wsl/1_interop' '$tmp/e/interop.log'"
  WSL_INTEROP="$tmp/e/wsl/own_interop" ensure_run "" ""
  check "ensure: a usable WSL_INTEROP is kept" "grep -qxF '$tmp/e/wsl/own_interop' '$tmp/e/interop.log'"

  # a TERM while waiting for the port runs the same cleanup
  sed -i 's|seq 1 2|seq 1 30|' "$tmp/e/win-chrome-ensure"
  stop_fake; rm -rf "$tmp/e/kill.log" "$tmp/fake.args"; : >"$tmp/e/before"; printf '222 %s @NONCE@\n' "$ours" >"$tmp/e/after"
  WIN_CHROME_WATCH=0 WIN_CHROME_ENSURE_RESOLVE_WINDOWS_HOST_OVERRIDE="$tmp/e/resolver" "$tmp/e/win-chrome-ensure" --owner-pid $$ </dev/null >/dev/null 2>&1 &
  ep=$!; pids+=("$ep")
  for _ in $(seq 1 100); do [[ -s $tmp/fake.pid ]] && break; sleep 0.1; done
  kill -TERM "$ep"; wait "$ep"; rc=$?
  check "ensure signal: exits non-zero, kills its launch, registers no owner" "[[ $rc -eq 143 ]] && gone \"\$(cat '$tmp/fake.pid')\" && grep -q '/PID 222 ' '$tmp/e/kill.log' && [[ ! -e '$tmp/e/owners/$$' ]]"
  sed -i 's|seq 1 30|seq 1 2|' "$tmp/e/win-chrome-ensure"
  check "ensure timeout: mutex fd 200 NOT inherited by the launched exe, lock is free" "[[ ! -e '$tmp/e/fd200.leaked' ]] && lock_free '$tmp/e/mutex.lock'"

  ensure_run "444 $foreign" "444 $foreign"
  check "ensure foreign: exit 5, reason foreign_chrome_on_profile" "[[ $rc -eq 5 ]] && reason foreign_chrome_on_profile"
  check "ensure foreign: nothing launched, nothing killed, no owner registered" "[[ ! -e '$tmp/fake.pid' && ! -e '$tmp/e/kill.log' && ! -e '$tmp/e/owners/$$' ]]"
  ensure_run "" "555 $foreign"
  check "ensure foreign appearing during launch: named, not killed" "[[ $rc -eq 5 ]] && reason foreign_chrome_on_profile && [[ ! -e '$tmp/e/kill.log' ]]"
  ensure_run "666 $other" "666 $other"
  check "ensure: a profile whose name only starts the same is not foreign" "reason timeout && [[ ! -e '$tmp/e/kill.log' ]]"
  STUB_PS_EXIT=1 ensure_run "" ""
  check "ensure: process query fails -> process_query_failed, nothing launched" "[[ $rc -eq 69 ]] && reason process_query_failed && [[ ! -e '$tmp/fake.pid' ]]"

  sed -i 's|seq 1 2|seq 1 30|' "$tmp/e/win-chrome-ensure"
  STUB_SERVE=1 ensure_run "" ""
  check "ensure: a Chrome that comes up is reported launched, registered, left running" "[[ $rc -eq 0 ]] && jq -e '.ready and .action==\"launched\"' <<<'$out' >/dev/null && [[ -e '$tmp/e/owners/$$' && ! -e '$tmp/e/kill.log' ]] && kill -0 \"\$(cat '$tmp/fake.pid')\""
fi

# --- launchers in a sandbox: every outside effect is a stand-in that records itself in $calls ------------------------------
launchers='win-chrome-ensure win-chrome-kill win-chrome-real win-chrome-real-hold win-chrome-signin win-chrome-watch chrome-devtools-mcp-windows playwright-mcp-windows'
sandbox() {   # $1 = dir that becomes a repo with bin/ copies of the launchers and stand-ins for everything they reach
  local r=$1 n
  calls=$r/calls.log
  mkdir -p "$r/bin" "$r/path" "$r/tools/browser-real-agent"; : >"$calls"; : >"$r/tools/browser-real-agent/holder.mjs"
  for n in $launchers; do
    sed -e "s|/mnt/c/Program Files/Google/Chrome/Application/chrome.exe|$r/path/chrome|g" \
        -e "s|^readonly CDP_PORT=19222|readonly CDP_PORT=$(free_port)|" \
        -e "s|/tmp/wsl-windows-bridge|$r/state|g" -e "s|/tmp/win-chrome-ensure-chrome.log|$r/chrome.log|" \
        -e "s|/tmp/win-chrome-watch.log|$r/watch.log|" -e 's|seq 1 30|seq 1 2|' "$repo/bin/$n" >"$r/bin/$n"
    chmod +x "$r/bin/$n"
  done
  printf '#!/usr/bin/env bash\necho resolver >>"%s"\nprintf "{\\"windows_target\\":\\"127.0.0.1\\"}\\n"\n' "$calls" >"$r/bin/resolve-windows-host"
  printf '#!/usr/bin/env bash\necho pwsh >>"%s"\nprintf "{\\"stdout\\":\\"\\",\\"stderr\\":\\"\\",\\"exit_code\\":0}\\n"\n' "$calls" >"$r/bin/win-pwsh"
  for n in chrome npx node; do printf '#!/usr/bin/env bash\necho "%s $*" >>"%s"\n' "$n" "$calls" >"$r/path/$n"; chmod +x "$r/path/$n"; done
  chmod +x "$r/bin/resolve-windows-host" "$r/bin/win-pwsh"
  if grep -l 'Program Files/Google\|/tmp/wsl-windows-bridge' "$r"/bin/*; then echo "FAIL sandbox $r still reaches real paths"; exit 1; fi
}

# --- --help / -h: exit 0, usage, no side effect -----------------------------------------------------------------------------
if has help; then
  sandbox "$tmp/h"
  for n in $launchers; do
    for flag in --help -h; do
      : >"$calls"
      out=$(PATH="$tmp/h/path:$PATH" WIN_CHROME_SIGNIN_CHROME_EXE="$tmp/h/path/chrome" timeout 20 "$tmp/h/bin/$n" "$flag" </dev/null 2>/dev/null); rc=$?
      sleep 0.2
      check "help: $n $flag -> exit 0 with usage, nothing called" "[[ $rc -eq 0 && \$out == *Usage:* && ! -s '$calls' && ! -e '$tmp/h/state-chrome-owners.lock' ]]"
    done
  done
  : >"$calls"
  PATH="$tmp/h/path:$PATH" timeout 20 "$tmp/h/bin/win-chrome-kill" --force --help >/dev/null 2>&1; rc=$?
  check "help: win-chrome-kill --force --help kills nothing" "[[ $rc -eq 0 && ! -s '$calls' ]]"
fi

# --- launchers reached through a symlink (another project's bin/) find their siblings ----------------------------------------
if has symlink; then
  sandbox "$tmp/s"
  # only the launcher under test is linked, so no sibling is found next to the link by luck
  via() { rm -rf "$tmp/elsewhere"; mkdir -p "$tmp/elsewhere/bin"; ln -s "$tmp/s/bin/$1" "$tmp/elsewhere/bin/$1"; : >"$calls"; out=$(PATH="$tmp/s/path:$PATH" WIN_CHROME_WATCH=0 timeout 40 "$tmp/elsewhere/bin/$1" "${@:2}" </dev/null 2>&1); }
  via win-chrome-ensure --owner-pid $$
  check "symlink: win-chrome-ensure finds resolve-windows-host" "grep -qx resolver '$calls'"
  via win-chrome-kill --force
  check "symlink: win-chrome-kill finds win-pwsh" "grep -qx pwsh '$calls'"
  WIN_CHROME_REAL_APF="$tmp/s/absent" via win-chrome-real --no-launch
  check "symlink: win-chrome-real finds resolve-windows-host" "grep -qx resolver '$calls'"
  via win-chrome-real-hold ensure 0123abcd
  check "symlink: win-chrome-real-hold finds the repo" "[[ \$out == *playwright_core_missing* ]]"
  via win-chrome-watch http://127.0.0.1:1 1
  check "symlink: win-chrome-watch finds tools/" "grep -q '^node $tmp/s/bin/../tools/chrome-slot-window.mjs' '$calls'"
  # the MCP wrappers: stand-in ensure so only their own sibling lookup is under test
  printf '#!/usr/bin/env bash\necho ensure >>"%s"\nprintf "{\\"ready\\":true,\\"cdp_url\\":\\"http://127.0.0.1:1\\"}\\n"\n' "$calls" >"$tmp/s/bin/win-chrome-ensure"
  for n in chrome-devtools-mcp-windows playwright-mcp-windows; do
    via "$n"
    check "symlink: $n finds win-chrome-ensure" "grep -qx ensure '$calls' && grep -q '^npx ' '$calls'"
  done
  printf '#!/usr/bin/env bash\nprintf "{\\"ready\\":false,\\"reason\\":\\"foreign_chrome_on_profile\\"}\\n"\nexit 5\n' >"$tmp/s/bin/win-chrome-ensure"
  for n in chrome-devtools-mcp-windows playwright-mcp-windows; do
    via "$n"; rc=$?
    check "wrapper: $n passes on ensure's refusal reason and exit code" "[[ $rc -eq 5 && \$out == *foreign_chrome_on_profile* ]] && ! grep -q '^npx ' '$calls'"
  done
  printf '#!/usr/bin/env bash\necho kill >>"%s"\n' "$calls" >"$tmp/s/bin/win-chrome-kill"
  for n in chrome-devtools-mcp-windows playwright-mcp-windows; do
    via "$n"
    check "wrapper: $n runs no kill when ensure refused" "! grep -qx kill '$calls'"
  done
  export WIN_CHROME_OWNERS_DIR_OVERRIDE="$tmp/s/owners"; mkdir -p "$tmp/s/owners"
  printf '#!/usr/bin/env bash\n: >"%s/$2"\nprintf "{\\"ready\\":true,\\"cdp_url\\":\\"http://127.0.0.1:1\\"}\\n"\n' "$tmp/s/owners" >"$tmp/s/bin/win-chrome-ensure"
  for n in chrome-devtools-mcp-windows playwright-mcp-windows; do
    via "$n"
    check "wrapper: $n still releases ownership after a successful ensure" "grep -qx kill '$calls'"
  done
  # Each TERM below is sent only once the wrapper has got as far as the case needs: a fixed pause is too short on a slow host.
  wait_until() { local _; for _ in $(seq 1 200); do eval "$1" && return 0; sleep 0.1; done; return 1; }
  # TERM while ensure is still running: release what it registered, and never start the server
  printf '#!/usr/bin/env bash\n: >"%s/$2"\nsleep 3\nprintf "{\\"ready\\":true,\\"cdp_url\\":\\"http://127.0.0.1:1\\"}\\n"\n' "$tmp/s/owners" >"$tmp/s/bin/win-chrome-ensure"
  for n in chrome-devtools-mcp-windows playwright-mcp-windows; do
    : >"$calls"
    PATH="$tmp/s/path:$PATH" "$tmp/s/bin/$n" </dev/null >/dev/null 2>&1 &
    w=$!; wait_until "[[ -e '$tmp/s/owners/$w' ]]"; kill -TERM "$w"; wait "$w"; rc=$?
    check "wrapper: $n stopped during ensure releases ownership and starts no server" "[[ $rc -eq 143 ]] && grep -qx kill '$calls' && ! grep -q '^npx ' '$calls'"
  done
  # a second TERM while cleanup waits out a TERM-ignoring server must not skip the release
  printf '#!/usr/bin/env bash\n: >"%s/$2"\nprintf "{\\"ready\\":true,\\"cdp_url\\":\\"http://127.0.0.1:1\\"}\\n"\n' "$tmp/s/owners" >"$tmp/s/bin/win-chrome-ensure"
  printf '#!/usr/bin/env bash\ntrap "" TERM\necho npx >>"%s"\nsleep 20\n' "$calls" >"$tmp/s/path/stubborn-npx"; chmod +x "$tmp/s/path/stubborn-npx"
  for n in chrome-devtools-mcp-windows playwright-mcp-windows; do
    : >"$calls"
    WIN_MCP_NPX="$tmp/s/path/stubborn-npx" PATH="$tmp/s/path:$PATH" "$tmp/s/bin/$n" </dev/null >/dev/null 2>&1 &
    w=$!; wait_until "grep -qx npx '$calls'"; kill -TERM "$w"; sleep 1; kill -TERM "$w" 2>/dev/null; wait "$w"
    check "wrapper: $n releases ownership despite a second TERM" "grep -qx kill '$calls'"
  done
  check "wrapper: no trap replaces the signal exits" "! grep -E '^ *trap [^#]*_cleanup[^#]*(INT|TERM)' '$tmp/s/bin/playwright-mcp-windows' '$tmp/s/bin/chrome-devtools-mcp-windows'"
  unset WIN_CHROME_OWNERS_DIR_OVERRIDE
fi

# --- PowerShell: parse, mocked logic, read-only live detector --------------------------------------------------------
if has ps || has psstatic; then
  if [[ -z ${WSL_INTEROP-} || ! -S ${WSL_INTEROP-} ]]; then
    echo "SKIP ps group: no WSL_INTEROP socket (cannot reach powershell)"
  else
    win() { wslpath -w "$1"; }
    run_ps() {   # $1 = command text; prints the PowerShell stdout, returns its exit code
      local env_json; env_json=$("$repo/bin/win-pwsh" -Command "$1") || return 70
      jq -r '.stdout' <<<"$env_json"
    }
    ps_results() {   # $1 name, $2 PowerShell stdout, $3 minimum PASS lines: a run that dies half way must not look like a pass
      local name=$1 out=$2 min=$3 line n=0
      [[ -n $out ]] || { echo "FAIL $name: no output from PowerShell"; fails=$((fails+1)); return; }
      while IFS= read -r line; do case "$line" in PASS*) echo "$line"; n=$((n+1)) ;; FAIL*) echo "$line"; fails=$((fails+1)) ;; esac; done <<<"$out"
      (( n >= min )) || { echo "FAIL $name: only $n PASS lines, expected at least $min (run aborted?)"; fails=$((fails+1)); }
    }
    heal_w=$(win "$heal_src"); install_w=$(win "$install_src")
    h_script_w=$(win "$here/test-heal-script.ps1"); h_static_w=$(win "$here/test-heal-static.ps1")
    load() { printf '([scriptblock]::Create((Get-Content -Raw -LiteralPath '"'%s'"')))' "$1"; }
    gw=$(ip -4 route show default | awk '{print $3; exit}')

    out=$(run_ps "\$global:StaticFile='$heal_w'; \$global:StaticKind='heal'; . $(load "$h_static_w")")
    ps_results "heal static" "$out" 7
    out=$(run_ps "\$global:StaticFile='$install_w'; \$global:StaticKind='install'; . $(load "$h_static_w")")
    ps_results "install static" "$out" 3
    # Everything below LOADS the script (with -NoRun) and so must never be pointed at a pre-fix file, whose main body would execute: use TESTS=psstatic for those.
    if has ps; then
    out=$(run_ps "\$g=$(load "$heal_w"); . \$g -NoRun; \$global:HealMode='mock'; . $(load "$h_script_w")")
    ps_results "heal mocked logic" "$out" 30
    # The portproxy exists only under NAT; in mirrored mode the default gateway is the real router, which is never probed.
    accepts() { timeout 2 bash -c "exec 3<>/dev/tcp/$gw/$1" 2>/dev/null; }
    mode=$(/usr/bin/wslinfo --networking-mode)
    live_ip='' min=8
    if [[ -z $mode ]]; then
      fails=$((fails + 1)); echo "FAIL installer live probe: wslinfo returned no networking mode"
    elif [[ $mode != nat ]]; then
      echo "SKIP installer live probe: networking mode is '$mode', not nat (no WSL portproxy)"
    elif ! accepts 9222; then
      echo "SKIP installer live probe: $gw:9222 does not accept connections from WSL (no portproxy listener)"
    else
      live_ip=$gw min=10
    fi
    out=$(run_ps "\$g=$(load "$install_w"); . \$g -NoRun; \$global:HealMode='install-logic'; \$global:LiveIp='$live_ip'; . $(load "$h_static_w")")
    ps_results "install logic" "$out" "$min"
    if [[ $mode == nat ]] && accepts 9222 && accepts 19222; then
      out=$(run_ps "\$g=$(load "$heal_w"); . \$g -NoRun; \$global:HealMode='live'; \$global:LiveIp='$gw'; . $(load "$h_script_w")")
      ps_results "heal live detector" "$out" 3
    else
      echo "SKIP live detector: needs nat mode (now '$mode') with 9222 and 19222 accepting on the gateway"
    fi
    fi
  fi
fi

(( fails == 0 )) && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
