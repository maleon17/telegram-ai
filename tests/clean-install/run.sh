#!/usr/bin/env bash
set -euo pipefail

host_main() {
    if [[ $# -gt 2 ]]; then
        echo "Usage: $0 [claude-bridge-directory] [codex-bridge-directory]" >&2
        exit 2
    fi
    local script_dir hub_dir sibling_dir claude_dir codex_dir
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
    hub_dir="$(cd "$script_dir/../.." && pwd -P)"
    sibling_dir="$(dirname "$hub_dir")"
    claude_dir="$(cd "${1:-$sibling_dir/claude-telegram-bridge}" && pwd -P)"
    codex_dir="$(cd "${2:-$sibling_dir/codex-telegram-bot}" && pwd -P)"
    [[ -f "$claude_dir/setup.sh" && -f "$codex_dir/setup.sh" ]] || {
        echo "Both source directories must contain setup.sh" >&2
        exit 2
    }
    docker build -t tgai-clean-install -f "$script_dir/Dockerfile" "$script_dir"
    docker run --rm --add-host api.telegram.org:127.0.0.1 \
        -v "$claude_dir:/src/claude:ro" \
        -v "$codex_dir:/src/codex:ro" \
        tgai-clean-install container
}

container_main() {
    [[ $EUID -eq 0 ]] || { echo "Container entrypoint must run as root" >&2; exit 2; }
    python3 - <<'PY' &
import json
import re
import ssl
from http.server import BaseHTTPRequestHandler, HTTPServer

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if re.fullmatch(r"/bot[^/]+/getMe", self.path):
            result = {"ok": True, "result": {"id": 1, "is_bot": True, "username": "test_bot"}}
        else:
            result = {"ok": True, "result": True}
        body = json.dumps(result).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_POST = do_GET

    def log_message(self, format, *args):
        pass

server = HTTPServer(("127.0.0.1", 443), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain("/etc/fake-telegram/cert.pem", "/etc/fake-telegram/key.pem")
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
PY
    local server_pid=$! ready=0 i
    trap "kill $server_pid 2>/dev/null || true" EXIT
    for ((i = 0; i < 50; i++)); do
        if python3 -c 'import socket; socket.create_connection(("127.0.0.1", 443), 0.2).close()' 2>/dev/null; then
            ready=1
            break
        fi
        sleep 0.1
    done
    [[ $ready -eq 1 ]] || { echo "Fake Telegram HTTPS server did not start" >&2; exit 1; }
    local name
    for name in claude codex; do
        git -c "safe.directory=/src/$name" -C "/src/$name" ls-files -z --cached > "/var/tmp/files-$name.list"
        chmod 0644 "/var/tmp/files-$name.list"
        prepare_pristine "/src/$name" "/var/tmp/pristine/$name" "/var/tmp/files-$name.list"
    done
    sudo -u installer -H env \
        PATH=/shims:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        HOME=/home/installer \
        /usr/local/bin/clean-install-run scenario
}

prepare_pristine() {
    # Runs as root: the mounted checkout and its files may be unreadable by the installer user.
    python3 - "$1" "$2" "$3" <<'PY'
import shutil
import sys
from pathlib import Path

source, destination = Path(sys.argv[1]), Path(sys.argv[2])
paths = Path(sys.argv[3]).read_bytes()
destination.mkdir(parents=True)
for name in paths.decode().split("\0"):
    if not name:
        continue
    path = Path(name)
    if path.name in {".env", "bridge.env"}:
        continue
    target = destination / path
    target.parent.mkdir(parents=True, exist_ok=True)
    if (source / path).is_symlink():
        target.symlink_to((source / path).readlink())
    else:
        shutil.copy2(source / path, target)
PY
    chown -R installer:installer "$2"
}

copy_checkout() {
    cp -a "$1" "$2"
}

run_setup() {
    local checkout=$1 name=$2 phase=$3 service=$4 isolation=$5 helpers=$6
    shift 6
    (
        cd "$checkout"
        env -u TELEGRAM_API_URL \
            -u HTTPS_PROXY -u https_proxy -u HTTP_PROXY -u http_proxy \
            -u ALL_PROXY -u all_proxy \
            NO_PROXY=api.telegram.org,127.0.0.1,localhost \
            SSL_CERT_FILE=/etc/fake-telegram/cert.pem \
            ASSUME_YES=1 BOT_TOKEN=000000:test OWNER_ID=1 \
            SERVICE_NAME="$service" LOCAL_BOT_API_SETUP=n INSTALL_VOICE=n \
            CODEX_CWD=/home/installer ENABLE_ISOLATION="$isolation" \
            TENANT_HELPER_DIR="$helpers" \
            ./setup.sh "$@"
    ) > "$work/$name-$phase.log" 2>&1
}

make_helpers() {
    local directory=$1 helper
    mkdir -p "$directory"
    for helper in tenant-provision tenant-run; do
        printf '%s\n' '#!/bin/sh' 'exit 0' > "$directory/$helper"
    done
    cat > "$directory/tenant-role" <<'EOF'
#!/bin/sh
if [ "${1:-}" = list ]; then
    printf '%s\n' '{"static":["1"],"dynamic":[]}'
fi
exit 0
EOF
    chmod 0755 "$directory/tenant-provision" "$directory/tenant-run" "$directory/tenant-role"
}

record() {
    printf '%-7s %s\n' "$1" "$2"
    if [[ $1 == FAIL ]]; then failures=$((failures + 1)); fi
}

report_check() {
    local label=$1
    shift
    if "$@"; then record OK "$label"; else record FAIL "$label"; fi
}

show_failure() {
    sed -n '1,80p' "$1" >&2
}

check_env() {
    local path=$1
    [[ -f "$path" ]] \
        && [[ $(stat -c %a "$path") == 600 ]] \
        && grep -Fxq 'TELEGRAM_BOT_TOKEN=000000:test' "$path" \
        && grep -Fxq 'OWNER_ID=1' "$path"
}

check_unit() {
    local checkout=$1 env_file=$2 service=$3 unit="/etc/systemd/system/$3.service"
    [[ -f "$unit" ]] \
        && grep -Fxq "User=installer" "$unit" \
        && grep -Fxq "WorkingDirectory=$checkout" "$unit" \
        && grep -Fxq "EnvironmentFile=$env_file" "$unit"
}

check_systemctl() {
    local service=$1 log=/tmp/systemctl.log
    [[ -f "$log" ]] \
        && grep -Fxq 'daemon-reload' "$log" \
        && grep -Fxq "enable $service.service" "$log" \
        && grep -Fxq "restart $service.service" "$log"
}

check_token_location() {
    local name=$1 service=$2 unit="/etc/systemd/system/$2.service"
    [[ -f "$unit" ]] || return 1
    if grep -Fq '000000:test' "$unit"; then return 1; fi
    if [[ $name == claude ]]; then
        local sudoers="/etc/sudoers.d/${service//./_}-restart"
        [[ -f "$sudoers" ]] || return 1
        if sudo grep -Fq '000000:test' "$sudoers"; then
            return 1
        else
            [[ $? -eq 1 ]] || return 1
        fi
    fi
}

check_repeat() {
    local path=$1
    [[ -f "$path" ]] \
        && [[ $(stat -c %a "$path") == 600 ]] \
        && grep -Fxq 'UNRELATED_KEY=keep-me' "$path" \
        && [[ $(grep -Fxc 'UNRELATED_KEY=keep-me' "$path") == 1 ]]
}

check_isolation() {
    local path=$1
    [[ -f "$path" ]] \
        && [[ $(stat -c %a "$path") == 600 ]] \
        && grep -Fxq 'BRIDGE_ISOLATION=on' "$path"
}

run_bridge() {
    local name=$1 source=$2 env_name=$3 service=$4
    local checkout="$work/$name-base" isolated="$work/$name-isolation"
    local env_file="$checkout/$env_name" helper_dir="$work/$name-helpers"
    local no_helpers="$work/no-helpers" repeat_args=()
    if ! copy_checkout "/var/tmp/pristine/$name" "$checkout"; then
        record FAIL "$name: copy source checkout"
        return
    fi
    if run_setup "$checkout" "$name" initial "$service" n "$no_helpers"; then
        record OK "$name: initial setup"
        report_check "$name: environment mode and values" check_env "$env_file"
        report_check "$name: installed unit" check_unit "$checkout" "$env_file" "$service"
        report_check "$name: systemctl shim calls" check_systemctl "$service"
        report_check "$name: token only in environment" check_token_location "$name" "$service"
        printf '%s\n' 'UNRELATED_KEY=keep-me' >> "$env_file"
        if [[ $name == codex ]]; then repeat_args=(--reinstall); fi
        if run_setup "$checkout" "$name" repeat "$service" n "$no_helpers" "${repeat_args[@]}"; then
            report_check "$name: repeat preserves unrelated key" check_repeat "$env_file"
        else
            record FAIL "$name: repeat setup"
            show_failure "$work/$name-repeat.log"
        fi
    else
        record FAIL "$name: initial setup"
        show_failure "$work/$name-initial.log"
    fi

    if ! copy_checkout "/var/tmp/pristine/$name" "$isolated"; then
        record FAIL "$name: copy isolation checkout"
        return
    fi
    make_helpers "$helper_dir"
    if run_setup "$isolated" "$name" isolation "$service-isolation" y "$helper_dir"; then
        report_check "$name: isolation enabled" check_isolation "$isolated/$env_name"
    else
        record FAIL "$name: isolation setup"
        show_failure "$work/$name-isolation.log"
    fi
}

scenario_main() {
    [[ $(id -un) == installer ]] || { echo "Scenario must run as installer" >&2; exit 2; }
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT
    failures=0
    printf '%-7s %s\n' RESULT CHECK
    run_bridge claude /src/claude bridge.env clean-claude
    run_bridge codex /src/codex .env clean-codex
    printf 'Failures: %s\n' "$failures"
    [[ $failures -eq 0 ]]
}

case "${1:-}" in
    container) container_main ;;
    scenario) scenario_main ;;
    *) host_main "$@" ;;
esac
