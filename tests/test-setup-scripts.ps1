# Driven by tests/test-windows-scripts.sh. Runs the two setup scripts, repair ticks and the documented removal commands with every
# Windows command they call replaced by a stand-in in this session, so nothing on any machine is read or changed.
# $env:WSB_REPO is the tree under test, $env:ProgramData a scratch directory. Output: one "PASS name" / "FAIL name -- detail" line
# per check.
$ErrorActionPreference = 'Continue'
$repo = $env:WSB_REPO
function T($name, $cond, $detail = '') { if ($cond) { Write-Output "PASS $name" } else { Write-Output "FAIL $name -- $detail" } }
# Synthetic addresses (documentation ranges), built at runtime. The /20 makes the subnet differ from the adapter address.
$GW     = (198, 51, 100, 1) -join '.'
$OLD    = (203, 0, 113, 9) -join '.'
$SUBNET = "$((198, 51, 96, 0) -join '.')/20"
$VM     = '{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}'

# ---- stand-ins ----------------------------------------------------------------------------------------------------------------------
$global:HyperV = [ordered]@{}; $global:Classic = [ordered]@{}; $global:Netsh = @(); $global:Rows = ''; $global:Removed = @()
function Copy-Bound($bound) { $h = @{}; foreach ($k in $bound.Keys) { $h[$k] = $bound[$k] }; $h }
function Get-NetIPAddress { [CmdletBinding()] param([string]$InterfaceAlias, [string]$AddressFamily) [pscustomobject]@{ IPAddress = $GW; PrefixLength = 20 } }
function netsh {
  $line = $args -join ' '
  $global:Netsh += $line
  $global:LASTEXITCODE = 0
  if ($line -like 'interface portproxy show*') { $global:Rows }
}
function New-NetFirewallHyperVRule {
  [CmdletBinding()] param([string]$Name, [string]$DisplayName, [string]$VMCreatorId, [string]$Direction, [string]$Protocol,
    [string]$Action, [string[]]$LocalPorts, [string[]]$RemotePorts, [string[]]$LocalAddresses, [string[]]$RemoteAddresses)
  $global:HyperV[$Name] = Copy-Bound $PSBoundParameters
}
function Remove-NetFirewallHyperVRule { [CmdletBinding()] param([string]$Name) $global:Removed += $Name; $global:HyperV.Remove($Name) }
function New-NetFirewallRule {
  [CmdletBinding()] param([string]$Name, [string]$DisplayName, [string]$Direction, [string]$Protocol, [string]$Action,
    [string[]]$LocalPort, [string[]]$RemotePort, [string[]]$LocalAddress, [string[]]$RemoteAddress)
  $global:Classic[$Name] = Copy-Bound $PSBoundParameters
}
function Remove-NetFirewallRule { [CmdletBinding()] param([string]$Name) $global:Removed += $Name; $global:Classic.Remove($Name) }
function Get-NetFirewallRule { [CmdletBinding()] param([string]$Name) @($global:Classic.Keys) | Where-Object { $_ -like $Name } | ForEach-Object { [pscustomobject]@{ Name = $_ } } }

# ---- rule scope ---------------------------------------------------------------------------------------------------------------------
# Every firewall rule a setup script made: from the WSL adapter's subnet only, and naming the one port.
function Test-Scope($what, $port, $hyperv, $classic) {
  $h = @($hyperv); $c = @($classic)
  T "${what}: two Hyper-V rules and one classic rule" ($h.Count -eq 2 -and $c.Count -eq 1) "hyperv=$($h.Count) classic=$($c.Count)"
  $open = @($h | Where-Object { (@($_.RemoteAddresses) -join ',') -ne $SUBNET } | ForEach-Object { $_.Name })
  T "${what}: every Hyper-V rule admits the adapter subnet only" ($h.Count -gt 0 -and $open.Count -eq 0) "not limited: $($open -join ',')"
  $wide = @($h | Where-Object { (@(@($_.LocalPorts) + @($_.RemotePorts) | Where-Object { $_ }) -join ',') -ne "$port" } | ForEach-Object { $_.Name })
  T "${what}: every Hyper-V rule names that one port" ($wide.Count -eq 0) "wrong ports: $($wide -join ',')"
  T "${what}: every Hyper-V rule is an inbound TCP allow for the WSL VM only" (@($h | Where-Object { $_.Direction -eq 'Inbound' -and $_.Protocol -eq 'TCP' -and $_.Action -eq 'Allow' -and $_.VMCreatorId -eq $VM }).Count -eq $h.Count)
  T "${what}: the classic rule admits the adapter subnet on that one local port only" ($c.Count -eq 1 -and (@($c[0].RemoteAddress) -join ',') -eq $SUBNET -and (@($c[0].LocalPort) -join ',') -eq "$port" -and $c[0].Protocol -eq 'TCP' -and $c[0].Direction -eq 'Inbound')
}

