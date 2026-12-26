#!/usr/bin/env bash
# Offline test of resolve_windows_host MODE NAT_NEXT_HOP (bin/resolve-windows-host): the decision only,
# with no wslinfo or route lookup. Needs jq.
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=../bin/resolve-windows-host
source "$here/../bin/resolve-windows-host"
fails=0

# case_is <name> <expected exit> <expected stdout or stderr> <mode> <next hop>
case_is() {
  local name=$1 want_rc=$2 want=$3 out rc
  out=$(resolve_windows_host "$4" "$5" 2>&1); rc=$?
  if [[ $rc -eq $want_rc && $out == "$want" ]]; then
    echo "PASS $name"
  else
    echo "FAIL $name (rc=$rc, got: $out)"; fails=$((fails + 1))
  fi
}

# A documentation-range address, built at run time.
hop=$(printf '%d.%d.%d.%d' 203 0 113 7)

case_is 'mirrored resolves to localhost' 0 '{"networking_mode":"mirrored","windows_target":"localhost"}' mirrored ''
case_is 'nat resolves to the next hop'   0 "{\"networking_mode\":\"nat\",\"windows_target\":\"$hop\"}" nat "$hop"
case_is 'unknown mode is refused'        2 'unsupported_networking_mode=bridged' bridged ''
case_is 'empty mode is refused'          2 "unsupported_networking_mode=''" '' ''
case_is 'nat without a route'            3 'nat_default_route_missing' nat ''
case_is 'nat with a malformed route'     3 'nat_default_route_malformed=malformed' nat malformed
case_is 'nat octet above 255'            3 "nat_default_route_malformed=${hop%.*}.256" nat "${hop%.*}.256"

echo "fails=$fails"
exit $((fails > 0))
