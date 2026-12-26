# Self-heal for the WSL-NAT Chrome CDP portproxies (19222 automation Chrome, 9222 real Chrome).
# It repairs only the ports a setup script was run for (their firewall rules say which) and never touches a firewall rule.
# Runs elevated (SYSTEM) from the scheduled task made by install-windows-cdp-heal-task.ps1: at boot, then every minute.
# Idempotent and cheap when healthy: a healthy host changes nothing (no rule rewrite, no service restart, no log line).
#
# Health test = a real TCP connect to <WSL adapter IP>:<port>. NOT Get-NetTCPConnection -State Listen: iphlpsvc's portproxy
# sockets rotate through LISTENING/FIN_WAIT_1/CLOSED in that table, so the state query reports a healthy listener as absent in
# roughly 3 of 4 samples while a connect succeeds every time.
#
# Repair ladder, each rung only when the one before did not help:
#   1. rules: delete only the rows that are wrong, add only what is missing; a correct rule is never touched; netsh exit codes are checked.
#   2. after 3 consecutive failing ticks (a boot race or one blip does nothing): restart iphlpsvc, unless a foreign process owns the
#      port (restart cannot help) and not before the exponential back-off has expired (15 min, doubling per failed attempt, 24 h cap).
# No repair at all during the first 120 s after boot (iphlpsvc is still starting).
param([switch]$NoRun)   # -NoRun: only define the functions (used by tests/test-bridge-fixes.sh, which replaces the side-effect seams with mocks)
$ErrorActionPreference = 'Stop'

$FailThreshold      = 3      # consecutive failing ticks before iphlpsvc may be restarted
$BootGraceSeconds   = 120
$RestartBaseMinutes = 15
$RestartMaxMinutes  = 1440
$LogDir    = Join-Path $env:ProgramData 'wsl-windows-bridge'
$Log       = Join-Path $LogDir 'cdp-heal.log'
$StateFile = Join-Path $LogDir 'heal-state.json'

# ---- side-effect seams (tests redefine these) ----------------------------------------------------------------------
function Log($m) { Add-Content -Path $Log -Value ("{0:o} {1}" -f (Get-Date), $m) }
function Get-NowUtc { (Get-Date).ToUniversalTime() }
function Sleep-Seconds($n) { Start-Sleep -Seconds $n }
function Get-UptimeSeconds { [int]((Get-Date) - (Get-CimInstance Win32_OperatingSystem).LastBootUpTime).TotalSeconds }
function Get-WslIp {
  (Get-NetIPAddress -AddressFamily IPv4 -InterfaceAlias 'vEthernet (WSL*)' -ErrorAction SilentlyContinue | Select-Object -First 1).IPAddress
}
function Invoke-Netsh([string[]]$NetshArgs) {
  # $ErrorActionPreference='Stop' does not cover native exit codes (and turns stderr into exceptions on powershell.exe 5.1), so check $LASTEXITCODE here.
  $ErrorActionPreference = 'Continue'
  $out = & netsh @NetshArgs 2>&1
  [pscustomobject]@{ Code = $LASTEXITCODE; Output = (($out | Out-String).Trim()) }
}
function Restart-Iphlpsvc { Restart-Service iphlpsvc -Force }
function Get-SetupPorts {
  # Each setup script leaves a classic firewall rule named for its port. A port without one was never set up: forwarding it would
  # expose something the operator did not ask for (9222 is their signed-in Chrome).
  @(Get-NetFirewallRule -Name 'wsl-chrome-*-classic' -ErrorAction SilentlyContinue |
    ForEach-Object { if ($_.Name -match '^wsl-chrome-(?:cdp|real)-(\d{1,5})-classic$') { [int]$Matches[1] } } |
    Where-Object { $_ -ge 1 -and $_ -le 65535 } | Sort-Object -Unique)
}
function Get-IphlpsvcPid { [int](Get-CimInstance Win32_Service -Filter "Name='iphlpsvc'").ProcessId }
function Get-ForeignOwner($port, $svcPid) {
  $c = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue |
       Where-Object { $_.OwningProcess -and $_.OwningProcess -ne $svcPid } | Select-Object -First 1
  if ($c) {
    $n = (Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue).ProcessName
    return "pid=$($c.OwningProcess) name=$n"
  }
  return $null
}
function Test-Listening($addr, $port) {
  $c = New-Object Net.Sockets.TcpClient
  try {
    $iar = $c.BeginConnect($addr, $port, $null, $null)
    if (-not $iar.AsyncWaitHandle.WaitOne(1500)) { return $false }
    $c.EndConnect($iar); return $true
  } catch { return $false } finally { $c.Close() }
}
function Read-State {
  $s = @{ Fails = 0; Attempts = 0; NextRestartUtc = '' }
  try {
    $j = Get-Content -Raw -Path $StateFile -ErrorAction Stop | ConvertFrom-Json
    if ($j.Fails -is [int] -or $j.Fails -is [long]) { $s.Fails = [int][math]::Max(0, [math]::Min([long]$j.Fails, 100000)) }
    if ($j.Attempts -is [int] -or $j.Attempts -is [long]) { $s.Attempts = [int][math]::Max(0, [math]::Min([long]$j.Attempts, 30)) }
    $d = [datetime]::MinValue
    if ($j.NextRestartUtc -and [datetime]::TryParse([string]$j.NextRestartUtc, [ref]$d)) { $s.NextRestartUtc = $d.ToUniversalTime().ToString('o') }
  } catch { }   # missing or corrupt state = fresh state
  return $s
}
function Write-State($s) { Set-Content -Path $StateFile -Value ($s | ConvertTo-Json) }

