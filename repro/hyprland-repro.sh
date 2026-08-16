#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  repro/hyprland-repro.sh --smoke
  repro/hyprland-repro.sh --shutdown

Starts a nested Hyprland from this checkout. Physical DRM is denied.
The parent compositor is never signalled.

  --smoke      start dwindle, spawn two clients, exit cleanly
  --shutdown   SIGTERM after six clients

Exit 0 if the child stopped cleanly.
Exit 1 if --smoke crashed, or --shutdown dumped SIGSEGV.
EOF
}

mode=
case "${1:-}" in
  --smoke) mode=smoke ;;
  --shutdown) mode=shutdown ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac

: "${WAYLAND_DISPLAY:?Run this from an existing Wayland session}"
: "${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR is required}"

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
parent_instance=${HY3_PARENT_INSTANCE:-${HYPRLAND_INSTANCE_SIGNATURE:-}}
parent_wayland=$WAYLAND_DISPLAY
timestamp=$(date +%Y%m%d-%H%M%S)
artifact_dir=${HYPRLAND_REPRO_ARTIFACT_DIR:-/tmp/hyprland-repro-$timestamp}
unit="hyprland-repro-$$"
config="$artifact_dir/hyprland.conf"
child_instance=
child_pid=
child_socket=
client_pids=()

mkdir -p "$artifact_dir"

HYPRLAND_BIN=${HYPRLAND_BIN:-$(command -v Hyprland)}
ALACRITTY=$(command -v alacritty)

if [[ ! -x "$HYPRLAND_BIN" || ! -x "$ALACRITTY" ]]; then
  printf 'Missing Hyprland or alacritty.\n' >&2
  exit 1
fi

printf 'Hyprland: %s\ncheckout: %s\n' "$HYPRLAND_BIN" "$here" | tee "$artifact_dir/version-host.txt"

child_alive() {
  [[ -n "$child_instance" ]] && hyprctl -i "$child_instance" version >/dev/null 2>&1
}

# Invoked by cleanup and the EXIT trap.
# shellcheck disable=SC2329
parent_alive() {
  [[ -z "$parent_instance" ]] || hyprctl -i "$parent_instance" version >/dev/null 2>&1
}

restore_parent_systemd_env() {
  [[ -n "$parent_instance" ]] && systemctl --user set-environment "HYPRLAND_INSTANCE_SIGNATURE=$parent_instance" >/dev/null 2>&1 || true
  [[ -n "$parent_wayland" ]] && systemctl --user set-environment "WAYLAND_DISPLAY=$parent_wayland" >/dev/null 2>&1 || true
}

capture_artifacts() {
  {
    printf 'unit=%s\n' "$unit"
    systemctl --user show "$unit.service" \
      -p ActiveState -p SubState -p Result -p ExecMainCode -p ExecMainStatus || true
  } >"$artifact_dir/unit-status.txt" 2>&1
  journalctl --user -u "$unit.service" --no-pager >"$artifact_dir/journal.txt" 2>&1 || true
  if [[ -n "$child_pid" ]]; then
    coredumpctl info "$child_pid" >"$artifact_dir/coredump.txt" 2>&1 || true
  fi
}

