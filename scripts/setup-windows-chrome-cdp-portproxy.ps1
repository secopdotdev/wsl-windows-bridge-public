# One-time, idempotent, ELEVATED setup for the WSL-NAT-mode Chrome CDP bridge (port 19222).
#
# Run manually from an elevated PowerShell 7 (pwsh.exe) session -- this is NOT invoked by any
# WSL-side script or bin/win-pwsh (bin/win-pwsh runs non-elevated by design; UAC hangs silently
# rather than erroring in that context, so an elevation-requiring step can never be delegated to
# it). Both `netsh interface portproxy add` and `New-NetFirewallHyperVRule` require elevation.
#
# The address of the WSL virtual adapter is read live: it is not stable across a `wsl --shutdown`
# and relaunch, so re-run this script when it changes. To name it yourself, pass
# -NatNextHop with the `windows_target` value printed by `bin/resolve-windows-host` in WSL.
param([string]$NatNextHop)

$adapter = @(Get-NetIPAddress -InterfaceAlias 'vEthernet (WSL*)' -AddressFamily IPv4 -ErrorAction SilentlyContinue |
  Where-Object { -not $NatNextHop -or $_.IPAddress -eq $NatNextHop })
if ($adapter.Count -ne 1) {
  throw 'Expected exactly one matching WSL virtual adapter address. Is WSL running in NAT mode? See docs/setup-windows-chrome-cdp-nat-bridge.md.'
}
$NatNextHop = $adapter[0].IPAddress
# The adapter's own subnet, as network address/prefix: the only source any firewall rule below admits.
$prefix = [int]$adapter[0].PrefixLength
$octets = [Net.IPAddress]::Parse($NatNextHop).GetAddressBytes()
for ($i = 0; $i -lt 4; $i++) {
  $bits = [Math]::Max(0, [Math]::Min(8, $prefix - 8 * $i))
  $octets[$i] = $octets[$i] -band ((0xFF -shl (8 - $bits)) -band 0xFF)
}
$WslSubnet = "$([Net.IPAddress]::new([byte[]]$octets))/$prefix"

# Idempotent delete-then-add: never a bare `add`, which errors on re-run.
netsh interface portproxy delete v4tov4 listenaddress=$NatNextHop listenport=19222 2>$null
netsh interface portproxy add v4tov4 `
  listenaddress=$NatNextHop listenport=19222 `
  connectaddress=127.0.0.1 connectport=19222

# Scoped, port-specific Hyper-V VM firewall allow -- never the blanket VM-wide
# default-inbound-policy cmdlet (`Set-NetFirewallHyperVVMSetting`), which opens the whole
# Hyper-V VM firewall plane rather than just this one port.
# Idempotent remove-then-add: New-NetFirewallHyperVRule alone errors ("Cannot create a file when
# that file already exists.") on re-run.
Remove-NetFirewallHyperVRule -Name 'wsl-chrome-cdp-19222' -ErrorAction SilentlyContinue
New-NetFirewallHyperVRule -Name 'wsl-chrome-cdp-19222' `
  -DisplayName 'WSL Chrome CDP bridge (port 19222)' `
  -VMCreatorId '{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}' `
  -Direction Inbound -Protocol TCP -LocalPorts 19222 `
  -RemoteAddresses $WslSubnet -Action Allow

# Second Hyper-V rule, -RemotePorts instead of -LocalPorts: with only the -LocalPorts rule the
# bridge stayed unreachable from WSL. Microsoft's New-NetFirewallHyperVRule examples disagree on
# whether the ports are read from the VM's side or the host's for VM-outbound traffic reaching a
# host listener (our case), so both forms are created. Both are limited to this VM (VMCreatorId) and to the WSL adapter's subnet:
# without -RemoteAddresses the -RemotePorts form would admit any port of the VM from any address.
Remove-NetFirewallHyperVRule -Name 'wsl-chrome-cdp-19222-remoteport' -ErrorAction SilentlyContinue
New-NetFirewallHyperVRule -Name 'wsl-chrome-cdp-19222-remoteport' `
  -DisplayName 'WSL Chrome CDP bridge (port 19222, remote-port form)' `
  -VMCreatorId '{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}' `
  -Direction Inbound -Protocol TCP -RemotePorts 19222 `
  -RemoteAddresses $WslSubnet -Action Allow

# Scoped classic Windows Defender Firewall allow -- a SECOND, independent plane from the
# Hyper-V VM firewall rule above: with a default inbound action of Block, a portproxy listener
# is not reachable without it. Scoped to the WSL adapter's subnet and this one port.
Remove-NetFirewallRule -Name 'wsl-chrome-cdp-19222-classic' -ErrorAction SilentlyContinue
New-NetFirewallRule -Name 'wsl-chrome-cdp-19222-classic' `
  -DisplayName 'WSL Chrome CDP bridge (port 19222, classic plane)' `
  -Direction Inbound -Protocol TCP -LocalPort 19222 `
  -RemoteAddress $WslSubnet -Action Allow | Out-Null

# The listen address is the WSL adapter's own address rather than all interfaces, so this
# unauthenticated debug port is never bound on the LAN-facing adapter. The tradeoff is that the
# mapping silently stops matching when that address changes: compare the read-only output below
# with `bin/resolve-windows-host`. See docs/setup-windows-chrome-cdp-nat-bridge.md.

# Read-only confirmation -- review this output before closing the elevated window.
netsh interface portproxy show all
