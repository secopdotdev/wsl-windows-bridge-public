# MCP servers for Windows Chrome

Two wrappers start an MCP server (stdio) in WSL that drives the Windows Chrome. An MCP client starts them; you do
not run them by hand.

- `bin/playwright-mcp-windows [--mode scrap|real] [--hold KEY8HEX]` runs `@playwright/mcp`.
- `bin/chrome-devtools-mcp-windows [--mode scrap|real] [--isolated]` runs `chrome-devtools-mcp`, with its usage
  statistics and performance field-data lookups turned off.

Both fetch the server with `npx` on first use (versions are pinned in the scripts; override with `PW_MCP_VERSION` or
`CDP_MCP_VERSION`). They need the Linux `npx`, not the Windows one.

## Sharing and `--isolated`

By default the DevTools server shares the automation Chrome's context with every other session: the same tabs and
cookies. With `--isolated` the session gets its own browser context through `tools/cdp-context-proxy.mjs`:

- it does not see other sessions' tabs or cookies, and starts logged out;
- it cannot record a performance trace, because a trace covers the whole browser.

The isolation is one-way and is not a security boundary: other programs that reach the Chrome port, including any
agent with a shell, can still see everything.
