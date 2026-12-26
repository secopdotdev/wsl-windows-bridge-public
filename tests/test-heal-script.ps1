# Driven by tests/test-bridge-fixes.sh -- do not run by hand on a machine you care about without reading it.
# Expects scripts/heal-windows-chrome-cdp-portproxy.ps1 to be loaded already with -NoRun (functions defined, nothing executed).
# $global:HealMode = 'mock' : every side effect (netsh, Restart-Service, the log, the state file, the clock, the connect probe)
#                             is replaced by an in-memory mock, so nothing on the machine is read or changed.
# $global:HealMode = 'live' : only the real, read-only Test-Listening is exercised (plain TCP connects), $global:LiveIp is the WSL gateway.
# Output: one "PASS name" / "FAIL name -- detail" line per check.
$ErrorActionPreference = 'Continue'
# Synthetic addresses (documentation ranges), built at runtime.
$GW  = (198, 51, 100, 1) -join '.'   # stands in for the WSL gateway / portproxy listen address
$OLD = (203, 0, 113, 9) -join '.'    # stands in for a stale listen address
function T($name, $cond, $detail = '') { if ($cond) { Write-Output "PASS $name" } else { Write-Output "FAIL $name -- $detail" } }

if ($global:HealMode -eq 'live') {
  $ip = $global:LiveIp
  $n = 20; $ok19 = 0; $ok92 = 0; $ok93 = 0
  for ($i = 0; $i -lt $n; $i++) {
    if (Test-Listening $ip 19222) { $ok19++ }
    if (Test-Listening $ip 9222)  { $ok92++ }
    if (Test-Listening $ip 9223)  { $ok93++ }   # never proxied: negative control
  }
  T 'live: detector sees 19222 in 20/20 samples' ($ok19 -eq $n) "got $ok19/$n"
  T 'live: detector sees 9222 in 20/20 samples'  ($ok92 -eq $n) "got $ok92/$n"
  T 'live: detector rejects unproxied 9223 in 20/20 samples' ($ok93 -eq 0) "got $ok93/$n true"
  return
}

# ---------------------------------------------------------------- pure functions (no mocks needed)
# Windows usually refuses a closed port only after the wait has expired, so only a stub socket reaches EndConnect.
foreach ($refused in $true, $false) {
  & {
    function New-Object {
      $s = [pscustomobject]@{ Refused = $refused }
      $s | Add-Member ScriptMethod BeginConnect { [pscustomobject]@{ AsyncWaitHandle = [Threading.ManualResetEvent]::new($true) } }
      $s | Add-Member ScriptMethod EndConnect { if ($this.Refused) { throw 'connection refused' } }
      $s | Add-Member ScriptMethod Close { }
      $s
    }
    $want = -not $refused
    T "heal: Test-Listening is $want when the connect completes and EndConnect $(if ($refused) { 'throws' } else { 'succeeds' })" ((Test-Listening 'stub' 1) -eq $want)
  }
}
$realReadState = ${function:Read-State}
$realSetupPorts = ${function:Get-SetupPorts}
$sample = @"

Listen on ipv4:             Connect to ipv4:

