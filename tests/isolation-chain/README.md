# Isolation chain harness

Run from the hub checkout with `sudo bash tests/isolation-chain/run.sh`. The script builds a Debian 12 container and runs it without `--privileged`. It mounts the sibling `telegram-ai-core` checkout read-only, copies its tracked files to a pristine root-owned directory, and makes all system changes inside the disposable container.

The scenario installs the isolation helpers, provisions an administrator and a regular tenant, and checks their homes and relay instance directories. It starts a real relay process under `telegram-relay`, then exercises upload, ask/result, cross-tenant access denial, delegation through a fake bridge, bridge token CLI access, and repeated `relay-instance ensure`. Each check prints `OK`, `FAIL`, or `SKIP`; any `FAIL` makes the script exit nonzero. If the live installer cannot run, its check is marked `SKIP` with the reason and the harness attempts the documented user and directory setup for the remaining checks.

The harness does not test real systemd, quotas or a loop image, firewall enforcement, Tailscale, or real agents. The `systemctl` command is shimmed. The worker and bridge are small protocol fakes. Package installation and the `cryptography` wheel download happen only while building the container image.
