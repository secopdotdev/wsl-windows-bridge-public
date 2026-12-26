# One-time, idempotent, ELEVATED setup for the `real` Chrome mode (operator's own Chrome, port 9222).
# Run manually from an elevated PowerShell 7 session -- never from bin/win-pwsh (non-elevated by design).
# Mirrors scripts/setup-windows-chrome-cdp-portproxy.ps1 (the `scrap` bridge, port 19222): same four-layer
# model, same scoping (WSL vEthernet subnet, one port). Rationale for each layer: docs/setup-windows-chrome-cdp-nat-bridge.md.
#
# WARNING: this makes the operator's LOGGED-IN Chrome reachable from WSL. Anything in WSL that can reach
# <NatNextHop>:9222 can attach (Chrome still shows its own permission dialog per connection).
#
# The WSL adapter address is read live; pass -NatNextHop (bin/resolve-windows-host -> windows_target) to name it.
param([string]$NatNextHop, [int]$Port = 9222)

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

netsh interface portproxy delete v4tov4 listenaddress=$NatNextHop listenport=$Port 2>$null
netsh interface portproxy add v4tov4 listenaddress=$NatNextHop listenport=$Port connectaddress=127.0.0.1 connectport=$Port

$vm = '{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}'
foreach ($form in @(@{Suffix='';P='LocalPorts'}, @{Suffix='-remoteport';P='RemotePorts'})) {
  $name = "wsl-chrome-real-$Port$($form.Suffix)"
  Remove-NetFirewallHyperVRule -Name $name -ErrorAction SilentlyContinue
  $args = @{ Name=$name; DisplayName="WSL real Chrome bridge (port $Port$($form.Suffix))"; VMCreatorId=$vm
             Direction='Inbound'; Protocol='TCP'; Action='Allow'; $form.P=$Port; RemoteAddresses=$WslSubnet }
  New-NetFirewallHyperVRule @args
}

Remove-NetFirewallRule -Name "wsl-chrome-real-$Port-classic" -ErrorAction SilentlyContinue
New-NetFirewallRule -Name "wsl-chrome-real-$Port-classic" -DisplayName "WSL real Chrome bridge (port $Port, classic plane)" `
  -Direction Inbound -Protocol TCP -LocalPort $Port -RemoteAddress $WslSubnet -Action Allow | Out-Null

netsh interface portproxy show all
