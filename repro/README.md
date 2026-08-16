# Nested Hyprland crash reproducers

Run from an existing Wayland session. The parent compositor is never
signalled.

```
repro/hyprland-repro.sh --smoke
repro/hyprland-repro.sh --shutdown
repro/hyprland-repro.py --map-window
```

`--shutdown` is the saved SIGTERM teardown case from zuffie-nixos
`scripts/hy3-shutdown-repro.sh`, reduced to dwindle-only. Physical DRM
is denied. Before the teardown guard it dumps SIGSEGV in
`CDwindleAlgorithm::removeTarget` → `setPositionGlobal`. After the
guard it should stop without a core.

`--map-window` maps one client with no keys held. Under ASan/UBSan,
before the empty-key guard this hits `CSeatManager::setKeyboardFocus`
(`SeatManager.cpp:157`): `memcpy` of an empty pressed-key array. After
the guard it should survive. Run it against a virtio/cage session; a
nested DRM child is the wrong path.
