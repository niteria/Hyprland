# Nested Hyprland teardown reproducers

Run from an existing Wayland session. Physical DRM is denied; the parent
compositor is never signalled.

```
repro/hyprland-repro.sh --smoke
repro/hyprland-repro.sh --shutdown
```

`--shutdown` is the saved SIGTERM teardown case from zuffie-nixos
`scripts/hy3-shutdown-repro.sh`, reduced to dwindle-only. Before the
teardown guard it dumps SIGSEGV in
`CDwindleAlgorithm::removeTarget` → `setPositionGlobal`. After the
guard it should stop without a core.
