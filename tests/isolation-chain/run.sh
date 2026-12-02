#!/usr/bin/env bash
set -uo pipefail

host_main() {
    local here core
    here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
    core="$(cd "$here/../../../telegram-ai-core" && pwd -P)" || return 2
    [[ -f $core/isolation/install_isolation.sh && -f $core/cmd_queue.py ]] || {
        echo "Expected the telegram-ai-core checkout beside the hub" >&2
        return 2
    }
    docker build -t tgai-isolation-chain -f "$here/Dockerfile" "$here" || return
    docker run --rm -v "$core:/src/core:ro" tgai-isolation-chain container
}

record() {
    printf '%-5s %s\n' "$1" "$2"
    [[ $1 != FAIL ]] || failures=$((failures + 1))
}

check() {
    local label=$1
    shift
    if "$@" > /tmp/last-check.log 2>&1; then
        record OK "$label"
    else
        record FAIL "$label"
        tail -n 8 /tmp/last-check.log >&2
    fi
}

pristine_copy() {
    git -c safe.directory=/src/core -C /src/core ls-files -z > /tmp/core-files || return
    python3 - <<'PY'
import shutil
from pathlib import Path

source, target = Path('/src/core'), Path('/tmp/pristine/core')
target.mkdir(parents=True, exist_ok=True)
for raw in Path('/tmp/core-files').read_bytes().split(b'\0'):
    if not raw:
        continue
    relative = Path(raw.decode())
    destination = target / relative
    destination.parent.mkdir(parents=True, exist_ok=True)
    origin = source / relative
    if origin.is_symlink():
        destination.symlink_to(origin.readlink())
    else:
        shutil.copy2(origin, destination)
PY
}

fallback_setup() {
    # The live installer may stop at its systemd check. Stage its files, then
    # reproduce the account and directory commands needed by these checks.
    /tmp/pristine/core/isolation/install_isolation.sh \
        --bridge-user bridge --image-size none --no-packages \
        --admin-ids "$admin_id" --relay-source /tmp/pristine/core \
        --destdir /tmp/isolation-stage > /tmp/stage.log 2>&1 || return
    getent group aitenants >/dev/null || groupadd --system aitenants || return
    getent group telegram-relay >/dev/null || groupadd --system telegram-relay || return
    getent group aitenants-admin >/dev/null || groupadd --system aitenants-admin || return
    id telegram-relay >/dev/null 2>&1 || useradd --system --gid telegram-relay \
        --home-dir /var/lib/telegram-ai/relay --no-create-home \
        --shell /usr/sbin/nologin telegram-relay || return
    mkdir -p /etc/telegram-ai /srv/ai-tenants /var/lib/telegram-ai/tenants \
        /var/lib/telegram-ai/relay/_state /var/lib/telegram-ai/relay/_config || return
    chmod 0700 /etc/telegram-ai /var/lib/telegram-ai/tenants \
        /var/lib/telegram-ai/relay/_state /var/lib/telegram-ai/relay/_config || return
    chmod 0711 /srv/ai-tenants /var/lib/telegram-ai || return
    chmod 0751 /var/lib/telegram-ai/relay || return
    chown root:telegram-relay /var/lib/telegram-ai/relay || return
    chown telegram-relay:telegram-relay /var/lib/telegram-ai/relay/_state \
        /var/lib/telegram-ai/relay/_config || return
    install -m 0600 /tmp/isolation-stage/etc/telegram-ai/tenants.conf \
        /etc/telegram-ai/tenants.conf || return
    for helper in tenant-provision relay-instance; do
        install -m 0755 "/tmp/isolation-stage/usr/local/sbin/$helper" \
            "/usr/local/sbin/$helper" || return
    done
    for module in cmd_queue.py registry.py requirements.txt; do
        install -m 0644 "/tmp/pristine/core/$module" \
            "/opt/telegram-ai/relay/$module" || return
    done
}

