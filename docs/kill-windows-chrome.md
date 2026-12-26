# The shared automation Chrome: start, ownership, stop

`bin/win-chrome-ensure --owner-pid PID` starts (or reuses) one Chrome with its own profile,
`C:\tmp\playwright-chrome-profile`, and CDP port 19222, and registers PID as an owner. It prints
`{"ready":true,"cdp_url":...}`. It is not your own Chrome profile.

```bash
bin/win-chrome-ensure --owner-pid $$
bin/win-chrome-kill --owner-pid $$
```

- `win-chrome-kill --owner-pid PID` releases that owner. Chrome is stopped only when no owner is left; otherwise the
  exit status is 7 and nothing is stopped.
- `win-chrome-kill --force` stops it whatever the owners.
- An owner whose process has ended, or whose registration is over 3 hours old, is dropped at the next `ensure`.
- A Chrome on that profile without port 19222 is reported as `foreign_chrome_on_profile` and never killed. Close it
  yourself.
- A watcher keeps windows placed and relaunches a Chrome that vanished while an owner is alive, at most 3 times.
  `WIN_CHROME_WATCH=0` turns the watcher off, `WIN_CHROME_RELAUNCH=0` turns relaunch off.

Known limit: a program that drives the port without registering through `ensure` is not counted as an owner, so a
last-owner kill also stops the Chrome it was using.

Chrome is expected at `C:\Program Files\Google\Chrome\Application\chrome.exe`.

## Known residual risk

During development, one scoped kill also closed the user's own Chrome, which ran at the same time with a different
profile. The cause was not found: the filter that picks the process looked correct afterwards. Save your work in your
own Chrome before relying on this tool. It prints the process it is about to kill (id, parent id, start time, command
line) to stderr first; keep that line if it ever closes the wrong window.
