# Clean install check

This harness checks the current local checkouts of the Claude and Codex bridges in a disposable Debian 12 container. It copies Git-tracked files with their current working-tree contents, so local edits are included while runtime files are excluded. It runs each `setup.sh` as an ordinary user, checks the private environment file and installed unit, checks that the synthetic token is absent from generated service files, and checks a repeat install and optional tenant isolation. It reports OK or FAIL for each check and exits nonzero on failure.

The container uses a fake HTTPS Telegram API, CLI and `systemctl` shims, and stub tenant helpers. It does not test a real systemd service, real isolation helpers, a real Telegram bot, or agent authentication.

From the hub repository:

```sh
tests/clean-install/run.sh [path-to-claude-bridge] [path-to-codex-bridge]
```

Without arguments, the script uses the sibling `claude-telegram-bridge` and `codex-telegram-bot` directories. Docker is required on the host. The source checkouts are mounted read-only; all installation effects stay inside the disposable container.