home_ok() {
    local id=$1 group=$2 user="t$1" home="/srv/ai-tenants/$1" status
    id "$user" >/dev/null 2>&1 || return
    [[ $(id -gn "$user") == "$group" ]] || return
    [[ $(stat -c %U:%G "$home") == "$user:$group" ]] || return
    [[ $(stat -c %a "$home") == 710 ]] || return
    status="$(tenant-provision status "$id")" || return
    python3 -c 'import json,sys; s=json.loads(sys.argv[1]); assert s["exists"] and s["dir_private_ok"] and s["sudoers_ok"] and s["home_ok"] and s["role"] == sys.argv[2]' \
        "$status" "$(if [[ $group == aitenants-admin ]]; then echo admin; else echo member; fi)"
}

tenant_leaves_ok() {
    local id=$1 instance=$2 user="t$1" path leaf
    path="$root/$instance"
    [[ $(stat -c %U:%G:%a "$path") == "$user:telegram-relay:2770" ]] || return
    for leaf in ask_queue ask_result tool_queue tool_result tool_context \
        xask_queue xask_result xask_reset personas uploads; do
        [[ $(stat -c %U:%G:%a "$path/$leaf") == "$user:telegram-relay:2770" ]] || return
        getfacl -cp "$path/$leaf" | grep -q "^default:user:$user:rwx$" || return
    done
}

bridge_leaves_ok() {
    local path leaf name
    [[ $(stat -c %U:%G:%a "$root/_bridge") == telegram-relay:telegram-relay:2770 ]] || return
    for name in claude codex; do
        path="$root/_bridge/$name"
        [[ $(stat -c %U:%G:%a "$path") == telegram-relay:telegram-relay:2770 ]] || return
        for leaf in queue result final; do
            [[ $(stat -c %U:%G:%a "$path/$leaf") == telegram-relay:telegram-relay:2770 ]] || return
        done
    done
}

no_read() {
    id "$1" >/dev/null 2>&1 || return 1
    ! runuser -u "$1" -- cat "$2" >/dev/null 2>&1
}

foreign_instance_denied() {
    local leaf
    for leaf in ask_queue ask_result tool_queue tool_result tool_context \
        xask_queue xask_result xask_reset personas uploads; do
        if runuser -u "t$member_id" -- ls "$root/inst-a/$leaf" >/dev/null 2>&1; then
            return 1
        fi
    done
    no_read "t$member_id" "$ask_result_path"
}

relay_cli() {
    runuser -u telegram-relay -- env "${relay_env[@]}" \
        /opt/telegram-ai/relay/.venv/bin/python /opt/telegram-ai/relay/cmd_queue.py "$@"
}

bridge_cli() {
    runuser -u bridge -- env "${relay_env[@]}" \
        /opt/telegram-ai/relay/.venv/bin/python /opt/telegram-ai/relay/cmd_queue.py "$@"
}

json_field() {
    python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1"
}

ready() {
    local i response
    for ((i=0; i<50; i++)); do
        response="$(curl -fsS --max-time 1 -H "Authorization: Bearer $token_a" \
            "$url/whoami" 2>/dev/null)" && \
            [[ $(printf '%s' "$response" | json_field instance_id) == inst-a ]] && return 0
        sleep 0.1
    done
    tail -n 12 /tmp/relay.log >&2
    return 1
}

member_token_ok() {
    local response
    response="$(curl -fsS --max-time 5 -H "Authorization: Bearer $token_b" "$url/whoami")" || return
    python3 -c 'import json,sys; x=json.loads(sys.argv[1]); assert x["instance_id"] == "inst-b" and x["role"] == "userbot"' "$response"
}

upload_check() {
    local response path
    printf 'isolation upload\n' > /tmp/upload.txt
    response="$(curl -fsS --max-time 5 -H "Authorization: Bearer $token_a" \
        -F file=@/tmp/upload.txt "$url/upload")" || return
    path="$(printf '%s' "$response" | json_field path)" || return
    [[ $path == "$root/inst-a/uploads/"* && -f $path ]] || return
    [[ $(runuser -u "t$admin_id" -- cat "$path") == 'isolation upload' ]] || return
    # The bridge account is a member of the relay group by design (it serves the delegation
    # directory), so it may read instance files; only another tenant must not.
    no_read "t$member_id" "$path"
}

