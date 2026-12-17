# Security

## Reporting a vulnerability

Use GitHub's private vulnerability reporting (the Security tab's "Report a vulnerability" button). Include the affected script or config, how to reproduce the problem, its impact, and a suggested fix if you have one. There is no bounty program.

## Design

- **Loopback by default.** The committed `config/profile.example.json` listens on `127.0.0.1` and `validate.sh` enforces that. A gitignored `config/profile.json` may bind a private address (RFC 1918, shared/CGNAT, or IPv6 ULA) only when it sets `safety.launchRequiresLoopback` to `false` and lists explicit, non-wildcard `allowedHosts`; `splash_serve_args` refuses every other non-loopback host and any wildcard `allowedHosts` entry. No public-interface binding is supported.
- **Authenticated.** An API key is created once in a state directory outside the repository, stored at mode `0600`, and handed to Splash through its environment, never as a command-line argument. Creation rejects symlinks and non-regular files, and the key is validated before use. The recipe's own curl calls run with `-q --noproxy '*'`, receive the key on standard input, and never print it; the key is not exported into the environment of later curl or Python children.
- **Pinned.** Model and draft are pinned to full commit hashes, every pinned file is checked against its size and a required sha256 (a missing or invalid hash fails closed), and `start.sh` refuses to serve any other revision. Every later start is offline.
- **Tested versions only.** `bootstrap.sh` and `start.sh` refuse a Splash version other than the tested one, and `bootstrap.sh` refuses a Mac older than an M3, unless `SPLASH_ALLOW_UNTESTED=1` is set.
- **No half-started server.** In normal mode, if a start-up check fails, `start.sh` stops the server it launched and verifies that the launched server is the one answering before sending the API key. `SPLASH_FOREGROUND=1` execs Splash for a service manager, which owns liveness; the normal-mode gates are the tested path.
- **Checked in CI.** `validate.sh` scans `git ls-files` (or the working tree outside Git) and rejects API keys, tokens, private keys, absolute user paths and private network addresses, fails if `config/profile.json` is committed, and never prints matched secret text. It also smoke-tests argument validation under the system Bash, including Bash 3.2 on macOS, and refuses public or wildcard binds.

One trust boundary: Splash has no install command, so the first run needs one online start, which downloads and loads the files before the sha256 checks run. Up to that point the commit pins are the control.

## Not accepted

- Committing an API key, token or private key.
- Binding to a public interface, or a non-loopback bind without `allowedHosts` and an API key.
- Dropping the revision pins or the sha256 checks without updating the README.
- Raising the memory budget without re-measuring the README's memory section.
