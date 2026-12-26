# Give a project its own browser subagents (Claude Code)

`bin/onboard-browser` installs Claude Code subagent files into `<project>/.claude/agents/`. The browser tools then
exist only inside those subagents, and only in that project. Nothing global is installed.

```bash
npm ci
bin/onboard-browser --mode scrap /path/to/project    # throwaway automation Chrome
bin/onboard-browser --mode real /path/to/project     # your signed-in Chrome, see drive-windows-chrome-real.md
bin/onboard-browser --mode scrap --remove /path/to/project
```

Then start a new Claude Code session in the project and accept the folder-trust dialog; inline MCP servers in a
project agent are skipped until the folder is trusted.

- The agent files hold this checkout's absolute paths and are added to the project's git exclude. Move the checkout
  and you must run the command again.
- A file that exists and differs from what would be written is not overwritten.
- `--profile lite` installs only the Playwright agent with 12 tools.
- `--allow-run-code` lets the Playwright agent run arbitrary Node code as your WSL user (files, environment,
  network, processes). It is off by default and never available in real mode.
- `--pointer` adds a one-line note to the project's `CLAUDE.md`; `--pointer-line` only prints it.

The agent definitions name the `sonnet` model; edit the templates in `tools/browser-scrap-agent/` and
`tools/browser-real-agent/` to change it.
