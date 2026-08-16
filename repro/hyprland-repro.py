#!/usr/bin/env python3

from __future__ import annotations

import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path

CONFIG = """\
monitor = , 800x600@60, auto, 1
general { layout = dwindle }
animations { enabled = false }
misc { disable_hyprland_logo = true; disable_splash_rendering = true; vfr = false }
debug { disable_logs = false }
input { follow_mouse = 1 }
"""

HIT_MARKERS = (
    "SeatManager.cpp:157",
    "null pointer passed as argument 2",
)


def require_bin(name: str) -> str:
    path = shutil.which(name)
    if not path:
        sys.exit(f"missing {name}")
    return path


def run(args: list[str], **kwargs) -> subprocess.CompletedProcess[str]:
    return subprocess.run(args, text=True, capture_output=True, **kwargs)


def hyprctl_json(hyprctl: str, extra: list[str], instance: str | None = None) -> object | None:
    cmd = [hyprctl]
    if instance:
        cmd.extend(["-i", instance])
    cmd.extend(extra)
    env = os.environ.copy()
    env.pop("HYPRLAND_INSTANCE_SIGNATURE", None)
    result = run(cmd, env=env)
    if result.returncode != 0 or not result.stdout.strip():
        return None
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError:
        return None


def instance_for_pid(hyprctl: str, pid: int) -> dict | None:
    instances = hyprctl_json(hyprctl, ["instances", "-j"])
    if not isinstance(instances, list):
        return None
    for item in instances:
        if int(item.get("pid", -1)) == pid:
            return item
    return None


def log_has_hit(path: Path) -> bool:
    if not path.exists():
        return False
    text = path.read_bytes().decode("utf-8", "replace")
    return any(marker in text for marker in HIT_MARKERS)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Map one client with no keys held. Under ASan/UBSan this hits SeatManager.cpp:157."
    )
    parser.add_argument("--map-window", action="store_true", required=True)
    return parser.parse_args()


def main() -> int:
    parse_args()
    wayland = os.environ.get("WAYLAND_DISPLAY")
    runtime = os.environ.get("XDG_RUNTIME_DIR")
    if not wayland or not runtime:
        sys.exit("Run this from an existing Wayland session")

    hyprland = os.environ.get("HYPRLAND_BIN") or require_bin("Hyprland")
    hyprctl = require_bin("hyprctl")
    alacritty = require_bin("alacritty")

    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    artifact = Path(os.environ.get("HYPRLAND_REPRO_ARTIFACT_DIR", f"/tmp/hyprland-repro-{stamp}"))
    artifact.mkdir(parents=True, exist_ok=True)
    config = artifact / "hyprland.conf"
    child_log = artifact / "child.log"
    config.write_text(CONFIG)
    (artifact / "version-host.txt").write_text(f"Hyprland: {hyprland}\n")

    child_env = os.environ.copy()
    child_env["HYPRLAND_INSTANCE_SIGNATURE"] = ""
    child_env["ASAN_OPTIONS"] = os.environ.get(
        "ASAN_OPTIONS", "abort_on_error=0:halt_on_error=0:detect_leaks=0"
    )
    child_env["UBSAN_OPTIONS"] = os.environ.get(
        "UBSAN_OPTIONS", "print_stacktrace=1:halt_on_error=0"
    )

    log_fh = child_log.open("w")
    child = subprocess.Popen(
        [hyprland, "--config", str(config)],
        env=child_env,
        stdout=log_fh,
        stderr=subprocess.STDOUT,
        start_new_session=True,
    )
    clients: list[subprocess.Popen] = []

    def cleanup() -> None:
        for proc in clients:
            if proc.poll() is None:
                proc.kill()
        if child.poll() is None:
            child.send_signal(signal.SIGTERM)
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait(timeout=2)
        log_fh.close()

    try:
        info = None
        for _ in range(150):
            info = instance_for_pid(hyprctl, child.pid)
            if info:
                break
            if child.poll() is not None:
                break
            time.sleep(0.1)
        if not info:
            print("Hyprland did not start.", file=sys.stderr)
            print(child_log.read_text(errors="replace")[-2000:], file=sys.stderr)
            return 1

        instance = info["instance"]
        socket = info["wl_socket"]
        (artifact / "version.txt").write_text(
            run([hyprctl, "-i", instance, "version"]).stdout
        )
        print(f"Instance {instance} pid {child.pid} socket {socket}")

        client_env = os.environ.copy()
        client_env["WAYLAND_DISPLAY"] = socket
        client_env["HYPRLAND_INSTANCE_SIGNATURE"] = instance
        clients.append(
            subprocess.Popen(
                [alacritty, "--class", "hyprland-repro-1", "-e", "sleep", "600"],
                env=client_env,
                start_new_session=True,
            )
        )
        for _ in range(200):
            if log_has_hit(child_log):
                print("Reproduced: SeatManager empty-key memcpy (SeatManager.cpp:157).", file=sys.stderr)
                return 1
            if child.poll() is not None:
                break
            time.sleep(0.1)
        (artifact / "monitors.json").write_text(
            json.dumps(hyprctl_json(hyprctl, ["monitors", "-j"], instance), indent=2)
        )

        if log_has_hit(child_log):
            print("Reproduced: SeatManager empty-key memcpy (SeatManager.cpp:157).", file=sys.stderr)
            return 1
        if child.poll() is not None:
            print("Hyprland died without the SeatManager empty-key diagnostic.", file=sys.stderr)
            return 1
        print("Map-window survived without the SeatManager empty-key diagnostic.")
        return 0
    finally:
        cleanup()


if __name__ == "__main__":
    sys.exit(main())
