#!/usr/bin/env bash
#
# Hermetic regression harness for bin/win-open-trigger-server / scripts/win-open-trigger-server.mjs.
# Uses WIN_OPEN_TRIGGER_PORT (a fixed, unlikely-collision test port, never the real default 8767)
# and WIN_OPEN_TRIGGER_WOU_OVERRIDE (a capture stub standing in for bin/win-open-url) so no test
# run ever binds the real service port or shells out to the real win-open-url/PowerShell/browser.

set -u
set -o pipefail

fail_case() {
  printf 'FAIL %s: %s\n' "$1" "$2" >&2
  exit 1
}

if ! repo_root=$(cd -- "$(/usr/bin/dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P); then
  fail_case setup 'could not resolve repository root'
fi
readonly repo_root

readonly SERVER_BIN="$repo_root/bin/win-open-trigger-server"
readonly TEST_PORT=18767

readonly INTEROPLESS_PORT=18768

for required_path in "$SERVER_BIN" /usr/bin/curl /usr/bin/ss; do
  [[ -x "$required_path" ]] || fail_case setup "required executable is missing or unusable: $required_path"
done

work_dir=$(mktemp -d) || fail_case setup 'mktemp -d failed'
cleanup() {
  [[ -n "${server_pid:-}" ]] && kill "$server_pid" 2>/dev/null
  [[ -n "${interopless_pid:-}" ]] && kill "$interopless_pid" 2>/dev/null
  [[ -n "${fake_interop_pid:-}" ]] && kill "$fake_interop_pid" 2>/dev/null
  rm -rf -- "$work_dir"
}
trap cleanup EXIT

# A real unix socket of our own, so the interop-precondition assertions below are decided by this
# harness rather than by whatever $WSL_INTEROP the invoking shell happens to carry. The server
# checks WSL_INTEROP exactly as bin/win-pwsh does (set, and `-S`), so a genuine socket here is
# indistinguishable from the live one -- and nothing is ever written to it.
readonly fake_interop="$work_dir/fake-interop.sock"
node -e 'require("node:net").createServer().listen(process.argv[1], () => {}); setTimeout(() => {}, 1 << 30);' \
  "$fake_interop" &
fake_interop_pid=$!
for _ in $(seq 1 50); do
  [[ -S "$fake_interop" ]] && break
  sleep 0.1
done
[[ -S "$fake_interop" ]] || fail_case setup 'could not create the stand-in interop socket'

# Capture stub standing in for bin/win-open-url: records its sole argv value, then prints the
# JSON envelope named by $STUB_RESPONSE_FILE and exits with $STUB_EXIT_CODE -- reused across
# cases below by rewriting those two env vars between curl calls.
stub_wou="$work_dir/stub-win-open-url"
cat > "$stub_wou" <<'STUB'
#!/usr/bin/env bash
printf '%s' "$1" > "$STUB_ARGV_CAPTURE"
cat "$STUB_RESPONSE_FILE"
exit "${STUB_EXIT_CODE:-0}"
STUB
chmod +x "$stub_wou"

export WIN_OPEN_TRIGGER_PORT="$TEST_PORT"
export WIN_OPEN_TRIGGER_WOU_OVERRIDE="$stub_wou"
export WSL_INTEROP="$fake_interop"
export STUB_ARGV_CAPTURE="$work_dir/argv-capture"
export STUB_RESPONSE_FILE="$work_dir/response.json"
export STUB_EXIT_CODE=0

# Local targets must exist, so they are real files of this harness. The server accepts /home/... input, so /home/../<path> reaches them
# wherever mktemp put them; WIN_OPEN_TRIGGER_DRIVE_ROOT stands in for /mnt, so C:\x is $files/mnt/c/x.
mkdir -p "$work_dir/files/mnt/c" "$work_dir/files/linux" || fail_case setup 'could not create the stand-in files'
files=$(cd -- "$work_dir/files" && pwd -P)
export WIN_OPEN_TRIGGER_DRIVE_ROOT="$files/mnt"

printf '{"opened":true,"reason":"ok","url":"https://example.com"}\n' > "$STUB_RESPONSE_FILE"

(cd -- "$work_dir" && exec "$SERVER_BIN") &
server_pid=$!

# Poll /health rather than a fixed sleep -- avoids a flaky race against the listener actually
# being bound yet.
healthy=false
for _ in $(seq 1 50); do
  if /usr/bin/curl -sf -o /dev/null "http://127.0.0.1:$TEST_PORT/health"; then
    healthy=true
    break
  fi
  sleep 0.1
done
[[ "$healthy" == true ]] || fail_case startup 'server did not become healthy within 5s'

# --- Case: successful open, target reaches win-open-url unmangled ---
resp=$(/usr/bin/curl -s "http://127.0.0.1:$TEST_PORT/open?u=https%3A%2F%2Fexample.com")
[[ "$resp" == *'Opened'* ]] || fail_case success "expected a success page, got: $resp"
[[ "$(cat "$STUB_ARGV_CAPTURE")" == 'https://example.com' ]] ||
  fail_case success "stub did not receive the decoded target unmangled: $(cat "$STUB_ARGV_CAPTURE")"

# --- Case: a target outside the allowlist is rejected with 400 and never reaches win-open-url ---
rm -f "$STUB_ARGV_CAPTURE"
status=$(/usr/bin/curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$TEST_PORT/open?u=ftp%3A%2F%2Fexample.com")
[[ "$status" == '400' ]] || fail_case rejected "expected 400 for a disallowed scheme, got $status"
[[ -f "$STUB_ARGV_CAPTURE" ]] &&
  fail_case rejected 'stub was invoked despite a rejected target -- the allowlist did not gate the call'

# --- Case: missing u param -> 400 ---
status=$(/usr/bin/curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$TEST_PORT/open")
[[ "$status" == '400' ]] || fail_case missing-param "expected 400 for a missing u param, got $status"

# --- Case: win-open-url itself reports failure -> 502, never a silent 200 ---
printf '{"opened":false,"reason":"launch_failed","detail":"boom"}\n' > "$STUB_RESPONSE_FILE"
export STUB_EXIT_CODE=74
status=$(/usr/bin/curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$TEST_PORT/open?u=https%3A%2F%2Fexample.com")
[[ "$status" == '502' ]] || fail_case wou-failure "expected 502 when win-open-url reports failure, got $status"

# --- Case: a metacharacter-laden target that matches the allowlist shape reaches win-open-url
# as ONE literal argv value, proving execFile never routes through a shell (no injection surface)
printf '{"opened":true,"reason":"ok","url":"x"}\n' > "$STUB_RESPONSE_FILE"
export STUB_EXIT_CODE=0
rm -f "$STUB_ARGV_CAPTURE"
metachar_file="$files/linux/x;>pwned \$(touch pwned).txt"
: > "$metachar_file"
/usr/bin/curl -s -G "http://127.0.0.1:$TEST_PORT/open" --data-urlencode "u=/home/..$metachar_file" >/dev/null
[[ "$(cat "$STUB_ARGV_CAPTURE" 2>/dev/null)" == "$metachar_file" ]] ||
  fail_case injection "expected the metacharacter target to reach the stub as one literal argv value: $(cat "$STUB_ARGV_CAPTURE" 2>/dev/null)"
[[ ! -e "$work_dir/pwned" ]] ||
  fail_case injection 'metacharacter target was shell-interpreted -- a side-effect file was created'

# --- Case: a control character in the target is rejected with 400 AND does not kill the server ---
# Regression guard for the real defect: `\S` in the old allowlist matched NUL, so the target reached
# execFile, which rejects a NUL-bearing argv value with ERR_INVALID_ARG_VALUE -- taking the whole
# listener down (measured: the follow-up request below got a connection reset before the fix). The
# follow-up assertion, not the 400, is the actual regression guard.
rm -f "$STUB_ARGV_CAPTURE"
status=$(/usr/bin/curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$TEST_PORT/open?u=http%3A%2F%2Fx%00%2Fy")
[[ "$status" == '400' ]] || fail_case control-char "expected 400 for a NUL-bearing target, got $status"
[[ -f "$STUB_ARGV_CAPTURE" ]] &&
  fail_case control-char 'stub was invoked for a NUL-bearing target -- the allowlist did not gate the call'
status=$(/usr/bin/curl -s -m 3 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$TEST_PORT/health")
[[ "$status" == '200' ]] ||
  fail_case control-char "server did not answer a follow-up request after a NUL-bearing target (got '$status') -- it crashed"

# --- Case: a newline-bearing target is rejected too (the anchoring half of the same regex) ---
status=$(/usr/bin/curl -s -o /dev/null -w '%{http_code}' -G "http://127.0.0.1:$TEST_PORT/open" \
  --data-urlencode 'u=/home/user/x
https://evil.test')
[[ "$status" == '400' ]] || fail_case control-char "expected 400 for a newline-bearing target, got $status"

# --- Local targets: what is opened and what is refused ---
# open_code TARGET: requests it and prints the status; the argv capture is from this request alone.
open_code() {
  rm -f "$STUB_ARGV_CAPTURE"
  /usr/bin/curl -s -o /dev/null -w '%{http_code}' -G "http://127.0.0.1:$TEST_PORT/open" --data-urlencode "u=$1"
}
refused() {
  local code
  code=$(open_code "$1")
  [[ "$code" == '400' ]] || fail_case runs-programs "expected 400 for $1, got $code (stub got: $(cat "$STUB_ARGV_CAPTURE" 2>/dev/null))"
  [[ -f "$STUB_ARGV_CAPTURE" ]] && fail_case runs-programs "win-open-url was invoked for $1"
  return 0
}
# opens TARGET EXPECTED: win-open-url gets exactly EXPECTED; a local one holds no link, so wslpath has nothing left to resolve.
opens() {
  local code got
  code=$(open_code "$1")
  got=$(cat "$STUB_ARGV_CAPTURE" 2>/dev/null)
  [[ "$code" == '200' && "$got" == "$2" ]] || fail_case opens "expected $1 to open as $2, got $code and: $got"
  [[ "$got" != /* || "$(realpath -e -- "$got")" == "${got%/}" ]] || fail_case opens "a link is left in what was handed on: $got"
}
in_home() { printf '/home/..%s' "$1"; }
make() { local f; for f in "$@"; do mkdir -p "$(dirname -- "$f")" && : > "$f" || fail_case setup "could not create $f"; done; }

# Spaces are ordinary: bin/win-open-url passes the value as one argv and quotes it for PowerShell.
printf '{"opened":true,"reason":"path_normalized","url":"file:///C:/Program%%20Files/x"}\n' > "$STUB_RESPONSE_FILE"
make "$files/linux/Jane Doe/report draft.pdf" "$files/mnt/c/Program Files/Common Files/read me.txt"
opens "$(in_home "$files/linux/Jane Doe/report draft.pdf")" "$files/linux/Jane Doe/report draft.pdf"
opens 'C:\Program Files\Common Files\read me.txt' "$files/mnt/c/Program Files/Common Files/read me.txt"
printf '{"opened":true,"reason":"ok","url":"https://example.com"}\n' > "$STUB_RESPONSE_FILE"

# A click never runs a program. Windows starts the handler the file name calls for, so .exe, .bat, .ps1, .lnk ... would run without
# any question. Each file exists, so only its name can get it refused; the later ones look like documents and are not.
c=$files/mnt/c
for bad in evil.bat evil.exe evil.PS1 EVIL.BaT evil.lnk run.sh no-extension evil.docm 'evil.bat.' 'evil.bat ' 'evil%2Ebat' \
  'evil.bat#.txt' 'evil.bat?.txt' 'evil.bat:s.txt' 'notes.txt.' 'notes.txt '
do
  make "$c/$bad"
  refused "$(in_home "$c/$bad")"
  refused "C:\\$bad"
done
refused 'C:\evil.bat\'
refused 'C:\evil.bat::$DATA.txt'
refused "$(in_home "$c/evil.txt%00.bat")"
refused "$(in_home "$c/absent.txt")"      # Windows may go looking for "absent.txt.exe"
refused 'C:\absent.txt'

# Links: the file behind them is what Windows gets (wslpath follows them), so it is what is judged and handed on.
make "$c/sub/evil.bat" "$c/sub/ok.txt" "$c/report.PdF" "$c/tools./a.txt" "$c/tools /a.txt" "$c/p%2E/a.txt"
ln -s evil.bat "$c/doc.txt"                                  # relative
ln -s "$c/evil.exe" "$c/abs.pdf"                             # absolute
ln -s doc.txt "$c/chain.png"; ln -s chain.png "$c/chain2.md" # chain
ln -s EVIL.BaT "$c/Odd.TxT"                                  # odd case on both ends
ln -s 'evil.bat.' "$c/dot.txt"; ln -s 'evil.bat ' "$c/space.txt"
ln -s evil.bat "$c/trailing.txt."; ln -s evil.bat "$c/trailing.txt "
ln -s evil.bat "$c/notes"                                    # no extension at all
ln -s sub "$c/dirlink"                                       # folder
ln -s loop.txt "$c/loop.txt"; ln -s gone.txt "$c/dangling.txt"
ln -s 'tools./a.txt' "$c/dotdir.txt"; ln -s 'tools /a.txt' "$c/spacedir.txt"; ln -s 'p%2E/a.txt' "$c/percentdir.txt"
# a name that is not UTF-8 comes back altered from realpath, and the altered name can be a link to something else
make "$c/"$'a\xff.txt'; ln -s $'a\xff.txt' "$c/bytes.txt"; ln -s evil.bat "$c/"$'a\xef\xbf\xbd.txt'
for link in doc.txt abs.pdf chain.png chain2.md Odd.TxT dot.txt space.txt 'trailing.txt.' 'trailing.txt ' notes dirlink/evil.bat \
  loop.txt dangling.txt dotdir.txt spacedir.txt percentdir.txt bytes.txt
do
  refused "$(in_home "$c/$link")"
  refused "C:\\${link//\//\\}"
done

ln -s sub/ok.txt "$c/latest.md"; ln -s report.PdF "$c/Report.TXT"; ln -s sub "$c/folder.txt"
opens "$(in_home "$c/latest.md")" "$c/sub/ok.txt"
opens 'C:\latest.md' "$c/sub/ok.txt"
opens "$(in_home "$c/Report.TXT")" "$c/report.PdF"
opens 'C:/dirlink/ok.txt' "$c/sub/ok.txt"
make "$files/linux/log 12:00.txt"                           # ":" is an ordinary character off a Windows drive
opens "$(in_home "$files/linux/log 12:00.txt")" "$files/linux/log 12:00.txt"
opens 'https://example.com/get/setup.exe?a=%20#b' 'https://example.com/get/setup.exe?a=%20#b'
# A folder opens, and is passed with a trailing separator so that Windows cannot start a "name.exe" lying beside it.
opens "$(in_home "$c/sub")" "$c/sub/"
opens "$(in_home "$c/dirlink")" "$c/sub/"
opens "$(in_home "$c/folder.txt")" "$c/sub/"
opens 'C:\dirlink\' "$c/sub/"
opens '/home/.' '/home/'

# --- Origin guard: a ShellExecute-backed endpoint must refuse browser-issued cross-site requests ---
# Every rejected case below must be a 403 AND must never reach the stub.
guard_case() {
  local label=$1
  shift
  rm -f "$STUB_ARGV_CAPTURE"
  local code
  code=$(/usr/bin/curl -s -o /dev/null -w '%{http_code}' "$@" \
    "http://127.0.0.1:$TEST_PORT/open?u=https%3A%2F%2Fexample.com")
  [[ "$code" == '403' ]] || fail_case "$label" "expected 403, got $code"
  [[ -f "$STUB_ARGV_CAPTURE" ]] &&
    fail_case "$label" 'win-open-url was invoked despite the request being refused'
  return 0
}

guard_case origin-hostile -H 'Origin: https://evil.example.com'
guard_case origin-loopback-lookalike -H 'Origin: http://localhost.evil.example.com'
guard_case sec-fetch-cross-site -H 'Sec-Fetch-Site: cross-site'
guard_case sec-fetch-same-site -H 'Sec-Fetch-Site: same-site'
# DNS rebinding: the attacker's name resolves to 127.0.0.1, so the connection succeeds -- but the
# browser still sends the attacker's own name in Host. This is the check that stops it.
guard_case host-rebinding -H 'Host: evil.example.com:8767'
guard_case host-wrong-port -H "Host: 127.0.0.1:$(( TEST_PORT + 1 ))"

# --- Case: a plain top-level navigation (the real use case) still succeeds ---
# This is what a browser sends when the operator clicks a rendered link: Sec-Fetch-Site: none, no
# Origin, Host set to the loopback authority from the URL. It MUST NOT be caught by the guard.
rm -f "$STUB_ARGV_CAPTURE"
resp=$(/usr/bin/curl -s \
  -H 'Sec-Fetch-Site: none' -H 'Sec-Fetch-Mode: navigate' -H 'Sec-Fetch-Dest: document' \
  -H 'Upgrade-Insecure-Requests: 1' \
  "http://127.0.0.1:$TEST_PORT/open?u=https%3A%2F%2Fexample.com")
[[ "$resp" == *'Opened'* ]] ||
  fail_case navigation "a top-level-navigation-shaped request was refused -- the real use case is broken: $resp"
[[ "$(cat "$STUB_ARGV_CAPTURE" 2>/dev/null)" == 'https://example.com' ]] ||
  fail_case navigation 'the navigation-shaped request did not reach win-open-url'

# --- Case: same-origin (Sec-Fetch-Site: same-origin, Origin from this very server) is accepted ---
rm -f "$STUB_ARGV_CAPTURE"
status=$(/usr/bin/curl -s -o /dev/null -w '%{http_code}' \
  -H 'Sec-Fetch-Site: same-origin' -H "Host: localhost:$TEST_PORT" \
  "http://127.0.0.1:$TEST_PORT/open?u=https%3A%2F%2Fexample.com")
[[ "$status" == '200' ]] || fail_case same-origin "expected 200 for a same-origin loopback request, got $status"

# --- Case: /health reports the interop precondition, not just liveness ---
health_body=$(/usr/bin/curl -s "http://127.0.0.1:$TEST_PORT/health")
[[ "$health_body" == *'"interop_ok":true'* ]] ||
  fail_case health "expected /health to report interop_ok:true with a live socket, got: $health_body"

# A second, short-lived instance whose WSL_INTEROP points at nothing -- the exact shape of this
# branch's own real failure (systemd --user not inheriting the socket): the listener is up and the
# unit is active, but every click would 502 two hops down. /health must say so with a 503.
(
  export WIN_OPEN_TRIGGER_PORT="$INTEROPLESS_PORT"
  export WSL_INTEROP="$work_dir/definitely-not-a-socket"
  exec "$SERVER_BIN"
) &
interopless_pid=$!
interopless_code=''
for _ in $(seq 1 50); do
  interopless_code=$(/usr/bin/curl -s -m 3 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$INTEROPLESS_PORT/health")
  [[ "$interopless_code" == '000' ]] || break
  sleep 0.1
done
[[ "$interopless_code" == '503' ]] ||
  fail_case health-interop "expected 503 from /health when WSL_INTEROP is not a live socket, got $interopless_code"
health_body=$(/usr/bin/curl -s "http://127.0.0.1:$INTEROPLESS_PORT/health")
[[ "$health_body" == *'"interop_ok":false'* ]] ||
  fail_case health-interop "expected interop_ok:false in the degraded health body, got: $health_body"
kill "$interopless_pid" 2>/dev/null
interopless_pid=''

# --- Case: bound to loopback only, never 0.0.0.0 ---
if /usr/bin/ss -ltn 2>/dev/null | /usr/bin/awk '{print $4}' | grep -q "^0\.0\.0\.0:$TEST_PORT\$"; then
  fail_case binding 'server is listening on 0.0.0.0, not 127.0.0.1 only'
fi

# --- Case: default port is 8767 ---
# Either the "listening on" line or the bind error names the port, so a busy 8767 cannot flake this.
(
  unset WIN_OPEN_TRIGGER_PORT
  exec timeout 3 "$SERVER_BIN" 2>"$work_dir/default-port.log"
)
/usr/bin/grep -q '127\.0\.0\.1:8767' "$work_dir/default-port.log" ||
  fail_case default-port "server did not default to port 8767: $(cat "$work_dir/default-port.log")"
/usr/bin/grep -q 'WIN_OPEN_TRIGGER_PORT:-8767' "$repo_root/tools/check-win-open-trigger-health.sh" ||
  fail_case default-port 'the health check does not default to port 8767'

# --- Case: the unit starts the checkout through the stable link (tools/link-stable-path.sh) ---
exec_start=$(/usr/bin/sed -n 's/^ExecStart=//p' "$repo_root/systemd/win-open-trigger.service")
[[ "$exec_start" == '%h/.local/share/wsl-windows-bridge/bin/win-open-trigger-server' ]] ||
  fail_case unit-path "unit ExecStart points elsewhere: $exec_start"

printf 'PASS all cases\n'
