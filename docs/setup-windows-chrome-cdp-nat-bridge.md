# Reach Windows Chrome from WSL under NAT networking

`bin/resolve-windows-host` shows your networking mode. With `mirrored`, WSL reaches Chrome on `localhost` and none
of this is needed. With `nat` (the WSL default), Chrome's debugging port listens only on the Windows loopback, so
Windows has to forward it to the WSL virtual adapter.

**Risk:** the debugging port has no authentication. The port proxy listens on the WSL virtual adapter's address and
the firewall rules admit that adapter's subnet only, not your network. Inside WSL it is not limited to you: every
user, every WSL2 distribution and every container on NAT inside WSL can reach the forwarded port. For port 9222 that
is your signed-in Chrome (Chrome still asks you to allow each connection).

## Set up

In an **elevated** PowerShell 7 window on Windows, from a copy of this repository:

```powershell
.\scripts\setup-windows-chrome-cdp-portproxy.ps1    # automation Chrome, port 19222
.\scripts\setup-windows-chrome-real-portproxy.ps1   # only for real mode, port 9222
```

The scripts read the WSL adapter address live, and can be re-run at any time. They add four things:

1. a `netsh` port proxy from the adapter address to the Windows loopback;
2. two Hyper-V VM firewall rules naming that one port, from the adapter's subnet only (one by local port, one by
   remote port, because it is not settled which of the two Windows matches);
3. a Windows Defender Firewall rule admitting the adapter's subnet on that port.

The firewall rules hold the subnet the adapter had when the script ran. If the subnet changes, re-run the script.

A fourth condition is yours to check: a firewall profile whose `AllowInboundRules` is `False` (often the Public
profile) ignores all allow rules.

## After a restart

The adapter address can change after `wsl --shutdown` or a reboot. Re-run the setup script, or install the task that
repairs the port proxy at boot and every minute (it runs as SYSTEM):

```powershell
.\scripts\install-windows-cdp-heal-task.ps1
```

The task repairs only the ports you ran a setup script for, which it reads from the names of the classic firewall
rules. If you never set up 9222, it never forwards 9222. It changes port proxies only, never a firewall rule, so after
a subnet change you still have to re-run the setup script.

## Check

From WSL, `bin/check-windows-network-state --port 19222` prints a read-only report and probes the port.

## Remove

In an **elevated** PowerShell 7 window. This removes everything the two setup scripts and the task installer added.
If you passed `-Port` to the real-mode script, put that number in place of 9222.

```powershell
Unregister-ScheduledTask -TaskName 'WSL-CDP-Portproxy-Heal' -Confirm:$false -ErrorAction SilentlyContinue
Remove-Item (Join-Path $env:ProgramData 'wsl-windows-bridge') -Recurse -Force -ErrorAction SilentlyContinue
$rows = netsh interface portproxy show v4tov4
foreach ($setup in @{ Name = 'cdp'; Port = 19222 }, @{ Name = 'real'; Port = 9222 }) {
  $port = $setup.Port
  foreach ($row in $rows) {
    if ($row -match "^\s*(\S+)\s+$port\s+127\.0\.0\.1\s+$port\s*$") {
      netsh interface portproxy delete v4tov4 listenaddress=$($Matches[1]) listenport=$port
    }
  }
  $rule = "wsl-chrome-$($setup.Name)-$port"
  Remove-NetFirewallHyperVRule -Name $rule -ErrorAction SilentlyContinue
  Remove-NetFirewallHyperVRule -Name "$rule-remoteport" -ErrorAction SilentlyContinue
  Remove-NetFirewallRule -Name "$rule-classic" -ErrorAction SilentlyContinue
}
```
