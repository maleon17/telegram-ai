#!/usr/bin/env python3
"""Inspect artifacts after each install in the clean-install matrix."""

import hashlib
import json
import re
import shlex
import sys
from pathlib import Path


REGISTRY_NAMES = {
    "claude": "claude-bridge",
    "codex": "codex-bridge",
    "claude-ask": "claude-ask",
    "codex-ask": "codex-ask",
}
ENV_NAMES = {
    "claude": "bridge.env",
    "codex": ".env",
    "claude-ask": "jarvis.env",
    "codex-ask": "jarvis.env",
}
MARKER = "UNRELATED_KEY=keep-me"
FOREIGN = {"path": "/foreign-test/unchanged", "note": "keep-me"}


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


def digest(path):
    require(path.is_file(), f"missing file: {path}")
    return hashlib.sha256(path.read_bytes()).hexdigest()


def private_env(path, add_marker=False):
    require(path.is_file(), f"missing environment file: {path}")
    if add_marker and MARKER not in path.read_text(encoding="utf-8").splitlines():
        with path.open("a", encoding="utf-8") as handle:
            handle.write(MARKER + "\n")
    require(path.stat().st_mode & 0o777 == 0o600, f"wrong mode for {path}: expected 600")
    require(path.read_text(encoding="utf-8").splitlines().count(MARKER) == 1,
            f"unrelated key changed in {path}")
    return digest(path)


def seed(base):
    config = base / "home/.config/telegram-ai"
    marker = config / "foreign-dir/marker"
    marker.parent.mkdir(parents=True)
    marker.write_text("untouched\n", encoding="utf-8")
    (config / "registry.json").write_text(
        json.dumps({"version": 1, "components": {"foreign-test": FOREIGN}}) + "\n",
        encoding="utf-8",
    )


def check_calls(scenario, name, previous_count):
    calls = Path("/tmp/systemctl.log").read_text(encoding="utf-8").splitlines()
    require(len(calls) >= previous_count, "systemctl log was truncated during scenario")
    own = f"matrix-{scenario}-{name}.service"
    relay = f"matrix-{scenario}-relay.service"
    allowed = {own, relay} if name.endswith("-ask") else {own}
    for line in calls[previous_count:]:
        args = shlex.split(line)
        if not args:
            continue
        operation = args[0]
        units = [arg for arg in args[1:] if arg.endswith(".service")]
        if operation in {"stop", "disable", "mask"}:
            require(units and all(unit == own for unit in units),
                    f"systemctl {operation} touched another unit: {line}")
        if operation == "restart":
            require(units == [own] and name in {"claude", "codex"},
                    f"systemctl restart touched another/shared unit: {line}")
        for unit in units:
            require(unit in allowed, f"systemctl addressed an absent/foreign unit: {line}")
    return len(calls)