& "$repo/scripts/setup-windows-chrome-cdp-portproxy.ps1" | Out-Null
Test-Scope 'setup 19222' 19222 $global:HyperV.Values $global:Classic.Values
$adds = @($global:Netsh | Where-Object { $_ -match ' add ' })
T 'setup 19222: one port proxy, from the adapter address to the Windows loopback' ($adds.Count -eq 1 -and $adds[0] -match "listenaddress=$([regex]::Escape($GW)) listenport=19222 connectaddress=127\.0\.0\.1 connectport=19222") ($adds -join ';')

# ---- repair: only what was set up -------------------------------------------------------------------------------------------------
. "$repo/scripts/heal-windows-chrome-cdp-portproxy.ps1" -NoRun
$ErrorActionPreference = 'Continue'
function Log($m) { }
function Get-UptimeSeconds { 600 }
function Get-WslIp { $GW }
function Test-Listening($a, $p) { $false }
function Sleep-Seconds($n) { }
function Read-State { @{ Fails = 0; Attempts = 0; NextRestartUtc = '' } }
function Write-State($s) { }
function Invoke-Netsh([string[]]$NetshArgs) { $out = netsh @NetshArgs; [pscustomobject]@{ Code = 0; Output = "$out" } }
function Get-IphlpsvcPid { 1 }
function Get-ForeignOwner($port, $svcPid) { }
function Restart-Iphlpsvc { throw 'the first failing tick must not restart anything' }
function Get-AddedPorts {
  $global:Netsh = @(); Invoke-Heal | Out-Null
  (@($global:Netsh | Where-Object { $_ -match ' (add|delete) ' } | ForEach-Object { [regex]::Match($_, 'listenport=(\d+)').Groups[1].Value }) | Sort-Object) -join ','
}
$got = Get-AddedPorts
T 'repair after setting up 19222 only: 19222 is repaired, 9222 (the signed-in Chrome) is never forwarded' ($got -eq '19222') "ports written: $got"

& "$repo/scripts/setup-windows-chrome-real-portproxy.ps1" | Out-Null
Test-Scope 'setup 9222' 9222 (@($global:HyperV.Values) | Where-Object { $_.Name -like '*real*' }) (@($global:Classic.Values) | Where-Object { $_.Name -like '*real*' })
$got = Get-AddedPorts
T 'repair after setting up both: both are repaired' ($got -eq '19222,9222') "ports written: $got"

$saved = [ordered]@{}; foreach ($k in @($global:Classic.Keys)) { $saved[$k] = $global:Classic[$k] }
$global:Classic.Clear()
$got = Get-AddedPorts
T 'repair with nothing set up: nothing is written' ($got -eq '') "ports written: $got"
foreach ($k in $saved.Keys) { $global:Classic[$k] = $saved[$k] }

# ---- the documented removal -------------------------------------------------------------------------------------------------------
$doc = Get-Content -Raw -LiteralPath "$repo/docs/setup-windows-chrome-cdp-nat-bridge.md"
$m = [regex]::Match($doc, '(?s)\n## Remove\n.*?```powershell\r?\n(.*?)\r?\n```')
T 'removal: the setup page has a Remove section with its commands' $m.Success
if ($m.Success) {
  $global:Task = @(); $global:Deleted = @(); $global:Removed = @(); $global:Netsh = @()
  function Unregister-ScheduledTask { [CmdletBinding(SupportsShouldProcess)] param([string]$TaskName) $global:Task += $TaskName }
  function Remove-Item { [CmdletBinding()] param([Parameter(Position = 0)][string]$Path, [switch]$Recurse, [switch]$Force) $global:Deleted += $Path }
  $global:Rows = @"

Listen on ipv4:             Connect to ipv4:

Address         Port        Address         Port
--------------- ----------  --------------- ----------
$GW    19222       127.0.0.1       19222
$GW    9222        127.0.0.1       9222
$OLD    9222        127.0.0.1       9222
$GW    8080        127.0.0.1       8080
"@ -split "`r?`n"
  $made = @(@($global:HyperV.Keys) + @($global:Classic.Keys) | Sort-Object)
  . ([scriptblock]::Create($m.Groups[1].Value))
  T 'removal: every firewall rule the setup scripts made is removed' ($global:HyperV.Count -eq 0 -and $global:Classic.Count -eq 0) "left: $((@($global:HyperV.Keys) + @($global:Classic.Keys)) -join ',') of $($made -join ',')"
  $gone = @($global:Netsh | Where-Object { $_ -match ' delete ' } | ForEach-Object { $x = [regex]::Match($_, 'listenaddress=(\S+) listenport=(\d+)'); "$($x.Groups[1].Value):$($x.Groups[2].Value)" } | Sort-Object)
  T 'removal: the port proxies for 19222 and 9222 go, stale addresses too, and no other' (($gone -join ' ') -eq ((@("${GW}:19222", "${GW}:9222", "${OLD}:9222") | Sort-Object) -join ' ')) ($gone -join ' ')
  T 'removal: the repair task and its ProgramData directory are removed' (($global:Task -join ',') -eq 'WSL-CDP-Portproxy-Heal' -and $global:Deleted.Count -eq 1 -and $global:Deleted[0].StartsWith($env:ProgramData) -and $global:Deleted[0] -like '*wsl-windows-bridge') "task=$($global:Task -join ',') dir=$($global:Deleted -join ',')"
}
