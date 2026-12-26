#!/usr/bin/env bash
# bin/win-chrome-kill splices two constants into '...' PowerShell strings. PowerShell ends such a
# string at ' and at U+2018, U+2019, U+201A, U+201B, so all five are doubled. Runs a copy whose
# profile constant holds all five, beside a stand-in wrapper: no process is started or killed.
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P); repo="$here/.."
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

value=$'a\'b\xe2\x80\x98c\xe2\x80\x99d\xe2\x80\x9ae\xe2\x80\x9bf'
want=$'$ProfileDir = \'a\'\'b\xe2\x80\x98\xe2\x80\x98c\xe2\x80\x99\xe2\x80\x99d\xe2\x80\x9a\xe2\x80\x9ae\xe2\x80\x9b\xe2\x80\x9bf\''

mkdir -p "$tmp/bin"
while IFS= read -r line; do
  [[ $line == 'readonly PROFILE_DIR='* ]] && line="readonly PROFILE_DIR=$(printf '%q' "$value")"
  # --force takes the lock and writes the kill note: a launch of the shared Chrome must not see either
  [[ $line == 'readonly OWNERS_DIR='* ]] && line="readonly OWNERS_DIR=$(printf '%q' "$tmp/owners")"
  [[ $line == 'readonly LOCK_FILE='* ]] && line="readonly LOCK_FILE=$(printf '%q' "$tmp/owners.lock")"
  printf '%s\n' "$line"
done <"$repo/bin/win-chrome-kill" >"$tmp/bin/win-chrome-kill"
printf '#!/usr/bin/env bash\nprintf "%%s" "$2" >"%s"\nexit 1\n' "$tmp/script" >"$tmp/bin/win-pwsh"
chmod +x "$tmp/bin"/*
if grep -q '/tmp/wsl-windows-bridge' "$tmp/bin/win-chrome-kill"; then
  printf 'FAIL chrome-kill-quoting: the copy still reaches the shared lock and registry; not run\n' >&2
  exit 1
fi

"$tmp/bin/win-chrome-kill" --force >/dev/null 2>&1
got=$(grep '^\$ProfileDir = ' "$tmp/script")
if [[ $got != "$want" ]]; then
  printf 'FAIL chrome-kill-quoting: %s\n' "$got" >&2
  exit 1
fi
printf 'PASS chrome-kill-quoting\n'