# Invoked by the EXIT trap.
# shellcheck disable=SC2329
cleanup() {
  if [[ -n "$child_instance" ]]; then
    hyprctl -i "$child_instance" dispatch exit 0 >/dev/null 2>&1 || true
  fi
  systemctl --user stop --no-block "$unit.service" >/dev/null 2>&1 || true
  sleep 0.2
  systemctl --user kill --kill-whom=all --signal=SIGKILL "$unit.service" >/dev/null 2>&1 || true
  if ((${#client_pids[@]})); then
    kill "${client_pids[@]}" >/dev/null 2>&1 || true
  fi
  capture_artifacts
  restore_parent_systemd_env
  if ! parent_alive; then
    printf 'WARNING: parent Hyprland is gone.\n' >&2
  fi
}
trap cleanup EXIT

cat >"$config" <<'EOF'
monitor = , 800x600@60, auto, 1

general {
    layout = dwindle
}

animations {
    enabled = false
}

misc {
    disable_hyprland_logo = true
    disable_splash_rendering = true
    vfr = false
}

debug {
    disable_logs = false
}

input {
    follow_mouse = 1
}
EOF

printf 'Starting nested Hyprland with physical DRM devices denied...\n'
systemd-run --user --unit="$unit" \
  -p DevicePolicy=closed \
  -p "DeviceAllow=/dev/dri/renderD128 rw" \
  --setenv="WAYLAND_DISPLAY=$WAYLAND_DISPLAY" \
  --setenv="XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR" \
  --setenv="AQ_DRM_DEVICES=${AQ_DRM_DEVICES:-/dev/null}" \
  --setenv=HYPRLAND_INSTANCE_SIGNATURE= \
  "$HYPRLAND_BIN" --config "$config" >/dev/null

for _ in $(seq 1 100); do
  child_pid=$(systemctl --user show "$unit.service" -p MainPID --value 2>/dev/null || true)
  if [[ $child_pid =~ ^[1-9][0-9]*$ ]]; then
    child_instance=$(
      hyprctl instances -j | jq -r --argjson pid "$child_pid" '
        .[] | select(.pid == $pid or (.pid | tostring) == ($pid | tostring)) | .instance
      '
    )
    [[ -n "$child_instance" ]] && break
  fi
  sleep 0.1
done

if [[ -z "$child_instance" ]]; then
  printf 'Nested Hyprland did not start.\n' >&2
  exit 1
fi

hyprctl -i "$child_instance" monitors -j >"$artifact_dir/monitors.json"
hyprctl -i "$child_instance" version >"$artifact_dir/version.txt"

if ! jq -e 'length > 0 and all(.[]; .name | startswith("WAYLAND-") or startswith("HEADLESS-"))' "$artifact_dir/monitors.json" >/dev/null; then
  printf 'Refusing to continue: child has a non-virtual output.\n' >&2
  jq . "$artifact_dir/monitors.json" >&2 || true
  exit 1
fi

child_socket=$(hyprctl instances -j | jq -r --arg instance "$child_instance" '.[] | select(.instance == $instance) | .wl_socket')
restore_parent_systemd_env
printf 'Child instance %s pid %s socket %s\n' "$child_instance" "$child_pid" "$child_socket"

spawn_n() {
  local n=$1
  local i
  for ((i = 1; i <= n; i++)); do
    WAYLAND_DISPLAY="$child_socket" \
      HYPRLAND_INSTANCE_SIGNATURE="$child_instance" \
      "$ALACRITTY" --class "hyprland-repro-$i" -e sleep 600 &
    client_pids+=("$!")
  done
  local count=0
  for _ in $(seq 1 50); do
    count=$(hyprctl -i "$child_instance" clients -j 2>/dev/null | jq 'length' || printf 0)
    ((count >= n)) && return 0
    sleep 0.1
  done
  return 1
}

if [[ $mode == smoke ]]; then
  spawn_n 2 || {
    printf 'Failed to open two clients.\n' >&2
    exit 1
  }
  if child_alive; then
    printf 'Smoke passed.\n'
    exit 0
  fi
  printf 'Smoke failed: child died.\n' >&2
  exit 1
fi

spawn_n 6 || {
  printf 'Failed to open six clients.\n' >&2
  exit 1
}
hyprctl -i "$child_instance" clients -j >"$artifact_dir/clients-before-sigterm.json"
printf 'Sending SIGTERM to nested Hyprland PID %s...\n' "$child_pid"
kill -TERM "$child_pid"
for _ in $(seq 1 100); do
  systemctl --user is-active --quiet "$unit.service" || break
  sleep 0.1
done
capture_artifacts
if rg -q 'Signal: 11 \(SEGV\)|status=11/SEGV' "$artifact_dir/coredump.txt" "$artifact_dir/journal.txt"; then
  printf 'Reproduced: nested Hyprland dumped SIGSEGV after SIGTERM.\n' >&2
  exit 1
fi
printf 'Shutdown survived without SIGSEGV.\n'
exit 0
