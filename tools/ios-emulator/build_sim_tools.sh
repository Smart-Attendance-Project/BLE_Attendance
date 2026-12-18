#!/usr/bin/env bash
# Rebuilds arm64 iOS simulator tools (sim_ble_reader.sim, sim_cam_probe.sim,
# cam_safety_shim.dylib) from Linux without Xcode using x86Sim's no-SDK headers,
# LLD Darwin linker, and rcodesign.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
OUT_DIR="${1:-$SCRIPT_DIR}"
mkdir -p "$OUT_DIR"
CACHE_ROOT="${BLE_IOS_CACHE_DIR:-$HOME/.cache/ble-attendance-ios}"
X86SIM_DATA="${X86SIM_DATA:-$CACHE_ROOT/x86sim-runtime/data}"
NOSDK="${NOSDK:-$X86SIM_DATA/app/0.17.0/tools/dev/nosdk/headers}"
LLVM_ROOT="${LLVM_ROOT:-$CACHE_ROOT/isim-flutter-probe/llvm22/usr/lib64/llvm22}"
RCODESIGN="${RCODESIGN:-$X86SIM_DATA/app/0.17.0/bin/rcodesign}"
CLANG_BIN="${CLANG_BIN:-clang}"
IOS_TARGET="${IOS_TARGET:-arm64-apple-ios27.2-simulator}"
IOS_VER="${IOS_VER:-27.2.0}"

for path_check in "$NOSDK" "$LLVM_ROOT/bin/lld" "$RCODESIGN"; do
  if [[ ! -e "$path_check" ]]; then
    echo "Missing x86Sim toolchain component: $path_check" >&2
    exit 1
  fi
done

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

cat > "$WORKDIR/libSystem.tbd" <<'EOF'
--- !tapi-tbd
tbd-version:     4
targets:         [ arm64-ios-simulator ]
install-name:    '/usr/lib/libSystem.B.dylib'
...
EOF

cat > "$WORKDIR/libobjc.tbd" <<'EOF'
--- !tapi-tbd
tbd-version:     4
targets:         [ arm64-ios-simulator ]
install-name:    '/usr/lib/libobjc.A.dylib'
...
EOF

export LD_LIBRARY_PATH="$(dirname "$LLVM_ROOT"):$LLVM_ROOT/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

build_exe() {
  local src="$1"
  local out="$2"
  local obj="$WORKDIR/$(basename "$src" .c).o"
  "$CLANG_BIN" -target "$IOS_TARGET" -fblocks -O2 -c "$src" -o "$obj" -isysroot "$NOSDK"
  "$LLVM_ROOT/bin/lld" -flavor darwin -arch arm64 -platform_version ios-simulator "$IOS_VER" "$IOS_VER" \
    "$obj" "$WORKDIR/libSystem.tbd" "$WORKDIR/libobjc.tbd" -o "$out" -undefined dynamic_lookup
  "$RCODESIGN" sign "$out"
  chmod +x "$out"
}

build_dylib() {
  local src="$1"
  local out="$2"
  local obj="$WORKDIR/$(basename "$src" .c).o"
  "$CLANG_BIN" -target "$IOS_TARGET" -O2 -fPIC -c "$src" -o "$obj" -isysroot "$NOSDK"
  "$LLVM_ROOT/bin/lld" -flavor darwin -dylib -arch arm64 -platform_version ios-simulator "$IOS_VER" "$IOS_VER" \
    -install_name "@rpath/$(basename "$out")" \
    "$obj" "$WORKDIR/libSystem.tbd" "$WORKDIR/libobjc.tbd" -o "$out" -undefined dynamic_lookup
  "$RCODESIGN" sign "$out"
  chmod +x "$out"
}

build_exe "$SCRIPT_DIR/sim_ble_reader.c" "$OUT_DIR/sim_ble_reader.sim"
build_exe "$SCRIPT_DIR/sim_cam_probe.c" "$OUT_DIR/sim_cam_probe.sim"
build_dylib "$SCRIPT_DIR/cam_safety_shim.c" "$OUT_DIR/cam_safety_shim.dylib"

echo "Built tools cleanly in $OUT_DIR"
