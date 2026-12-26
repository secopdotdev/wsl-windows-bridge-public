# wsl-windows-bridge

Small command-line tools that let a program in WSL2 (a script, or a coding agent) work with the Windows machine it
runs on: run PowerShell, start and stop programs, open URLs, and drive Chrome over MCP. They handle the usual WSL
interop problems: quoting, working directory, exit codes, finding PowerShell and the host address.

It controls only the Windows host of the WSL instance it runs in. There is no remote control.

## What is in it

| Task | Tool | Notes |
|---|---|---|
| Run PowerShell | `bin/win-pwsh` | [docs/invoke-windows-powershell.md](docs/invoke-windows-powershell.md) |
| Start, look up, kill a program | `bin/win-launch`, `bin/win-query`, `bin/win-kill` | same page |
| Open a URL or file | `bin/win-open-url`, `bin/win-open-trigger-server` | [docs/open-windows-url.md](docs/open-windows-url.md) |
| Find the Windows host address | `bin/resolve-windows-host`, `bin/check-windows-network-state` | NAT or mirrored, resolved live |
| Automation Chrome | `bin/win-chrome-ensure`, `bin/win-chrome-kill`, `bin/win-chrome-doctor` | [docs/kill-windows-chrome.md](docs/kill-windows-chrome.md), [docs/chrome-window-visibility.md](docs/chrome-window-visibility.md) |
| Your own signed-in Chrome | `bin/win-chrome-real`, `bin/win-chrome-real-hold` | [docs/drive-windows-chrome-real.md](docs/drive-windows-chrome-real.md) |
| MCP servers for Chrome | `bin/playwright-mcp-windows`, `bin/chrome-devtools-mcp-windows` | [docs/drive-windows-chrome-devtools-mcp.md](docs/drive-windows-chrome-devtools-mcp.md) |
| Browser subagents for Claude Code | `bin/onboard-browser` | [docs/onboard-browser.md](docs/onboard-browser.md) |
| Interactive sign-in window | `bin/win-chrome-signin` | [docs/sign-in-chrome.md](docs/sign-in-chrome.md) |

Every tool in `bin/` accepts `--help`, which lists its usage and exit codes.

**Read before use.** These tools run code and open things on your Windows desktop with your account's rights. The
Chrome debugging ports have no authentication. With NAT networking the forwarded ports can be reached by every user,
every WSL2 distribution and every container on NAT inside WSL, not only by you; in `real` mode that port is your
signed-in browser. The one-time setup changes Windows: it adds port proxies and firewall rules, and optionally a
scheduled task that runs as SYSTEM.
[How to remove them](docs/setup-windows-chrome-cdp-nat-bridge.md#remove). See the linked pages.

## Requirements

- WSL2 with Windows interop turned on, and Windows PowerShell 5.1 or PowerShell 7 on the host.
- In WSL: bash, `jq`, `curl`, `flock`, `ip` and `ss` (iproute2), `python3`, and `git` for the onboarding commands.
  Paths such as `/usr/bin/jq` follow the Debian/Ubuntu layout.
- Node.js 22.12 or later, for the Chrome tools, the MCP servers and the trigger server.
- Google Chrome on Windows at `C:\Program Files\Google\Chrome\Application\chrome.exe`, for the Chrome tools.

## Install

From the checkout:

```bash
npm ci
```

This installs `playwright-core` and `ws`, and creates the link `~/.local/share/wsl-windows-bridge` to the checkout
(it leaves an existing path alone). Other projects and the systemd unit use that link.

There is nothing to add to `PATH`; call the tools by path.

## Usage

Run these from the checkout, inside WSL:

```bash
bin/resolve-windows-host
bin/win-pwsh -Command 'Get-Date -Format o'
bin/win-open-url 'https://example.com'
```

`win-pwsh` answers with one JSON object. Check `exit_code` in it:

```json
{"stdout":"...","stderr":"","exit_code":0}
```

With networking in NAT mode, the Chrome tools need a one-time setup on Windows, which opens firewall ports:
[docs/setup-windows-chrome-cdp-nat-bridge.md](docs/setup-windows-chrome-cdp-nat-bridge.md). Then:

```bash
bin/onboard-browser --mode scrap /path/to/your/project
```

## Tests

On a Linux machine without Windows (needs `git`, `jq`, `curl`, `flock`, `ip`, `ss`, `python3`, Node.js 22.12+ and
`shellcheck`; with `pwsh` installed the PowerShell scripts are tested too):

```bash
npm ci
bash tests/run-offline.sh
```

This runs the tests that use stand-ins instead of Windows: argument and help contracts, the host-address decision,
URL escaping and refusal, the trigger server, the CDP filtering proxy, window-slot and Chrome ownership logic, the
onboarding installers, and shellcheck on two launchers. With `pwsh`, it also runs the setup, repair and removal
PowerShell against stand-ins for the Windows commands; without it that part prints SKIP. `ss` must be at `/usr/bin/ss`
and `curl` at `/usr/bin/curl`.

It does not cover anything that needs a Windows host: running real Windows PowerShell (so not whether a quoted payload
stays inert there), starting or killing real Windows processes, real firewall rules, port proxies or scheduled tasks,
real Chrome windows and clicks, the MCP servers against Chrome, or `real` mode.

The other scripts in `tests/` are live tests. Run them one at a time on a WSL machine; several open windows or
Chrome on your desktop, so read a script before you run it.

## Known limits and what is not verified

- **No Windows-side test was run on this copy.** Only the offline tests above were run on it, on Linux with Windows
  hidden. Of the `bin/` commands shown above, only `bin/win-pwsh` was run against Windows from this copy, for a
  read-only query.
- On a WSL machine the offline runner was run only with the Windows drives hidden.
- The two `scripts/setup-windows-chrome-*-portproxy.ps1` scripts, the repair task's port selection and the removal
  commands were checked on Linux with stand-in Windows commands only, and have not been run on Windows. In particular
  it is not verified on Windows that the bridge is reachable with the Hyper-V rules limited to the adapter's subnet.
- `real` mode: that the held connection sees your signed-in cookies, and survives long idle periods, is not proven.
- Chrome must be at its default install path.
- Window slots exist on portrait monitors only.
- `bin/win-chrome-kill` once closed the user's own Chrome during development, cause not found; see
  [docs/kill-windows-chrome.md](docs/kill-windows-chrome.md#known-residual-risk).
- `bin/win-chrome-signin` accepts only profile folders named `C:\tmp\gg-signin-<16 hex>`.

## License

MIT, see [LICENSE](LICENSE).