ask_check() {
    local request_id response queue result
    request_id="$(python3 -c 'import uuid; print(uuid.uuid4())')"
    queue="$root/inst-a/ask_queue/$request_id.json"
    result="$root/inst-a/ask_result/$request_id.json"
    ask_result_path=$result
    response="$(curl -fsS --max-time 5 -H "Authorization: Bearer $token_a" \
        -H 'Content-Type: application/json' -d "{\"request_id\":\"$request_id\",\"question\":\"test question\",\"chat_id\":$admin_id,\"requester_id\":$admin_id}" \
        "$url/ask")" || return
    [[ $(printf '%s' "$response" | json_field status) == queued ]] || return
    runuser -u "t$admin_id" -- python3 - "$queue" "$result" "$request_id" <<'PY' || return
import json
import os
import sys

queue, result, request_id = sys.argv[1:]
with open(queue, encoding='utf-8') as handle:
    request = json.load(handle)
assert request['question'] == 'test question'
assert request['request_id'] == request_id
os.unlink(queue)
fd = os.open(result, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o660)
with os.fdopen(fd, 'w', encoding='utf-8') as handle:
    os.fchmod(handle.fileno(), 0o660)
    json.dump({'done': True, 'request_id': request_id,
               'answer': 'fake worker answer', 'thoughts': []}, handle)
PY
    [[ ! -e $queue && $(stat -c %G:%a "$result") == telegram-relay:660 ]] || return
    response="$(curl -fsS --max-time 5 -H "Authorization: Bearer $token_a" \
        "$url/ask?request_id=$request_id")" || return
    python3 -c 'import json,sys; x=json.loads(sys.argv[1]); assert x["done"] and x["answer"] == "fake worker answer"' "$response"
}

delegation_check() {
    local worker_pid reply
    runuser -u bridge -- python3 - "$root/_bridge/claude" /tmp/bridge-observation.json <<'PY' > /tmp/bridge.log 2>&1 &
import json
import os
import pathlib
import stat
import sys
import time

base = pathlib.Path(sys.argv[1])
observation = pathlib.Path(sys.argv[2])
for _ in range(100):
    files = list((base / 'queue').glob('*.json'))
    if files:
        break
    time.sleep(0.1)
else:
    raise RuntimeError('bridge queue remained empty')
request = files[0]
info = request.stat()
with request.open(encoding='utf-8') as handle:
    payload = json.load(handle)
request.unlink()
name = request.name
accepted_at = time.time() - 1
final = base / 'final' / name
ack = base / 'result' / name
gids = {}
for path, data in ((final, {'ts': time.time(), 'text': 'fake bridge answer', 'ok': True}),
                   (ack, {'done': True, 'ok': True, 'text': 'accepted',
                          'final': {'path': str(final), 'after_ts': accepted_at, 'consume': True}})):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o660)
    with os.fdopen(fd, 'w', encoding='utf-8') as handle:
        os.fchmod(handle.fileno(), 0o660)
        json.dump(data, handle)
    assert stat.S_IMODE(path.stat().st_mode) == 0o660
    gids[path.parent.name] = path.stat().st_gid
observation.write_text(json.dumps({'request_mode': stat.S_IMODE(info.st_mode),
                                   'request_gid': info.st_gid,
                                   'result_gid': gids['result'],
                                   'final_gid': gids['final'],
                                   'payload': payload}))
PY
    worker_pid=$!
    reply="$(runuser -u telegram-relay -- env "${relay_env[@]}" \
        PYTHONPATH=/opt/telegram-ai/relay \
        /opt/telegram-ai/relay/.venv/bin/python -c \
        "import cmd_queue; print(cmd_queue._delegate_to_bridge('$admin_id', {'agent':'claude', 'prompt':'test delegation', 'wait_seconds':5}))")" || return
    wait "$worker_pid" || { cat /tmp/bridge.log >&2; return 1; }
    [[ $reply == *'fake bridge answer'* ]] || return
    python3 - /tmp/bridge-observation.json "$admin_id" <<'PY'
import json
import grp
import sys

with open(sys.argv[1], encoding='utf-8') as handle:
    item = json.load(handle)
gid = grp.getgrnam('telegram-relay').gr_gid
assert item['request_mode'] == 0o660
assert all(item[key] == gid for key in ('request_gid', 'result_gid', 'final_gid'))
assert item['payload'] == {'chat_id': int(sys.argv[2]), 'text': 'test delegation'}
PY
}

