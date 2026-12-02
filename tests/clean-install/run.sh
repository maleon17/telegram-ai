#!/usr/bin/env bash
set -euo pipefail

host_main() {
    if [[ $# -gt 5 ]]; then
        echo "Usage: $0 [claude-bridge-directory] [codex-bridge-directory] [claude-ask-directory] [codex-ask-directory] [telegram-ai-core-directory]" >&2
        exit 2
    fi
    local script_dir hub_dir sibling_dir claude_dir codex_dir claude_ask_dir codex_ask_dir core_dir
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
    hub_dir="$(cd "$script_dir/../.." && pwd -P)"
    sibling_dir="$(dirname "$hub_dir")"
    claude_dir="$(cd "${1:-$sibling_dir/claude-telegram-bridge}" && pwd -P)"
    codex_dir="$(cd "${2:-$sibling_dir/codex-telegram-bot}" && pwd -P)"
    claude_ask_dir="$(cd "${3:-$sibling_dir/claude-jarvis}" && pwd -P)"
    codex_ask_dir="$(cd "${4:-$sibling_dir/codex-jarvis}" && pwd -P)"
    core_dir="$(cd "${5:-$sibling_dir/telegram-ai-core}" && pwd -P)"
    [[ -f "$claude_dir/setup.sh" && -f "$codex_dir/setup.sh" \
        && -f "$claude_ask_dir/setup.sh" && -f "$codex_ask_dir/setup.sh" \
        && -f "$core_dir/install_relay.sh" && -f "$core_dir/telegram_actions_mcp.py" ]] || {
        echo "Bridge and worker directories must contain setup.sh; core must contain install_relay.sh and telegram_actions_mcp.py" >&2
        exit 2
    }
    docker build -t tgai-clean-install -f "$script_dir/Dockerfile" "$script_dir"
    docker run --rm --add-host api.telegram.org:127.0.0.1 \
        -v "$claude_dir:/src/claude:ro" \
        -v "$codex_dir:/src/codex:ro" \
        -v "$claude_ask_dir:/src/claude-ask:ro" \
        -v "$codex_ask_dir:/src/codex-ask:ro" \
        -v "$core_dir:/src/core:ro" \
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
    install -m 0666 /dev/null /tmp/systemctl.log
    local name
    for name in claude codex claude-ask codex-ask core; do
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
            CODEX_CWD="${MATRIX_HOME:-/home/installer}" ENABLE_ISOLATION="$isolation" \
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

check_worker_registry() {
    local config_dir=$1 component=$2 checkout=$3 unit=$4
    python3 - "$config_dir/registry.json" "$component" "$checkout" "$unit" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    entry = json.load(handle)["components"][sys.argv[2]]
assert entry["path"] == sys.argv[3]
assert entry["unit"] == sys.argv[4]
assert entry["instances"] == "testbot"
PY
}

check_worker_token() {
    local config_dir=$1 token_env=$2
    [[ $(stat -c %a "$config_dir/relay-tokens.json") == 600 \
        && $(stat -c %a "$token_env") == 600 ]] || return 1
    python3 - "$config_dir/relay-tokens.json" "$token_env" <<'PY'
import hashlib
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    raw = handle.read()
    hashes = json.loads(raw)
with open(sys.argv[2], encoding="utf-8") as handle:
    values = [line.removeprefix("JARVIS_RELAY_TOKENS_JSON=") for line in handle
              if line.startswith("JARVIS_RELAY_TOKENS_JSON=")]
assert len(values) == 1
tokens = json.loads(values[0])
assert list(tokens) == ["testbot"]
token = tokens["testbot"]
assert isinstance(token, str) and token
assert hashes == {hashlib.sha256(token.encode()).hexdigest(): "testbot"}
assert token not in raw
PY
}

check_worker_unit() {
    local checkout=$1 config_dir=$2 worker_unit=$3 relay_unit=$4 token_env=$5
    local worker_file="/etc/systemd/system/$worker_unit"
    local relay_file="/etc/systemd/system/$relay_unit"
    [[ -f "$worker_file" && -f "$relay_file" ]] \
        && grep -Fxq 'User=installer' "$worker_file" \
        && grep -Fxq "WorkingDirectory=$checkout" "$worker_file" \
        && grep -Fxq "EnvironmentFile=-$checkout/jarvis.env" "$worker_file" \
        && grep -Fxq "EnvironmentFile=-$token_env" "$worker_file" \
        && grep -Fxq 'User=installer' "$relay_file" \
        && grep -Fxq "Environment=TELEGRAM_AI_CONFIG_DIR=$config_dir" "$relay_file"
}

check_worker_systemctl() {
    local worker_unit=$1 relay_unit=$2 log=/tmp/systemctl.log
    [[ -f "$log" ]] \
        && grep -Fxq "enable $relay_unit" "$log" \
        && grep -Fxq "start $relay_unit" "$log" \
        && grep -Fxq "enable --now $worker_unit" "$log" \
        && [[ $(grep -Fxc 'daemon-reload' "$log") -ge 2 ]]
}

check_worker_repeat() {
    local env_file=$1 config_dir=$2 token_env=$3 snapshot=$4
    check_repeat "$env_file" \
        && cmp -s "$config_dir/relay-tokens.json" "$snapshot/relay-tokens.json" \
        && cmp -s "$token_env" "$snapshot/worker-token.env"
}

run_worker_setup() {
    local checkout=$1 core=$2 name=$3 phase=$4 config_dir=$5 state_dir=$6 relay_unit=$7 worker_unit=$8 auth_file=$9
    local -a instance_env=()
    if [[ $phase == initial ]]; then
        instance_env=(JARVIS_INSTANCE_ID="${MATRIX_INSTANCE_ID:-testbot}")
    else
        instance_env=(-u JARVIS_INSTANCE_ID)
    fi
    (
        cd "$checkout"
        env "${instance_env[@]}" \
            TELEGRAM_AI_CORE_DIR="$core" \
            TELEGRAM_AI_CONFIG_DIR="$config_dir" JARVIS_STATE_DIR="$state_dir" \
            JARVIS_RELAY_QUEUE_SERVICE="$relay_unit" \
            JARVIS_OWNER_NAME='Test Owner' JARVIS_OWNER_TG_ID=1 \
            JARVIS_INSTANCE_OWNER_TG_ID=1 JARVIS_NOMATS_CHAT_IDS=1 \
            JARVIS_PERSONA_DIR="$checkout/personas" \
            CLAUDE_JARVIS_WATCHER_SERVICE="$worker_unit" \
            CODEX_JARVIS_SERVICE="${worker_unit%.service}" \
            CODEX_JARVIS_CWD="$checkout/workspace" \
            CODEX_JARVIS_HOME_DIR="$checkout/codex_home" \
            CODEX_JARVIS_AUTH_FILE="$auth_file" \
            ./setup.sh </dev/null
    ) > "$work/$name-$phase.log" 2>&1
}

run_worker() {
    local name=$1 token_name=$2
    local checkout="$work/$name" core="$work/$name-core"
    local config_dir="$work/$name-config" state_dir="$work/$name-state"
    local worker_unit="clean-$name-worker.service" relay_unit="clean-$name-relay.service"
    local token_env="$config_dir/relay-token-$token_name.env"
    local snapshot="$work/$name-snapshot" auth_file="$work/$name-auth.json"
    if ! copy_checkout "/var/tmp/pristine/$name" "$checkout" \
        || ! copy_checkout /var/tmp/pristine/core "$core"; then
        record FAIL "$name: copy source checkouts"
        return
    fi
    printf '{}\n' > "$auth_file"
    chmod 600 "$auth_file"
    : > /tmp/systemctl.log
    if run_worker_setup "$checkout" "$core" "$name" initial "$config_dir" "$state_dir" "$relay_unit" "$worker_unit" "$auth_file"; then
        record OK "$name: initial setup"
        report_check "$name: registry entry" check_worker_registry "$config_dir" "$name" "$checkout" "$worker_unit"
        report_check "$name: token hash and private worker file" check_worker_token "$config_dir" "$token_env"
        report_check "$name: private jarvis.env" test -f "$checkout/jarvis.env"
        report_check "$name: jarvis.env mode" test "$(stat -c %a "$checkout/jarvis.env" 2>/dev/null || true)" = 600
        report_check "$name: installed units" check_worker_unit "$checkout" "$config_dir" "$worker_unit" "$relay_unit" "$token_env"
        report_check "$name: systemctl shim calls" check_worker_systemctl "$worker_unit" "$relay_unit"
        mkdir -p "$snapshot"
        if [[ -f "$config_dir/relay-tokens.json" ]]; then
            cp "$config_dir/relay-tokens.json" "$snapshot/relay-tokens.json"
        fi
        if [[ -f "$token_env" ]]; then
            cp "$token_env" "$snapshot/worker-token.env"
        fi
        printf '%s\n' 'UNRELATED_KEY=keep-me' >> "$checkout/jarvis.env"
        if run_worker_setup "$checkout" "$core" "$name" repeat "$config_dir" "$state_dir" "$relay_unit" "$worker_unit" "$auth_file"; then
            report_check "$name: repeat preserves env and token" check_worker_repeat "$checkout/jarvis.env" "$config_dir" "$token_env" "$snapshot"
        else
            record FAIL "$name: repeat setup"
            show_failure "$work/$name-repeat.log"
        fi
    else
        record FAIL "$name: initial setup"
        show_failure "$work/$name-initial.log"
    fi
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

matrix_product() {
    local scenario=$1 name=$2 phase=$3 base=$4 home=$5
    local checkout="$base/products/$name" core="$base/core"
    local config_dir="$home/.config/telegram-ai" state_dir="$home/.local/state/telegram-ai"
    local service="matrix-$scenario-$name" relay="matrix-$scenario-relay.service"
    local auth_file="$home/codex-auth.json" instance="${name//-/_}"
    local -a repeat_args=()
    if [[ $name == claude || $name == codex ]]; then
        [[ $name == codex && $phase == repeat ]] && repeat_args=(--reinstall)
        MATRIX_HOME="$home" HOME="$home" TELEGRAM_AI_CONFIG_DIR="$config_dir" \
            JARVIS_STATE_DIR="$state_dir" run_setup "$checkout" "matrix-$scenario-$name" \
            "$phase" "$service" n "$base/no-helpers" "${repeat_args[@]}"
    else
        MATRIX_INSTANCE_ID="$instance" HOME="$home" \
            run_worker_setup "$checkout" "$core" "matrix-$scenario-$name" \
            "$phase" "$config_dir" "$state_dir" "$relay" "$service.service" "$auth_file"
    fi
}

matrix_scenario() {
    local scenario=$1
    shift
    local base="$work/matrix-$scenario" home="$work/matrix-$scenario/home"
    local name phase step=0 log
    mkdir -p "$base/products" "$home"
    : > /tmp/systemctl.log
    : > /tmp/systemctl-matrix
    rm -rf /tmp/systemctl-active
    mkdir -p /tmp/systemctl-active
    printf '{}\n' > "$home/codex-auth.json"
    chmod 600 "$home/codex-auth.json"
    for name in "$@"; do
        if [[ ! -d "$base/products/$name" ]]; then
            if ! copy_checkout "/var/tmp/pristine/$name" "$base/products/$name"; then
                record FAIL "matrix $scenario: copy $name"
                continue
            fi
        fi
    done
    if [[ " $* " == *"-ask "* ]]; then
        if ! copy_checkout /var/tmp/pristine/core "$base/core"; then
            record FAIL "matrix $scenario: copy core"
            return
        fi
    fi
    if [[ $scenario != solo-* ]]; then
        if ! python3 "$matrix_checker" seed "$base"; then
            record FAIL "matrix $scenario: foreign marker"
            return
        fi
    fi
    for name in "$@"; do
        step=$((step + 1))
        phase=initial
        [[ -f "$base/products/$name/bridge.env" || -f "$base/products/$name/.env" \
            || -f "$base/products/$name/jarvis.env" ]] && phase=repeat
        if matrix_product "$scenario" "$name" "$phase" "$base" "$home"; then
            record OK "matrix $scenario step $step: $name $phase setup"
        else
            record FAIL "matrix $scenario step $step: $name $phase setup"
            show_failure "$work/matrix-$scenario-$name-$phase.log"
        fi
        log="$work/matrix-$scenario-$name-$phase.check.log"
        if python3 "$matrix_checker" verify "$base" "$scenario" "$name" "$phase" \
                "$work/matrix-$scenario-$name-$phase.log" > "$log" 2>&1; then
            record OK "matrix $scenario step $step: artifacts and coexistence"
        else
            record FAIL "matrix $scenario step $step: artifacts and coexistence"
            show_failure "$log"
        fi
    done
    rm -f /tmp/systemctl-matrix
}

run_matrix() {
    matrix_checker="/usr/local/bin/clean-install-matrix-check"
    matrix_scenario solo-claude claude claude
    matrix_scenario solo-codex codex codex
    matrix_scenario solo-claude-ask claude-ask claude-ask
    matrix_scenario solo-codex-ask codex-ask codex-ask
    matrix_scenario A claude codex claude-ask codex-ask
    matrix_scenario B codex-ask claude-ask codex claude
    matrix_scenario C claude codex claude-ask codex-ask claude codex claude-ask codex-ask
}

scenario_main() {
    [[ $(id -un) == installer ]] || { echo "Scenario must run as installer" >&2; exit 2; }
    work="$(mktemp -d "$HOME/clean-install.XXXXXX")"
    trap 'rm -rf "$work"' EXIT
    failures=0
    printf '%-7s %s\n' RESULT CHECK
    run_bridge claude /src/claude bridge.env clean-claude
    run_bridge codex /src/codex .env clean-codex
    run_worker claude-ask claude
    run_worker codex-ask codex
    run_matrix
    printf 'Failures: %s\n' "$failures"
    [[ $failures -eq 0 ]]
}

case "${1:-}" in
    container) container_main ;;
    scenario) scenario_main ;;
    *) host_main "$@" ;;
esac