# ---- pure logic ----------------------------------------------------------------------------------------------------
function ConvertFrom-PortproxyOutput($text) {
  $rows = @()
  foreach ($line in ($text -split "`r?`n")) {
    if ($line -match '^\s*(\d+\.\d+\.\d+\.\d+)\s+(\d+)\s+(\d+\.\d+\.\d+\.\d+)\s+(\d+)\s*$') {
      $rows += [pscustomobject]@{ Listen = $Matches[1]; ListenPort = [int]$Matches[2]; Connect = $Matches[3]; ConnectPort = [int]$Matches[4] }
    }
  }
  return ,$rows
}
function Get-RulePlan($rows, $ip, $port) {
  # Delete only rows for this port that are not exactly ip:port -> 127.0.0.1:port; add only if no exact row exists.
  $mine = @($rows | Where-Object { $_.ListenPort -eq $port })
  $good = @($mine | Where-Object { $_.Listen -eq $ip -and $_.Connect -eq '127.0.0.1' -and $_.ConnectPort -eq $port })
  $del  = @($mine | Where-Object { -not ($_.Listen -eq $ip -and $_.Connect -eq '127.0.0.1' -and $_.ConnectPort -eq $port) } | ForEach-Object { $_.Listen })
  [pscustomobject]@{ Delete = $del; Add = ($good.Count -eq 0) }
}
function Get-RestartDelayMinutes($attempts) {
  $n = [math]::Max(1, [math]::Min([int]$attempts, 20))
  [int][math]::Min($RestartBaseMinutes * [math]::Pow(2, $n - 1), $RestartMaxMinutes)
}
function Test-RestartDue($state, $now) {
  if (-not $state.NextRestartUtc) { return $true }
  $next = [datetime]::Parse($state.NextRestartUtc).ToUniversalTime()
  if ($next -le $now) { return $true }
  if ($next -gt $now.AddMinutes($RestartMaxMinutes)) { return $true }   # further out than back-off can ever set: the clock was set back (or the file was tampered with)
  return $false
}
function Test-LogDue($fails) { ($fails -eq $FailThreshold) -or ($fails % 60 -eq 0) }   # keep a permanently broken port from filling the log every minute

function Get-PortproxyRows {
  $r = Invoke-Netsh @('interface', 'portproxy', 'show', 'v4tov4')
  if ($r.Code -ne 0) { Log "netsh portproxy show failed (exit $($r.Code)): $($r.Output)"; return $null }
  return ,(ConvertFrom-PortproxyOutput $r.Output)
}
function Wait-Listening($ip, $ports, $seconds) {   # iphlpsvc rebinds slowly after a restart (observed >4 s), so poll rather than sleep a fixed time
  $left = @($ports)
  for ($i = 0; $i -le $seconds; $i++) {
    $left = @($left | Where-Object { -not (Test-Listening $ip $_) })
    if (-not $left) { return @() }
    Sleep-Seconds 1
  }
  return $left
}

