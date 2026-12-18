#!/usr/bin/env bash
# Converts a CI iphoneos.tar.gz arm64 device build into an x86Sim-runnable app,
# applies Linux Metal compatibility (FLTEnableWideGamut=False), ad-hoc signs it,
# and installs + optionally launches it on the target x86Sim simulator.
set -euo pipefail

PHONE="${PHONE:-attendance-iphone}"
X86SIM_BIN="${X86SIM_BIN:-$HOME/.cache/ble-attendance-ios/bin/x86sim}"
RCODESIGN="${RCODESIGN:-$HOME/.cache/ble-attendance-ios/x86sim-runtime/data/app/0.17.0/bin/rcodesign}"
LAUNCH_APP=1
WEBCAM_DEV="${WEBCAM_DEV:-/dev/video0}"

usage() {
  cat <<EOF
Usage: $(basename "$0") <iphoneos.tar.gz|Runner.app> [--phone NAME] [--no-launch] [--webcam /dev/video0|off]
EOF
}

INPUT=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --phone)
      PHONE="$2"
      shift 2
      ;;
    --no-launch)
      LAUNCH_APP=0
      shift
      ;;
    --webcam)
      WEBCAM_DEV="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      INPUT="$1"
      shift
      ;;
  esac
done

if [[ -z "$INPUT" || ! -e "$INPUT" ]]; then
  usage >&2
  exit 2
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

if [[ -d "$INPUT" ]]; then
  APP_SRC="$INPUT"
else
  mkdir -p "$WORK/unpacked"
  tar -xzf "$INPUT" -C "$WORK/unpacked"
  APP_SRC="$(find "$WORK/unpacked" -maxdepth 3 -name 'Runner.app' -type d | head -n 1)"
fi

if [[ -z "${APP_SRC:-}" || ! -d "$APP_SRC" ]]; then
  echo "Runner.app not found in $INPUT" >&2
  exit 1
fi

"$X86SIM_BIN" devapp convert "$APP_SRC" --work "$WORK/converted"
SIM_APP="$WORK/signed/Runner.app"
mkdir -p "$WORK/signed"
cp -a "$(find "$WORK/converted" -maxdepth 3 -name 'Runner.app' -type d | head -n 1)" "$SIM_APP"

python3 - "$SIM_APP/Info.plist" <<'PY'
import plistlib
import sys
from pathlib import Path

p = Path(sys.argv[1])
data = plistlib.loads(p.read_bytes())
data["FLTEnableWideGamut"] = False
p.write_bytes(plistlib.dumps(data))
PY

cat > "$WORK/entitlements.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>get-task-allow</key>
  <true/>
</dict>
</plist>
EOF

"$RCODESIGN" sign -e "$WORK/entitlements.plist" "$SIM_APP"
"$X86SIM_BIN" --phone "$PHONE" install "$SIM_APP"

if [[ -n "$WEBCAM_DEV" && "$WEBCAM_DEV" != "off" && -e "$WEBCAM_DEV" ]]; then
  "$X86SIM_BIN" camera "$PHONE" webcam "$WEBCAM_DEV" || true
fi

"$X86SIM_BIN" --phone "$PHONE" privacy grant camera com.example.bleAttendanceMobile || true

if [[ "$LAUNCH_APP" -eq 1 ]]; then
  "$X86SIM_BIN" --phone "$PHONE" launch --terminate-running-process com.example.bleAttendanceMobile
fi
