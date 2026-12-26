# A throwaway Chrome for an interactive sign-in

`bin/win-chrome-signin` starts a Windows Chrome on a new, empty profile so that a person can sign in to a site and a
helper program can attach to that one window afterwards.

```bash
bin/win-chrome-signin --profile-dir 'C:\tmp\gg-signin-0123456789abcdef'
```

- The folder name must be `gg-signin-` followed by 16 lowercase hex characters, under `C:\tmp`. Any other path is
  refused, so the tool cannot be pointed at a real profile. Use a new random name each time.
- Chrome picks a free debugging port and writes it to `<profile>\DevToolsActivePort`; the caller polls that file.
- The tool never reads, reuses or kills another Chrome. Closing the window and deleting the profile is the caller's
  job.
- Reaching the port from WSL works with mirrored networking only: no port proxy is set up for it.