Address         Port        Address         Port
--------------- ----------  --------------- ----------
$GW    19222       127.0.0.1       19222
$GW    9222        127.0.0.1       9222
$OLD        9222        127.0.0.1       9222
"@
$rows = ConvertFrom-PortproxyOutput $sample
T 'parse: 3 rows out of netsh show output (headers ignored)' ($rows.Count -eq 3) "got $($rows.Count)"
T 'parse: empty text gives no rows' ((ConvertFrom-PortproxyOutput '').Count -eq 0)
$plan = Get-RulePlan $rows $GW 19222
T 'plan: correct rule is neither deleted nor re-added' ($plan.Delete.Count -eq 0 -and -not $plan.Add)
$plan = Get-RulePlan $rows $GW 9222
T 'plan: only the stale-address row is deleted, correct one kept' ((@($plan.Delete) -join ',') -eq $OLD -and -not $plan.Add) "del=$(@($plan.Delete) -join ',') add=$($plan.Add)"
$plan = Get-RulePlan $rows $GW 7777
T 'plan: missing rule is added, nothing deleted' ($plan.Delete.Count -eq 0 -and $plan.Add)
$wrongTarget = ConvertFrom-PortproxyOutput "$GW    9222        127.0.0.1       1234"
$plan = Get-RulePlan $wrongTarget $GW 9222
T 'plan: right listen address but wrong target is deleted and re-added' ((@($plan.Delete) -join ',') -eq $GW -and $plan.Add)
$delays = (1, 2, 3, 4, 5, 6, 7, 8, 100 | ForEach-Object { Get-RestartDelayMinutes $_ }) -join ','
T 'backoff: 15,30,60,120,240,480,960 then capped at 1440' ($delays -eq '15,30,60,120,240,480,960,1440,1440') $delays

# ---------------------------------------------------------------- mocked scenarios
function Reset-M {
  $global:M = @{
    Ip = $GW; Uptime = 600; Now = [datetime]::SpecifyKind([datetime]'2026-11-05T12:00:00', 'Utc')
    Listen = @{ "${GW}:19222" = $true; "${GW}:9222" = $true }
    RulesText = "$GW    19222       127.0.0.1       19222`n$GW    9222        127.0.0.1       9222"
    NetshCode = @{}; NetshCalls = @(); Logs = @(); Restarts = 0; RestartThrows = $false; Owner = @{}; Setup = @(19222, 9222)
    State = @{ Fails = 0; Attempts = 0; NextRestartUtc = '' }; Writes = 0; ListenAfterAdd = $true; ListenAfterRestart = $true; Probes = 0
  }
}
function Log($m) { $global:M.Logs += [string]$m }
function Get-NowUtc { $global:M.Now }
function Sleep-Seconds($n) { }
function Get-UptimeSeconds { $global:M.Uptime }
function Get-WslIp { $global:M.Ip }
function Test-Listening($a, $p) { $global:M.Probes++; [bool]$global:M.Listen["${a}:$p"] }
function Invoke-Netsh([string[]]$NetshArgs) {
  $global:M.NetshCalls += ($NetshArgs -join ' ')
  $verb = $NetshArgs[2]
  $code = if ($global:M.NetshCode.ContainsKey($verb)) { $global:M.NetshCode[$verb] } else { 0 }
  if ($verb -eq 'add' -and $code -eq 0 -and $global:M.ListenAfterAdd) {
    $la = ($NetshArgs | Where-Object { $_ -like 'listenaddress=*' }) -replace 'listenaddress=', ''
    $lp = ($NetshArgs | Where-Object { $_ -like 'listenport=*' }) -replace 'listenport=', ''
    $global:M.Listen["${la}:$lp"] = $true
  }
  [pscustomobject]@{ Code = $code; Output = $(if ($verb -eq 'show') { $global:M.RulesText } elseif ($code) { 'The requested operation requires elevation (Run as administrator).' } else { 'Ok.' }) }
}
function Restart-Iphlpsvc {
  $global:M.Restarts++
  if ($global:M.RestartThrows) { throw 'Cannot open iphlpsvc service on computer (mock)' }
  if ($global:M.ListenAfterRestart) { foreach ($k in @($global:M.Listen.Keys)) { $global:M.Listen[$k] = $true } }
}
function Get-IphlpsvcPid { 1234 }
function Get-SetupPorts { $global:M.Setup }
function Get-ForeignOwner($port, $svcPid) { $global:M.Owner[[int]$port] }
function Read-State { @{ Fails = $global:M.State.Fails; Attempts = $global:M.State.Attempts; NextRestartUtc = $global:M.State.NextRestartUtc } }
function Write-State($s) { $global:M.Writes++; $global:M.State = @{ Fails = $s.Fails; Attempts = $s.Attempts; NextRestartUtc = $s.NextRestartUtc } }
function Run-Heal { $r = @(Invoke-Heal); [int]$r[-1] }
function Down($port) { $global:M.Listen["${GW}:$port"] = $false }
function Logs { $global:M.Logs -join ' | ' }