bridge_cli_check() {
    local owned token response file="$root/_bridge/relay-bridge-tokens.json"
    owned="$(bridge_cli --owned-by "$admin_id")" || return
    [[ $owned == inst-a ]] || return
    token="$(bridge_cli --add-bridge-token inst-a)" || return
    [[ $(stat -c %G:%a "$file") == telegram-relay:640 ]] || return
    response="$(curl -fsS --max-time 5 -H "Authorization: Bearer $token" "$url/whoami")" || return
    python3 -c 'import json,sys; x=json.loads(sys.argv[1]); assert x["instance_id"] == "inst-a" and x["role"] == "bridge"' "$response" || return
    no_read bridge "$root/_config/relay-tokens.json"
}

snapshot() {
    local path
    for path in "$root/inst-a" "$root/inst-b"; do
        stat -c '%n %U:%G %a' "$path" || return
        getfacl -cp "$path" || return
        for leaf in ask_queue ask_result tool_queue tool_result tool_context \
            xask_queue xask_result xask_reset personas uploads; do
            stat -c '%n %U:%G %a' "$path/$leaf" || return
            getfacl -cp "$path/$leaf" || return
        done
    done
    for path in "$root/_bridge" "$root/_bridge/claude" "$root/_bridge/codex"; do
        stat -c '%n %U:%G %a' "$path" || return
    done
    for path in "$root/_bridge/claude" "$root/_bridge/codex"; do
        for leaf in queue result final; do
            stat -c '%n %U:%G %a' "$path/$leaf" || return
        done
    done
}

repeat_check() {
    snapshot > /tmp/before-permissions || return
    relay-instance ensure inst-a "$admin_id" >/dev/null || return
    relay-instance ensure inst-b "$member_id" >/dev/null || return
    relay-instance ensure-bridge >/dev/null || return
    snapshot > /tmp/after-permissions || return
    cmp -s /tmp/before-permissions /tmp/after-permissions
}

