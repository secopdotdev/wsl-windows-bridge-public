# Driven by tests/test-bridge-fixes.sh. Read-only: parses and inspects a script, never runs its main body.
#   $global:StaticFile / $global:StaticKind ('heal' | 'install') : AST checks on that file (works on the pre-fix files too, which is the negative control)
#   $global:HealMode = 'install-logic' : installer functions (loaded with -NoRun) tested directly; $global:LiveIp is the WSL gateway for the read-only connect probe, empty when there is no portproxy to probe
# Output: one "PASS name" / "FAIL name -- detail" line per check.
$ErrorActionPreference = 'Continue'
function T($name, $cond, $detail = '') { if ($cond) { Write-Output "PASS $name" } else { Write-Output "FAIL $name -- $detail" } }

if ($global:HealMode -eq 'install-logic') {
  T 'installer: SYSTEM and Administrators are trusted owners' ((Test-TrustedOwner 'S-1-5-18') -and (Test-TrustedOwner 'S-1-5-32-544'))
  T 'installer: Users, Everyone, Authenticated Users, an arbitrary user are not trusted owners' (-not ((Test-TrustedOwner 'S-1-5-32-545') -or (Test-TrustedOwner 'S-1-1-0') -or (Test-TrustedOwner 'S-1-5-11') -or (Test-TrustedOwner 'S-1-5-21-1-2-3-1001')))
  $h = @(Get-HardenArgs 'C:\ProgramData\x')
  T 'installer: icacls args drop inheritance and grant exactly SYSTEM + Administrators' (($h -contains '/inheritance:r') -and ($h -contains '*S-1-5-18:(OI)(CI)F') -and ($h -contains '*S-1-5-32-544:(OI)(CI)F') -and ($h[0] -eq 'C:\ProgramData\x')) ($h -join ' ')
  $grants = @($h | Where-Object { $_ -like '*:(*' })
  T 'installer: no grant to Users/Everyone/Authenticated Users' (($grants.Count -eq 2) -and -not ($h -match 'S-1-5-32-545|S-1-1-0|S-1-5-11|Users|Everyone')) ($grants -join ',')
  # hermetic: a throwaway loopback listener, so the probe is proven on any host, with or without a portproxy
  $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $l.Start()
  $lip = $l.LocalEndpoint.Address.ToString(); $lport = $l.LocalEndpoint.Port
  try { T 'installer: Test-TcpOpen true for a listening port' (Test-TcpOpen $lip $lport) } finally { $l.Stop() }
  T 'installer: Test-TcpOpen false once that listener is closed' (-not (Test-TcpOpen $lip $lport))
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
      T "installer: Test-TcpOpen is $want when the connect completes and EndConnect $(if ($refused) { 'throws' } else { 'succeeds' })" ((Test-TcpOpen 'stub' 1) -eq $want)
    }
  }
  if ($global:LiveIp) {   # set only when the NAT portproxy is really there (see test-bridge-fixes.sh)
    T 'installer: Test-TcpOpen true for a proxied port (9222)' (Test-TcpOpen $global:LiveIp 9222)
    T 'installer: Test-TcpOpen false for an unproxied port (9223)' (-not (Test-TcpOpen $global:LiveIp 9223))
  }
  return
}

$path = $global:StaticFile; $kind = $global:StaticKind
$errs = $null; $tok = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tok, [ref]$errs)
T "$kind static: parses with no errors" ($errs.Count -eq 0) (($errs | ForEach-Object { $_.Message }) -join '; ')
if ($errs.Count) { return }
$cmdAst = [System.Management.Automation.Language.CommandAst]
$cmds  = $ast.FindAll({ param($n) $n -is $cmdAst }, $true)
$funcs = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
function Get-Fn($node) { for ($p = $node.Parent; $p; $p = $p.Parent) { if ($p -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $p } } return $null }
function In-Try($node) { for ($p = $node.Parent; $p; $p = $p.Parent) { if ($p -is [System.Management.Automation.Language.TryStatementAst] -and $p.CatchClauses.Count -gt 0) { return $true } } return $false }

if ($kind -eq 'heal') {
  $tl = $funcs | Where-Object { $_.Name -eq 'Test-Listening' } | Select-Object -First 1
  T 'heal static: Test-Listening exists' ($null -ne $tl)
  if ($tl) {
    $names = $tl.FindAll({ param($n) $n -is $cmdAst }, $true) | ForEach-Object { $_.GetCommandName() }
    T 'heal static: Test-Listening does not use the flaky Get-NetTCPConnection state table' ($names -notcontains 'Get-NetTCPConnection') ($names -join ',')
    T 'heal static: Test-Listening does a real TCP connect (TcpClient)' ($tl.Extent.Text -match 'Net\.Sockets\.TcpClient')
  }
  $rs = @($cmds | Where-Object { $_.GetCommandName() -eq 'Restart-Service' })
  $bad = @()
  foreach ($c in $rs) {
    if (In-Try $c) { continue }
    $fn = Get-Fn $c
    if ($fn) {   # wrapped in a function: every caller of that function must be inside try/catch
      $callers = @($cmds | Where-Object { $_.GetCommandName() -eq $fn.Name })
      if ($callers.Count -eq 0 -or @($callers | Where-Object { -not (In-Try $_) }).Count) { $bad += "$($fn.Name) called outside try/catch" }
    } else { $bad += "Restart-Service at line $($c.Extent.StartLineNumber) outside try/catch" }
  }
  T 'heal static: every Restart-Service is under try/catch' ($rs.Count -gt 0 -and $bad.Count -eq 0) ("count=$($rs.Count) " + ($bad -join '; '))
  $ns = @($cmds | Where-Object { $_.GetCommandName() -eq 'netsh' })
  $nsBad = @($ns | Where-Object { $fn = Get-Fn $_; -not ($fn -and $fn.Extent.Text -match '\$LASTEXITCODE') })
  T 'heal static: every netsh call sits in a function that reads $LASTEXITCODE' ($ns.Count -gt 0 -and $nsBad.Count -eq 0) "netsh calls=$($ns.Count) unchecked=$($nsBad.Count)"
  T 'heal static: boot grace present' ($ast.Extent.Text -match 'BootGraceSeconds')
}
if ($kind -eq 'install') {
  $nt = @($cmds | Where-Object { $_.GetCommandName() -eq 'Get-NetTCPConnection' })
  T 'install static: does not use the flaky Get-NetTCPConnection state table' ($nt.Count -eq 0) "uses=$($nt.Count)"
  $ic = @($cmds | Where-Object { $_.GetCommandName() -in @('icacls', 'icacls.exe') -or ($_.Extent.Text -match '^&\s*icacls') })
  T 'install static: ProgramData directory is ACL-hardened with icacls' ($ic.Count -gt 0 -and $ast.Extent.Text -match 'inheritance:r') "icacls calls=$($ic.Count)"
}