Reset-M
$rc = Run-Heal
T 'healthy: exit 0, no netsh, no restart, no log line, no state write' ($rc -eq 0 -and $M.NetshCalls.Count -eq 0 -and $M.Restarts -eq 0 -and $M.Logs.Count -eq 0 -and $M.Writes -eq 0) "rc=$rc netsh=$($M.NetshCalls -join ';') restarts=$($M.Restarts) logs=$(Logs)"

Reset-M; $M.Uptime = 30; Down 9222
$rc = Run-Heal
T 'boot grace (uptime 30 s): nothing is probed, rewritten or restarted' ($rc -eq 0 -and $M.Probes -eq 0 -and $M.NetshCalls.Count -eq 0 -and $M.Restarts -eq 0) "rc=$rc probes=$($M.Probes) netsh=$($M.NetshCalls.Count) restarts=$($M.Restarts)"

Reset-M; $M.Ip = $null; Down 9222
$rc = Run-Heal
T 'WSL not running (no adapter IP): exit 0, nothing done' ($rc -eq 0 -and $M.NetshCalls.Count -eq 0 -and $M.Restarts -eq 0)

Reset-M; Down 9222; $M.Listen["${GW}:9222"] = $false
$M.RulesText = "$GW    19222       127.0.0.1       19222`n$OLD        9222        127.0.0.1       9222"
$rc = Run-Heal
$calls = $M.NetshCalls -join ' ; '
T 'stale rule: only the 9222 stale row deleted and 9222 added; 19222 rule untouched' ($rc -eq 0 -and $calls -match "delete v4tov4 listenaddress=$([regex]::Escape($OLD)) listenport=9222" -and $calls -match "add v4tov4 listenaddress=$([regex]::Escape($GW)) listenport=9222" -and $calls -notmatch '19222' -and $M.Restarts -eq 0) "rc=$rc calls=$calls restarts=$($M.Restarts)"

Reset-M; Down 9222; $M.ListenAfterAdd = $false
$rc = Run-Heal
T 'correct rule + dead listener: the rule is NOT deleted/re-added (no netsh write at all)' (($M.NetshCalls | Where-Object { $_ -notmatch ' show ' }).Count -eq 0 -and $M.NetshCalls.Count -eq 1) "calls=$($M.NetshCalls -join ' ; ')"
T 'first failing tick: no restart, counted (Fails=1), exit 1' ($rc -eq 1 -and $M.Restarts -eq 0 -and $M.State.Fails -eq 1) "rc=$rc restarts=$($M.Restarts) fails=$($M.State.Fails)"

Reset-M; Down 9222; $M.ListenAfterAdd = $false; $M.State.Fails = 1
$rc = Run-Heal
T 'second failing tick: still no restart' ($rc -eq 1 -and $M.Restarts -eq 0 -and $M.State.Fails -eq 2)

Reset-M; Down 9222; $M.ListenAfterAdd = $false; $M.State.Fails = 2
$rc = Run-Heal
T 'third failing tick: iphlpsvc restarted exactly once, attempt 1, next restart 15 min out, healed -> state reset' ($rc -eq 0 -and $M.Restarts -eq 1 -and $M.State.Attempts -eq 0 -and $M.State.Fails -eq 0 -and ((Logs) -match 'attempt 1, next not before 2026-11-05T12:15:00')) "rc=$rc restarts=$($M.Restarts) state=$($M.State.Fails)/$($M.State.Attempts) logs=$(Logs)"

Reset-M; Down 9222; $M.ListenAfterAdd = $false; $M.ListenAfterRestart = $false; $M.State.Fails = 2
$rc = Run-Heal
T 'restart that does not help: FAILED logged, attempt 1 recorded with next=+15 min, exit 1' ($rc -eq 1 -and $M.Restarts -eq 1 -and $M.State.Attempts -eq 1 -and $M.State.NextRestartUtc -like '2026-11-05T12:15:00*' -and (Logs) -match 'FAILED') "rc=$rc state=$($M.State.Attempts) next=$($M.State.NextRestartUtc) logs=$(Logs)"

