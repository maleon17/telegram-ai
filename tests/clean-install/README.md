# Clean install check

This harness checks the current local checkouts of the Claude and Codex bridges, ClaudeAsk, CodexAsk, and telegram-ai-core in a disposable Debian 12 container. It copies Git-tracked files with their current working-tree contents, so local edits are included while runtime files are excluded. It runs each product's `setup.sh` as an ordinary user. For the bridges, it checks the private environment file, installed unit, synthetic token location, repeat install, and optional tenant isolation. For each Ask worker, it checks the component registry, hashed relay token and private worker token file, private `jarvis.env`, installed worker and relay units, `systemctl` calls, and a repeat install without an instance ID that preserves an unrelated environment key and does not mint another token. It reports OK or FAIL for each check and exits nonzero on failure.

The container uses a fake HTTPS Telegram API, CLI and `systemctl` shims, and stub tenant helpers. The Ask installers use separate writable copies of telegram-ai-core and install the relay's Python dependencies from PyPI, so the container needs ordinary network access. It does not test real systemd services, real tenants or tenant watcher installers, a real Telegram bot, the isolation installer, or agent authentication.

From the hub repository:

```sh
sudo bash tests/clean-install/run.sh [path-to-claude-bridge] [path-to-codex-bridge] [path-to-claude-ask] [path-to-codex-ask] [path-to-telegram-ai-core]
```

Without arguments, the script uses the sibling `claude-telegram-bridge`, `codex-telegram-bot`, `claude-jarvis`, `codex-jarvis`, and `telegram-ai-core` directories. The original two positional arguments remain supported. Docker is required on the host. The source checkouts are mounted read-only; all installation effects stay inside the disposable container.
