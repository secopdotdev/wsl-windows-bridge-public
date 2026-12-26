# `real` mode: drive your own signed-in Chrome

Use this only when an agent has to act inside sessions you are already signed in to. Everything else should use the
throwaway automation profile (`scrap` mode).

**Risk:** while the connection is held, any process running as your WSL user can drive your signed-in Chrome,
including every site you are logged in to.

## One-time setup

1. In Chrome (144 or later), open `chrome://inspect/#remote-debugging` and tick the box. Do not start this Chrome
   with `--remote-debugging-port`: on the default profile that silently blocks the toggle.
2. NAT networking only: run `scripts/setup-windows-chrome-real-portproxy.ps1` in an elevated PowerShell on Windows.
   See [setup-windows-chrome-cdp-nat-bridge.md](setup-windows-chrome-cdp-nat-bridge.md).
3. `npm ci` in this checkout.

## Use

```bash
bin/win-chrome-real --no-launch        # is it reachable? one JSON line
bin/onboard-browser --mode real /path/to/project
```

Chrome shows an **Allow** prompt for each new connection. `bin/win-chrome-real-hold ensure <key8hex>` keeps one
approved connection per project so you answer once; `status` and `stop` manage it. It ends when Chrome, WSL or
Windows restarts, or after an idle time of 12 hours (`WIN_CHROME_REAL_HOLD_TTL`).

The tools never kill your Chrome. If it is running without the debugging server they refuse and say so.

## Not proven

The tests exercise the held connection against the automation Chrome, not your real profile. Neither of these has
been verified by a test: that the held connection sees your signed-in cookies, and that it survives a long idle
period across the port proxy. Check both by hand before you rely on them.
