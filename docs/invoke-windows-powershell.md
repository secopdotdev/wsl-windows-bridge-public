# Run PowerShell and Windows programs from WSL

Every tool prints JSON on stdout. Check the exit status and, for `win-pwsh`, the `exit_code` field.

## PowerShell

```bash
bin/win-pwsh -Command 'Get-Date -Format o'
```

```json
{"stdout":"...","stderr":"","exit_code":0}
```

- The process exit status says whether PowerShell ran: 0 ran, 64 usage, 69 prerequisite missing, 74 internal.
  What the command itself returned is in `exit_code`.
- PowerShell 7, 7 preview, 6 or Windows PowerShell 5.1 is found through `/proc/mounts`, so it works with
  `appendWindowsPath=false` and non-default mount roots.
- It runs with `-NoProfile -NonInteractive` in the Windows system drive root, and refuses `-WorkingDirectory`.
- It runs without elevation. A command that needs elevation fails or hangs; run it yourself in an elevated window.
- Never splice untrusted data into the `-Command` string: a quote inside it becomes PowerShell code.
  Use one of the other tools, which escape their input.

## Start, look up and stop a program

```bash
bin/win-launch /mnt/c/Windows/System32/winver.exe
bin/win-query --pid PID
bin/win-kill --pid PID --image-name NAME --start-time TIME
```

`win-launch` prints `pid`, `image_name`, `start_time` and `window_title`. `win-kill` kills the process tree only when
the pid, image name and start time all still match, so a reused pid is not killed. If `firefox.exe` or `notepad.exe`
hands the launch to an instance that is already running, `win-launch` reports `handed_off: true` with no pid.
