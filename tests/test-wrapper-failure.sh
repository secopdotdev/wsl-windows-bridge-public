#!/usr/bin/env bash
# When bin/win-pwsh itself fails, each primitive reports the wrapper's real exit status.
# Runs copies of the primitives beside a stand-in wrapper: no Windows process is started or touched.
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P); repo="$here/.."
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fails=0

mkdir -p "$tmp/bin"
cp "$repo"/bin/win-query "$repo"/bin/win-kill "$repo"/bin/win-launch "$repo"/bin/win-chrome-kill "$tmp/bin/"
printf '#!/usr/bin/env bash\nexit 69\n' >"$tmp/bin/win-pwsh"
printf '#!/usr/bin/env bash\n' >"$tmp/target.exe"
chmod +x "$tmp/bin"/* "$tmp/target.exe"
# win-chrome-kill --force takes the lock and writes the kill note: not the shared ones
sed -i "s|/tmp/wsl-windows-bridge|$tmp/state|g" "$tmp/bin/win-chrome-kill"
if grep -q '/tmp/wsl-windows-bridge' "$tmp/bin/win-chrome-kill"; then
  echo 'FAIL the copy of win-chrome-kill still reaches the shared lock and registry; nothing run' >&2
  exit 1
fi

# run <expected exit> <tool> [args...]
run() {
  local want=$1 name=$2 err rc
  shift 2
  err=$("$tmp/bin/$name" "$@" 2>&1 >/dev/null </dev/null); rc=$?
  if [[ $rc -eq $want && $err == *'wrapper invocation failed exit=69'* ]]; then
    echo "PASS $name"
  else
    echo "FAIL $name (rc=$rc, stderr: ${err:0:200})"; fails=$((fails+1))
  fi
}

run 6  win-query --pid 1
run 74 win-kill --pid 1 --image-name x.exe --start-time 2026-01-01T00:00:00.0000000Z
if [[ -x /usr/bin/wslpath ]]; then
  run 74 win-launch "$tmp/target.exe"
else
  echo 'SKIP win-launch: it needs /usr/bin/wslpath (WSL only) before it reaches win-pwsh'
fi
run 74 win-chrome-kill --force

echo "fails=$fails"
exit $((fails > 0))