Reset-M; Down 9222; $M.ListenAfterAdd = $false; $M.ListenAfterRestart = $false; $M.State = @{ Fails = 5; Attempts = 1; NextRestartUtc = '2026-11-05T12:10:00.0000000Z' }
$rc = Run-Heal
T 'inside the back-off window: no restart, exit 1' ($rc -eq 1 -and $M.Restarts -eq 0 -and $M.State.Attempts -eq 1) "rc=$rc restarts=$($M.Restarts)"

Reset-M; Down 9222; $M.ListenAfterAdd = $false; $M.ListenAfterRestart = $false; $M.State = @{ Fails = 20; Attempts = 1; NextRestartUtc = '2026-11-05T11:59:00.0000000Z' }
$rc = Run-Heal
T 'back-off expired: restart again, second attempt doubles the delay to 30 min' ($M.Restarts -eq 1 -and $M.State.Attempts -eq 2 -and $M.State.NextRestartUtc -like '2026-11-05T12:30:00*') "restarts=$($M.Restarts) attempts=$($M.State.Attempts) next=$($M.State.NextRestartUtc)"

Reset-M; Down 9222; $M.ListenAfterAdd = $false; $M.ListenAfterRestart = $false; $M.State = @{ Fails = 20; Attempts = 3; NextRestartUtc = '2026-12-31T00:00:00.0000000Z' }
$rc = Run-Heal
T 'clock set back (next restart > 24 h away): treated as expired, restart allowed' ($M.Restarts -eq 1) "restarts=$($M.Restarts)"

Reset-M; Down 9222; $M.ListenAfterAdd = $false; $M.State.Fails = 59; $M.Owner[9222] = 'pid=4242 name=squatter'
$rc = Run-Heal
T 'foreign process owns the port: no restart, "port conflict pid=" logged (tick 60), exit 1' ($rc -eq 1 -and $M.Restarts -eq 0 -and (Logs) -match 'port conflict: port 9222 held by pid=4242') "rc=$rc restarts=$($M.Restarts) logs=$(Logs)"

Reset-M; Down 9222; $M.ListenAfterAdd = $false; $M.State.Fails = 30; $M.Owner[9222] = 'pid=4242 name=squatter'
$rc = Run-Heal
T 'foreign owner on a non-log tick: still no restart, and no log spam' ($M.Restarts -eq 0 -and $M.Logs.Count -eq 0)

Reset-M; Down 9222; $M.RulesText = "$GW    19222       127.0.0.1       19222"; $M.NetshCode['add'] = 1; $M.State.Fails = 2
$rc = Run-Heal
T 'netsh add fails (exit 1): logged with output, never reported healed, NO service restart, exit 1' ($rc -eq 1 -and $M.Restarts -eq 0 -and (Logs) -match 'netsh add failed \(exit 1\).*elevation' -and (Logs) -notmatch 'healed') "rc=$rc restarts=$($M.Restarts) logs=$(Logs)"

Reset-M; Down 9222; $M.RulesText = "$OLD        9222        127.0.0.1       9222"; $M.NetshCode['delete'] = 5
$rc = Run-Heal
T 'netsh delete fails (exit 5): logged, no restart, exit 1' ($rc -eq 1 -and $M.Restarts -eq 0 -and (Logs) -match 'netsh delete failed \(exit 5\)') "rc=$rc logs=$(Logs)"

Reset-M; Down 9222; $M.NetshCode['show'] = 1
$rc = Run-Heal
T 'netsh show fails: logged, nothing rewritten, exit 1' ($rc -eq 1 -and (Logs) -match 'netsh portproxy show failed' -and ($M.NetshCalls | Where-Object { $_ -match ' add | delete ' }).Count -eq 0)

