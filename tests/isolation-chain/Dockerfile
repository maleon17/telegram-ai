FROM debian:12-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        bash git python3 python3-venv sudo acl ca-certificates curl nftables \
    && rm -rf /var/lib/apt/lists/* \
    && useradd -m -u 1000 -s /bin/bash bridge \
    && mkdir -p /run/systemd/system /shims /opt/telegram-ai/relay \
    && python3 -m venv /opt/telegram-ai/relay/.venv \
    && /opt/telegram-ai/relay/.venv/bin/python -m pip install --no-cache-dir 'cryptography>=43' \
    && printf '%s\n' \
        '#!/bin/sh' \
        'case "${1:-}" in' \
        '  enable)' \
        '    shift' \
        '    if [ "${1:-}" = --now ]; then shift; fi' \
        '    mkdir -p /tmp/systemctl-enabled' \
        '    for unit in "$@"; do : > "/tmp/systemctl-enabled/$unit"; done ;;' \
        '  is-enabled)' \
        '    [ -e "/tmp/systemctl-enabled/${3:-${2:-}}" ]; exit $? ;;' \
        '  is-active) exit 1 ;;' \
        'esac' \
        'exit 0' > /shims/systemctl \
    && chmod 0755 /shims/systemctl

ENV PATH="/shims:${PATH}"

COPY run.sh /usr/local/bin/isolation-chain-run
RUN chmod 0755 /usr/local/bin/isolation-chain-run

ENTRYPOINT ["/usr/local/bin/isolation-chain-run"]
