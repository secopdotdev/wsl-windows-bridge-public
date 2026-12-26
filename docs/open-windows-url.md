# Open a URL or file in Windows from WSL

## For a program or agent

```bash
bin/win-open-url 'https://example.com'
```

It takes an `http(s)` URL, a URL with another registered scheme, an absolute WSL path or a `C:\` path, and opens it
with the Windows default handler. Given a program or script (`.exe`, `.bat`, `.ps1`, ...), that runs it, without
asking. It prints `{"opened","reason","url"}`. It refuses input with no scheme or an
unregistered scheme, and URLs over 32046 characters.

The URL is echoed in the output. If it carries a token or code, treat the output as secret.

Do not use `explorer.exe`, `cmd.exe /c start`, `.url` files or `xdg-open` for this: from WSL they can fail without
an error.

## For a clickable link: the local trigger server

`bin/win-open-trigger-server` listens on `127.0.0.1:8767` (change it with `WIN_OPEN_TRIGGER_PORT`), so a plain
`http://localhost:8767/open?u=<url-encoded target>` link opens the target in Windows. `GET /health` returns 200, or
503 when the WSL interop socket is not usable.

It accepts `http(s)` URLs, `/mnt/...`, `/home/...` and drive-letter paths. A click never runs a program: a local path
is opened only if it exists and is a folder or one of these file types: `txt md log csv tsv json yaml yml xml pdf png
jpg jpeg gif webp bmp svg htm html docx xlsx pptx odt ods odp mp3 mp4 wav zip`. Symbolic links are followed first, and
it is the real file that is checked and opened. A real path that contains `%`, `#` or `?`, or has a name ending in a
dot or space, is refused too. Drive-letter paths are looked up under `/mnt`. It refuses requests that look like they
come from a web page (Host, Sec-Fetch-Site and Origin checks). It does not restrict local processes:
anything running as your user can call it, and can run `bin/win-open-url` directly.

To run it under systemd (needs systemd enabled in WSL, and `npm ci` once so the stable link exists):

```bash
mkdir -p ~/.config/systemd/user
cp systemd/win-open-trigger.service ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now win-open-trigger.service
tools/check-win-open-trigger-health.sh
```

The unit starts `~/.local/share/wsl-windows-bridge/bin/win-open-trigger-server` and sets
`WSL_INTEROP=/run/WSL/1_interop`; change that line if the health check says the socket is missing on your machine.