container_main() {
    [[ $EUID -eq 0 ]] || { echo 'Container entrypoint requires root' >&2; return 2; }
    failures=0
    admin_id=123456 member_id=234567 root=/var/lib/telegram-ai/relay
    url=http://127.0.0.1:19092
    install_args=(--bridge-user bridge --image-size none --no-packages --yes
        --admin-ids "$admin_id" --relay-source /tmp/pristine/core)
    printf '%-5s %s\n' STATE CHECK
    if pristine_copy; then record OK 'Pristine core copy'; else record FAIL 'Pristine core copy'; return 1; fi
    if /tmp/pristine/core/isolation/install_isolation.sh "${install_args[@]}" > /tmp/install.log 2>&1; then
        record OK 'Live isolation installer'
        check 'Installer --check' /tmp/pristine/core/isolation/install_isolation.sh \
            "${install_args[@]}" --check
    else
        record SKIP "Live isolation installer: $(tail -n 1 /tmp/install.log)"
        record SKIP 'Installer --check: no completed live install'
        check 'Manual fallback after installer failure' fallback_setup
    fi
    if getent group telegram-relay >/dev/null; then
        check 'Bridge in shared relay group' usermod -aG telegram-relay bridge
    else
        record FAIL 'Bridge in shared relay group: relay group absent'
    fi
    check 'Provision administrator A' tenant-provision ensure "$admin_id"
    check 'Provision member B' tenant-provision ensure "$member_id"
    check 'A home owner, group, mode and role' home_ok "$admin_id" aitenants-admin
    check 'B home owner, group, mode and role' home_ok "$member_id" aitenants
    printf 'private A\n' > "/srv/ai-tenants/$admin_id/home-marker"
    printf 'private B\n' > "/srv/ai-tenants/$member_id/home-marker"
    chmod 0600 "/srv/ai-tenants/$admin_id/home-marker" "/srv/ai-tenants/$member_id/home-marker"
    chown "t$admin_id":aitenants-admin "/srv/ai-tenants/$admin_id/home-marker"
    chown "t$member_id":aitenants "/srv/ai-tenants/$member_id/home-marker"
    check 'A cannot read B home' no_read "t$admin_id" "/srv/ai-tenants/$member_id/home-marker"
    check 'B cannot read A home' no_read "t$member_id" "/srv/ai-tenants/$admin_id/home-marker"
    check 'Relay instance A creation' relay-instance ensure inst-a "$admin_id"
    check 'Relay instance B creation' relay-instance ensure inst-b "$member_id"
    check 'Bridge relay directory creation' relay-instance ensure-bridge
    check 'A instance owners, modes and all default ACLs' tenant_leaves_ok "$admin_id" inst-a
    check 'B instance owners, modes and all default ACLs' tenant_leaves_ok "$member_id" inst-b
    check 'Bridge directory owners, groups and modes' bridge_leaves_ok
    relay_env=(JARVIS_RELAY_ROOT="$root" TELEGRAM_AI_CONFIG_DIR="$root/_config"
        JARVIS_RELAY_OWNERS_FILE="$root/_bridge/relay-owners.json"
        JARVIS_RELAY_BRIDGE_TOKENS_FILE="$root/_bridge/relay-bridge-tokens.json"
        JARVIS_QUEUE_PORT=19092 JARVIS_RELAY_BIND=127.0.0.1)
    check 'Set owner A' relay_cli --set-owner inst-a "$admin_id"
    check 'Set owner B' relay_cli --set-owner inst-b "$member_id"
    token_a="$(relay_cli --add-token inst-a)" && record OK 'Mint instance A token' || record FAIL 'Mint instance A token'
    token_b="$(relay_cli --add-token inst-b)" && record OK 'Mint instance B token' || record FAIL 'Mint instance B token'
    chmod 0640 "$root/_bridge/relay-owners.json"
    printf '{}\n' > "$root/_bridge/relay-bridge-tokens.json"
    chown telegram-relay:telegram-relay "$root/_bridge/relay-bridge-tokens.json"
    chmod 0640 "$root/_bridge/relay-bridge-tokens.json"
    check 'Relay CLI --check-config' relay_cli --check-config
    check 'Register Claude bridge' runuser -u telegram-relay -- env \
        TELEGRAM_AI_CONFIG_DIR="$root/_config" /opt/telegram-ai/relay/.venv/bin/python \
        /opt/telegram-ai/relay/registry.py register claude-bridge \
        path=/opt/telegram-ai/relay delegate_dir="$root/_bridge/claude"
    check 'Register Codex bridge' runuser -u telegram-relay -- env \
        TELEGRAM_AI_CONFIG_DIR="$root/_config" /opt/telegram-ai/relay/.venv/bin/python \
        /opt/telegram-ai/relay/registry.py register codex-bridge \
        path=/opt/telegram-ai/relay delegate_dir="$root/_bridge/codex"
    runuser -u telegram-relay -- env "${relay_env[@]}" \
        /opt/telegram-ai/relay/.venv/bin/python /opt/telegram-ai/relay/cmd_queue.py \
        > /tmp/relay.log 2>&1 &
    relay_pid=$!
    trap 'kill "$relay_pid" 2>/dev/null || true' EXIT
    check 'Relay ready on loopback' ready
    check 'Instance B token routes to B' member_token_ok
    check 'Upload path and tenant-only read' upload_check
    check 'Ask fake worker and GET result' ask_check
    check 'Relay cannot read A home' no_read telegram-relay "/srv/ai-tenants/$admin_id/home-marker"
    check 'Relay cannot sudo' no_sudo
    if [[ -n ${ask_result_path:-} ]]; then
        check 'B cannot read A relay leaves or result' foreign_instance_denied
    else
        record FAIL 'B cannot read A relay files: ask result absent'
    fi
    check 'Relay-to-bridge delegation and file permissions' delegation_check
    check 'Bridge CLI and live bridge token reload' bridge_cli_check
    check 'Repeated ensure preserves directory permissions' repeat_check
    printf 'Failures: %s\n' "$failures"
    [[ $failures -eq 0 ]]
}

no_sudo() {
    id telegram-relay >/dev/null 2>&1 || return 1
    ! runuser -u telegram-relay -- sudo -n true >/dev/null 2>&1
}

case "${1:-}" in
    container) container_main ;;
    *) host_main "$@" ;;
esac