def verify(base, scenario, name, phase, setup_log):
    state_file = base / ".matrix-snapshot.json"
    state = read_json(state_file) if state_file.exists() else {"installed": {}, "calls": 0}
    installed = state["installed"]
    require(name not in installed or phase == "repeat", f"unexpected second initial install: {name}")
    require(name in installed or phase == "initial", f"unexpected repeat before initial install: {name}")
    names = set(installed) | {name}
    config = base / "home/.config/telegram-ai"
    registry = read_json(config / "registry.json")
    components = registry["components"]
    expected = {REGISTRY_NAMES[product] for product in names}
    if any(product.endswith("-ask") for product in names):
        expected.update({"core", "relay"})
    if not scenario.startswith("solo-"):
        expected.add("foreign-test")
        require(components.get("foreign-test") == FOREIGN, "foreign registry entry changed")
        marker = config / "foreign-dir/marker"
        require(marker.read_text(encoding="utf-8") == "untouched\n", "foreign directory changed")
    require(set(components) == expected,
            f"registry keys: got {sorted(components)}, expected {sorted(expected)}")

    if "core" in expected:
        core = base / "core"
        require(components["core"]["path"] == str(core), "core registry path changed")
        require(components["relay"]["path"] == str(core), "relay registry path changed")
        require(components["relay"]["unit"] == f"matrix-{scenario}-relay.service",
                "relay unit changed")
        require(components["relay"]["config_dir"] == str(config), "relay config path changed")
        core_id = [core.stat().st_dev, core.stat().st_ino]
        venv = core / ".venv"
        require(venv.is_dir(), "core virtualenv missing")
        venv_id = [venv.stat().st_dev, venv.stat().st_ino]
        require(state.get("core_id", core_id) == core_id, "core checkout was recreated")
        require(state.get("venv_id", venv_id) == venv_id, "core virtualenv was recreated")
        state["core_id"], state["venv_id"] = core_id, venv_id
        relay_unit = Path("/etc/systemd/system") / f"matrix-{scenario}-relay.service"
        relay_hash = digest(relay_unit)
        require(state.get("relay_unit", relay_hash) == relay_hash, "relay unit was rewritten")
        state["relay_unit"] = relay_hash
        for key in ("core", "relay"):
            old = state.get(f"{key}_entry", {})
            require(all(components[key].get(field) == value for field, value in old.items()),
                    f"{key} registry entry changed")
            state[f"{key}_entry"] = components[key]
        require(not (base / "products/.telegram-ai-core").exists(), "second core checkout was cloned")
        require(not (base / "home/.telegram-ai-core").exists(), "second core checkout was cloned")

    if "core" in expected:
        hashes_file = config / "relay-tokens.json"
        require(hashes_file.stat().st_mode & 0o777 == 0o600,
                "relay-tokens.json mode changed")
        hashes = read_json(hashes_file)
    else:
        hashes = {}
    current_snapshots = {}
    for product in names:
        checkout = base / "products" / product
        key = REGISTRY_NAMES[product]
        entry = components[key]
        unit = f"matrix-{scenario}-{product}.service"
        require(entry.get("path") == str(checkout), f"{key} registry path changed")
        require(entry.get("unit") == unit, f"{key} registry unit changed")
        env_file = checkout / ENV_NAMES[product]
        env_hash = private_env(env_file, add_marker=product == name and product not in installed)
        unit_file = Path("/etc/systemd/system") / unit
        unit_hash = digest(unit_file)
        unit_text = unit_file.read_text(encoding="utf-8").splitlines()
        require(f"WorkingDirectory={checkout}" in unit_text,
                f"{product} unit points to another checkout")
        expected_env = (f"EnvironmentFile=-{env_file}" if product.endswith("-ask")
                        else f"EnvironmentFile={env_file}")
        require(expected_env in unit_text, f"{product} unit points to another env file")
        snapshot = {"entry": entry, "env": env_hash, "unit": unit_hash}
        if product.endswith("-ask"):
            instance = product.replace("-", "_")
            require(entry.get("instances") == instance, f"{key} instance changed")
            token_file = config / f"relay-token-{product.removesuffix('-ask')}.env"
            require(token_file.stat().st_mode & 0o777 == 0o600,
                    f"wrong mode for {token_file}")
            values = [line.removeprefix("JARVIS_RELAY_TOKENS_JSON=")
                      for line in token_file.read_text(encoding="utf-8").splitlines()
                      if line.startswith("JARVIS_RELAY_TOKENS_JSON=")]
            require(len(values) == 1, f"missing/duplicate token map in {token_file}")
            token_map = json.loads(values[0])
            require(list(token_map) == [instance], f"unexpected instance tokens in {token_file}")
            token = token_map[instance]
            token_hash = hashlib.sha256(token.encode()).hexdigest()
            require(hashes.get(token_hash) == instance, f"relay hash mismatch for {instance}")
            require(list(hashes.values()).count(instance) == 1,
                    f"second relay token issued for {instance}")
            snapshot.update(token_file=digest(token_file), token_hash=token_hash)
        current_snapshots[product] = snapshot
        if product in installed:
            old = installed[product]
            require(all(entry.get(field) == value for field, value in old["entry"].items()),
                    f"{key} registry entry changed: {old['entry']} -> {entry}")
            if product != name:
                require(old["env"] == env_hash, f"{product} environment changed by {name}")
                require(old["unit"] == unit_hash, f"{product} unit was rewritten by {name}")
            if product.endswith("-ask"):
                require(old["token_file"] == snapshot["token_file"] and
                        old["token_hash"] == token_hash,
                        f"{product} token changed")

    if scenario.startswith("solo-"):
        text = setup_log.read_text(encoding="utf-8")
        text += json.dumps(components)
        for product in names:
            text += (base / "products" / product / ENV_NAMES[product]).read_text(encoding="utf-8")
            text += (Path("/etc/systemd/system") /
                     f"matrix-{scenario}-{product}.service").read_text(encoding="utf-8")
        for other in set(REGISTRY_NAMES) - names:
            # Match whole path components: ".../claude" must not hit ".../claude-ask".
            require(not re.search(re.escape(str(base / "products" / other)) + r"(?![\w.-])", text),
                    f"standalone install referenced absent {other} checkout")

    state["calls"] = check_calls(scenario, name, state["calls"])
    state["installed"] = current_snapshots
    state.setdefault("steps", []).append({"product": name, "phase": phase})
    state_file.write_text(json.dumps(state, indent=2, sort_keys=True) + "\n", encoding="utf-8")


if __name__ == "__main__":
    try:
        command, base_arg, *rest = sys.argv[1:]
        base_path = Path(base_arg)
        if command == "seed":
            seed(base_path)
        elif command == "verify":
            scenario_arg, name_arg, phase_arg, log_arg = rest
            verify(base_path, scenario_arg, name_arg, phase_arg, Path(log_arg))
        else:
            raise ValueError(f"unknown command: {command}")
    except (AssertionError, KeyError, OSError, ValueError) as exc:
        print(f"matrix check failed: {exc}", file=sys.stderr)
        raise SystemExit(1)
