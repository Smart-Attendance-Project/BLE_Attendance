# iOS Emulator Tooling (`x86Sim` on Linux)

This directory contains the Linux-side tooling, simulator binaries, and unit tests used to run and test the unsigned iOS build of BLE Attendance on Linux with `x86Sim` before physical App Store / TestFlight device provisioning.

## Contents

- `ble_bridge.py` — Bidirectional BlueZ ↔ `x86Sim` CoreBluetooth bridge:
  - Spawns `sim_ble_reader.sim` inside the simulator to read `CBPeripheralManager` (`1f1c03a9...` student / `a76b0031...` teacher GATT services) and mirrors it over real host BlueZ GATT + LE advertisements.
  - Scans real Android/iOS beacons over BlueZ (`DuplicateData=True`), coalesces Teacher v3 `3|` chunks, and publishes virtual CoreBluetooth GATT peripherals under `<device>/data/x86sim-bluetooth/peripherals/`.
- `sim_ble_reader.c` / `sim_ble_reader.sim` — Native arm64 iOS simulator Mach-O binary talking to `com.apple.server.bluetooth.le.att.xpc`.
- `cam_safety_shim.c` / `sim_cam_probe.c` — Simulator camera diagnostics and optional `DYLD_INSERT_LIBRARIES` shim for prebuilt apps (the native fix is built directly into [CameraSafetyGuard.m](../../mobile/ble_attendance_mobile/ios/Runner/CameraSafetyGuard.m)).
- `build_sim_tools.sh` — Recompiles the `.sim` / `.dylib` binaries on Linux using `clang` + `lld` + `rcodesign`.
- `install_sim_app.sh` — Converts CI `iphoneos.tar.gz` via `x86sim devapp convert`, sets `FLTEnableWideGamut = False` for Linux Metal compatibility, ad-hoc signs it, installs it, grants camera permissions, and enables `/dev/video0`.
- `tests/test_ble_bridge.py` — Unit tests for beacon coalescing, UUID parity with Dart sources, BlueZ advertisement schemas, virtual peripheral JSON generation, and iOS safety guard wiring.

## Quick usage

```bash
# Install & launch from a CI iphoneos.tar.gz artifact
./tools/ios-emulator/install_sim_app.sh ~/Downloads/iphoneos.tar.gz --phone attendance-iphone

# Optional: switch camera between webcam and a static face photo
x86sim camera attendance-iphone webcam /dev/video0
# or:
x86sim camera attendance-iphone set /path/to/face.jpg

# Start bidirectional real BLE <-> simulator bridge (requires BlueZ + python3-dbus + PyGObject)
python3 tools/ios-emulator/ble_bridge.py --phone attendance-iphone

# Run unit tests
python3 -m unittest discover -s tools/ios-emulator/tests -v
```
