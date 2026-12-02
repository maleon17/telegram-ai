FROM debian:12-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        bash git python3 python3-venv sudo ca-certificates openssl \
    && rm -rf /var/lib/apt/lists/* \
    && useradd -m -s /bin/bash installer \
    && printf '%s\n' \
        'installer ALL=(ALL) NOPASSWD: ALL' \
        'Defaults:installer secure_path="/shims:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"' \
        > /etc/sudoers.d/installer \
    && chmod 0440 /etc/sudoers.d/installer \
    && mkdir -p /shims /etc/fake-telegram /etc/systemd/system \
    && openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
        -subj '/CN=api.telegram.org' \
        -addext 'subjectAltName=DNS:api.telegram.org' \
        -keyout /etc/fake-telegram/key.pem \
        -out /etc/fake-telegram/cert.pem >/dev/null 2>&1 \
    && chmod 0644 /etc/fake-telegram/cert.pem \
    && chmod 0600 /etc/fake-telegram/key.pem \
    && printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$*" >> /tmp/systemctl.log' \
        'if [ -f /tmp/systemctl-matrix ]; then' \
        '  case "$1" in' \
        '    is-active) [ -f "/tmp/systemctl-active/${3:-${2:-}}" ]; exit $? ;;' \
        '    start|restart) : > "/tmp/systemctl-active/$2" ;;' \
        '    enable) if [ "${2:-}" = --now ]; then : > "/tmp/systemctl-active/$3"; fi ;;' \
        '  esac' \
        'else' \
        '  [ "${1:-}" = is-active ] && exit 1' \
        'fi' \
        'exit 0' > /shims/systemctl \
    && printf '%s\n' '#!/bin/sh' '[ "${1:-}" = "--version" ] && echo 0.0.0-test' 'exit 0' > /shims/claude \
    && printf '%s\n' '#!/bin/sh' '[ "${1:-}" = "--version" ] && echo 0.0.0-test' 'exit 0' > /shims/codex \
    && printf '%s\n' '#!/bin/sh' 'exit 0' > /shims/visudo \
    && chmod 0755 /shims/systemctl /shims/claude /shims/codex /shims/visudo

ENV PATH="/shims:${PATH}"

COPY run.sh /usr/local/bin/clean-install-run
COPY matrix_check.py /usr/local/bin/clean-install-matrix-check
RUN chmod 0755 /usr/local/bin/clean-install-run /usr/local/bin/clean-install-matrix-check

ENTRYPOINT ["/usr/local/bin/clean-install-run"]
