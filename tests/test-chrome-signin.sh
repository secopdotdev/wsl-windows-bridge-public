#!/usr/bin/env bash
# Headless tests for bin/win-chrome-signin. Never starts Chrome: every run is of a scratch copy whose default Chrome path is
# swapped for a stand-in, and the test aborts if the swap did not happen.
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
src="$here/../bin/win-chrome-signin"
default_exe='/mnt/c/Program Files/Google/Chrome/Application/chrome.exe'
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fails=0
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fails=$((fails+1)); fi; }

for name in default override; do
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" >"%s.part"\nmv "%s.part" "%s"\n' "$tmp/$name" "$tmp/$name" "$tmp/$name.args" >"$tmp/$name-chrome"
  chmod +x "$tmp/$name-chrome"
done
sed "s|$default_exe|$tmp/default-chrome|" "$src" >"$tmp/signin"; chmod +x "$tmp/signin"
if grep -q 'Program Files/Google' "$tmp/signin"; then echo "FAIL real Chrome path still in the scratch copy"; exit 1; fi
launched() { local _; for _ in $(seq 1 50); do [[ -e $tmp/$1.args ]] && return 0; sleep 0.1; done; return 1; }
none_launched() { sleep 0.3; [[ ! -e $tmp/default.args && ! -e $tmp/override.args ]]; }
reset() { rm -f "$tmp/default.args" "$tmp/override.args"; }

good='C:\tmp\gg-signin-0123456789abcdef'

"$tmp/signin" --profile-dir "$good" >/dev/null 2>&1; rc=$?
check "valid profile: exit 0" "[[ $rc -eq 0 ]]"
check "valid profile: default Chrome started" "launched default"
check "valid profile: fresh port and exactly this profile" "grep -qxF -- '--remote-debugging-port=0' '$tmp/default.args' && grep -qxF -- \"--user-data-dir=\$good\" '$tmp/default.args'"
check "default Chrome path unchanged" "grep -qF -- '$default_exe' '$src'"

reset
WIN_CHROME_SIGNIN_CHROME_EXE="$tmp/override-chrome" "$tmp/signin" --profile-dir "$good" >/dev/null 2>&1; rc=$?
check "override: exit 0" "[[ $rc -eq 0 ]]"
check "override: WIN_CHROME_SIGNIN_CHROME_EXE is the exe started" "launched override && [[ ! -e '$tmp/default.args' ]]"

reset
for bad in 'C:\tmp\playwright-chrome-profile' 'C:\tmp\gg-signin-0123456789abcde' 'C:\tmp\gg-signin-0123456789ABCDEF' \
           'C:\tmp\gg-signin-0123456789abcdef\..' 'D:\tmp\gg-signin-0123456789abcdef' 'C:/tmp/gg-signin-0123456789abcdef' ''; do
  "$tmp/signin" --profile-dir "$bad" >/dev/null 2>&1; rc=$?
  check "refused profile '$bad': exit 64" "[[ $rc -eq 64 ]]"
done
"$tmp/signin" >/dev/null 2>&1; rc=$?; check "no arguments: exit 64" "[[ $rc -eq 64 ]]"
"$tmp/signin" --bogus >/dev/null 2>&1; rc=$?; check "unknown argument: exit 64" "[[ $rc -eq 64 ]]"
check "refused runs started nothing" none_launched

WIN_CHROME_SIGNIN_CHROME_EXE="$tmp/absent" "$tmp/signin" --profile-dir "$good" >/dev/null 2>&1; rc=$?
check "missing Chrome exe: exit 69" "[[ $rc -eq 69 ]]"

reset
for flag in --help -h; do
  out=$("$tmp/signin" "$flag" 2>/dev/null); rc=$?
  check "$flag: exit 0 with usage on stdout" "[[ $rc -eq 0 && \$out == *Usage:* ]]"
done
"$tmp/signin" --profile-dir "$good" --help >/dev/null 2>&1; rc=$?
check "--help after a valid profile: exit 0" "[[ $rc -eq 0 ]]"
check "help runs started nothing" none_launched

(( fails == 0 )) && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
