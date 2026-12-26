# One-time, ELEVATED. Installs the self-heal as a SYSTEM scheduled task (at boot, then every minute) and runs it once.
# The script is copied to ProgramData so the task never depends on a WSL path being mounted.
# The directory is locked down to SYSTEM + Administrators: the task runs as SYSTEM and writes its log/state there, and ProgramData
# subdirectories inherit BUILTIN\Users:Write, which would let any local user pre-create files that SYSTEM then reads or appends to.
param([switch]$NoRun)   # -NoRun: only define the functions (used by tests/test-bridge-fixes.sh)
$ErrorActionPreference = 'Stop'

# Well-known SIDs, not names: locale independent.
$SidSystem = 'S-1-5-18'
$SidAdmins = 'S-1-5-32-544'

function Test-TrustedOwner([string]$ownerSid) { $ownerSid -in @($SidSystem, $SidAdmins) }
function Get-HardenArgs([string]$dir) {
  # /inheritance:r drops the inherited BUILTIN\Users entries; /grant:r then sets the only two principals that may touch the directory; /T applies it to existing children.
  @($dir, '/inheritance:r', '/grant:r', "*${SidSystem}:(OI)(CI)F", "*${SidAdmins}:(OI)(CI)F", '/T', '/C')
}
function Test-TcpOpen([string]$addr, [int]$port) {   # a real connect; Get-NetTCPConnection -State Listen misreports portproxy listeners (see heal script header)
  $c = New-Object Net.Sockets.TcpClient
  try {
    $iar = $c.BeginConnect($addr, $port, $null, $null)
    if (-not $iar.AsyncWaitHandle.WaitOne(1500)) { return $false }
    $c.EndConnect($iar); return $true
  } catch { return $false } finally { $c.Close() }
}

function Install-HealTask {
  $dest = Join-Path $env:ProgramData 'wsl-windows-bridge'
  if (Test-Path -LiteralPath $dest) {
    # A pre-existing directory was created by whoever got there first: refuse one that a non-admin owns instead of granting SYSTEM trust over it.
    $ownerSid = ((Get-Acl -LiteralPath $dest).GetOwner([Security.Principal.SecurityIdentifier])).Value
    if (-not (Test-TrustedOwner $ownerSid)) { throw "refusing to use ${dest}: owned by ${ownerSid}, expected SYSTEM or Administrators. Inspect it, remove it, and re-run." }
  } else {
    New-Item -ItemType Directory -Force -Path $dest | Out-Null
  }
  & icacls.exe @(Get-HardenArgs $dest) | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "icacls failed (exit $LASTEXITCODE) hardening $dest" }
  # anything a non-admin left behind (log, state, stamp) is not trusted by a SYSTEM task: drop it
  Get-ChildItem -LiteralPath $dest -Force | Where-Object { -not (Test-TrustedOwner (($_ | Get-Acl).GetOwner([Security.Principal.SecurityIdentifier])).Value) } | Remove-Item -Recurse -Force

  Copy-Item -Force (Join-Path $PSScriptRoot 'heal-windows-chrome-cdp-portproxy.ps1') $dest
  $script = Join-Path $dest 'heal-windows-chrome-cdp-portproxy.ps1'
  $action  = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`""
  $trigger = New-ScheduledTaskTrigger -AtStartup
  $trigger.Repetition = (New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 1)).Repetition
  $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
  $settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
  Register-ScheduledTask -TaskName 'WSL-CDP-Portproxy-Heal' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
  Start-ScheduledTask -TaskName 'WSL-CDP-Portproxy-Heal'
  Start-Sleep -Seconds 8

  # Report with a real connect to the WSL gateway address (the portproxy listen address), not the flaky Listen-state table.
  $ip = (Get-NetIPAddress -AddressFamily IPv4 -InterfaceAlias 'vEthernet (WSL*)' -ErrorAction SilentlyContinue | Select-Object -First 1).IPAddress
  if ($ip) { foreach ($p in 19222, 9222) { "{0}:{1} accepts connections: {2}" -f $ip, $p, (Test-TcpOpen $ip $p) } } else { 'WSL is not running: no adapter address to probe' }
  Get-ScheduledTaskInfo -TaskName 'WSL-CDP-Portproxy-Heal' | Format-List LastRunTime, LastTaskResult, NextRunTime, NumberOfMissedRuns
  (Get-Acl -LiteralPath $dest).Access | Format-Table IdentityReference, FileSystemRights, IsInherited -AutoSize
  Get-Content (Join-Path $dest 'cdp-heal.log') -Tail 5 -ErrorAction SilentlyContinue
}

if (-not $NoRun) { Install-HealTask }