Reset-M; Down 9222; $M.ListenAfterAdd = $false; $M.State.Fails = 2; $M.RestartThrows = $true
$rc = Run-Heal
T 'Restart-Service throws: caught and logged (no unhandled error), attempt still recorded, exit 1' ($rc -eq 1 -and $M.Restarts -eq 1 -and (Logs) -match 'Restart-Service iphlpsvc failed: Cannot open iphlpsvc' -and $M.State.Attempts -eq 1) "rc=$rc logs=$(Logs)"

Reset-M; $M.State = @{ Fails = 7; Attempts = 2; NextRestartUtc = '2026-11-05T12:30:00.0000000Z' }
$rc = Run-Heal
T 'recovered after failures: one "recovered" line, state reset, no netsh, no restart' ($rc -eq 0 -and $M.State.Fails -eq 0 -and $M.State.Attempts -eq 0 -and $M.State.NextRestartUtc -eq '' -and (Logs) -match 'recovered' -and $M.NetshCalls.Count -eq 0 -and $M.Restarts -eq 0)

# only what was set up is repaired
Reset-M; $M.Setup = @(19222); $M.Listen = @{}; $M.RulesText = ''; $M.State.Fails = 2; $M.ListenAfterAdd = $false; $M.ListenAfterRestart = $false
$rc = Run-Heal
T 'only 19222 set up: 9222 is never probed, written or named' ($M.Probes -gt 0 -and ($M.NetshCalls -join ';') -notmatch '(?<!1)9222' -and ($M.NetshCalls -join ';') -match 'listenport=19222' -and (Logs) -notmatch '(?<!1)9222') "calls=$($M.NetshCalls -join ' ; ') logs=$(Logs)"

Reset-M; $M.Setup = @(); $M.Listen = @{}; $M.State.Fails = 2
$rc = Run-Heal
T 'nothing set up: exit 0, no probe, no netsh, no restart, no log, no state write' ($rc -eq 0 -and $M.Probes -eq 0 -and $M.NetshCalls.Count -eq 0 -and $M.Restarts -eq 0 -and $M.Logs.Count -eq 0 -and $M.Writes -eq 0) "rc=$rc netsh=$($M.NetshCalls -join ';')"

# real Get-SetupPorts: the ports are read from the names of the setup scripts' classic firewall rules
function Get-NetFirewallRule { [CmdletBinding()] param($Name)
  'wsl-chrome-cdp-19222-classic', 'wsl-chrome-real-9333-classic', 'wsl-chrome-cdp-9222', 'wsl-chrome-other-80-classic', 'wsl-chrome-real-99999-classic' |
    Where-Object { $_ -like $Name } | ForEach-Object { [pscustomobject]@{ Name = $_ } }
}
$p = if ($realSetupPorts) { @(& $realSetupPorts) -join ',' }
T 'set-up ports: only those named by a setup rule, a custom real-mode port included' ($p -eq '9333,19222') "got $p"
function Get-NetFirewallRule { [CmdletBinding()] param($Name) }
$p = if ($realSetupPorts) { @(& $realSetupPorts).Count }
T 'set-up ports: no rule, no port' ($p -eq 0) "got $p"
Remove-Item function:Get-NetFirewallRule

# real Read-State against hostile state content (Get-Content mocked; nothing is read from disk)
function Get-Content { '{"Fails":"x","Attempts":999,"NextRestartUtc":"garbage"}' }
$s = & $realReadState
T 'state file garbage: non-numeric Fails ignored, Attempts clamped to 30, bad date dropped' ($s.Fails -eq 0 -and $s.Attempts -eq 30 -and $s.NextRestartUtc -eq '') "$($s.Fails)/$($s.Attempts)/$($s.NextRestartUtc)"
function Get-Content { throw 'no such file' }
$s = & $realReadState
T 'state file missing: fresh state' ($s.Fails -eq 0 -and $s.Attempts -eq 0 -and $s.NextRestartUtc -eq '')
Remove-Item function:Get-Content