function Invoke-Heal {
  $ip = Get-WslIp
  if (-not $ip) { return 0 }   # WSL is not running; the next tick retries
  $up = Get-UptimeSeconds
  if ($up -lt $BootGraceSeconds) { Log "boot grace: uptime ${up}s < ${BootGraceSeconds}s, no repair yet"; return 0 }
  $ports = @(Get-SetupPorts)
  if (-not $ports) { return 0 }   # nothing set up, nothing to repair
  $now = Get-NowUtc
  $st  = Read-State

  # Healthy = every port answers a connect. Nothing else is looked at, nothing is changed.
  $bad = @($ports | Where-Object { -not (Test-Listening $ip $_) })
  if (-not $bad) {
    if ($st.Fails -gt 0 -or $st.Attempts -gt 0 -or $st.NextRestartUtc) {
      Log "recovered: listeners answer on $ip for ports $($ports -join ',')"
      Write-State @{ Fails = 0; Attempts = 0; NextRestartUtc = '' }
    }
    return 0
  }

  # Rung 1: make the rules right (only for the failing ports), without touching a correct rule.
  $rows = Get-PortproxyRows
  if ($null -eq $rows) { return 1 }
  $ruleFailed = $false; $changed = $false
  foreach ($p in $bad) {
    $plan = Get-RulePlan $rows $ip $p
    if (-not $plan.Delete.Count -and -not $plan.Add) { continue }
    Log "port ${p}: rule missing or wrong for $ip (rows to delete: $(@($plan.Delete) -join ',')) - rewriting"
    foreach ($a in $plan.Delete) {
      $r = Invoke-Netsh @('interface', 'portproxy', 'delete', 'v4tov4', "listenaddress=$a", "listenport=$p")
      if ($r.Code -ne 0) { Log "netsh delete failed (exit $($r.Code)) for ${a}:${p}: $($r.Output)"; $ruleFailed = $true }
    }
    if ($plan.Add) {
      $r = Invoke-Netsh @('interface', 'portproxy', 'add', 'v4tov4', "listenaddress=$ip", "listenport=$p", 'connectaddress=127.0.0.1', "connectport=$p")
      if ($r.Code -ne 0) { Log "netsh add failed (exit $($r.Code)) for ${ip}:${p}: $($r.Output)"; $ruleFailed = $true }
    }
    $changed = $true
  }
  if ($ruleFailed) { return 1 }   # a service restart cannot fix a rule that netsh refuses to write (not elevated?)
  if ($changed) { $bad = @(Wait-Listening $ip $bad 8) }
  if (-not $bad) {
    Log "healed: rules rewritten, listeners answer on $ip for ports $($ports -join ',')"
    Write-State @{ Fails = 0; Attempts = 0; NextRestartUtc = '' }
    return 0
  }

  # Rung 2: restart iphlpsvc (it owns the portproxy listeners) - only after repeated failure, never against a foreign owner, never faster than the back-off.
  $st.Fails = [int]$st.Fails + 1
  if ($st.Fails -lt $FailThreshold) {
    Log "listener not answering for ports $($bad -join ',') (failing tick $($st.Fails)/$FailThreshold) - waiting"
    Write-State $st; return 1
  }
  $svcPid = Get-IphlpsvcPid
  $foreign = @()
  foreach ($p in $bad) { $o = Get-ForeignOwner $p $svcPid; if ($o) { $foreign += "port $p held by $o" } }
  if ($foreign) {
    if (Test-LogDue $st.Fails) { Log "port conflict: $($foreign -join '; ') - not restarting iphlpsvc (it cannot free a port another process holds)" }
    Write-State $st; return 1
  }
  if (-not (Test-RestartDue $st $now)) {
    if (Test-LogDue $st.Fails) { Log "GIVING UP for now: ports $($bad -join ',') still not answering; iphlpsvc restart backed off until $($st.NextRestartUtc) (attempts so far: $($st.Attempts))" }
    Write-State $st; return 1
  }
  $st.Attempts = [int]$st.Attempts + 1
  $st.NextRestartUtc = $now.AddMinutes((Get-RestartDelayMinutes $st.Attempts)).ToString('o')
  Write-State $st   # written before the restart so even a crash during it still rate-limits the next one
  Log "still no listener for $($bad -join ',') after $($st.Fails) failing ticks - restarting iphlpsvc (attempt $($st.Attempts), next not before $($st.NextRestartUtc))"
  try { Restart-Iphlpsvc } catch { Log "Restart-Service iphlpsvc failed: $($_.Exception.Message)"; return 1 }
  $bad = @(Wait-Listening $ip $bad 30)
  if ($bad) { Log "FAILED: no listener on $ip for ports $($bad -join ',') after restart"; return 1 }
  Log "healed: listeners answer on $ip for ports $($ports -join ',') after iphlpsvc restart"
  Write-State @{ Fails = 0; Attempts = 0; NextRestartUtc = '' }
  return 0
}

function Invoke-Main {
  try {
    New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
    if ((Test-Path $Log) -and (Get-Item $Log).Length -gt 1MB) { Move-Item -Force $Log "$Log.old" }
    $r = @(Invoke-Heal)
    return [int]$r[-1]
  } catch {
    try { Log "unexpected error: $($_.Exception.Message)" } catch { }
    return 1
  }
}

if (-not $NoRun) { exit (Invoke-Main) }
