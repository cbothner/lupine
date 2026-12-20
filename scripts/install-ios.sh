#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

usage() {
  cat <<'EOF'
Usage: sh scripts/install-ios.sh [options]

Builds and installs Lupine using a single shared DerivedData path.
Defaults to a signed Release build for physical iPhone, or Debug for --sim.

Options:
  --sim                 Build and install on an iOS Simulator
  --debug               Build the Debug configuration
  --release             Build the Release configuration
  --device <id>         Device/simulator identifier (or LUPINE_DEVICE_ID env var)
  --team <id>           Override DEVELOPMENT_TEAM (or LUPINE_TEAM_ID env var)
  --derived-data <dir>  DerivedData path (default: LUPINE_DERIVED_DATA or ~/Library/Developer/Xcode/DerivedData/Lupine-cli)
  --launch              Launch the app after installing
  -h, --help            Show this help
EOF
}

use_sim=0
config=""
device_id="${LUPINE_DEVICE_ID:-}"
team_id="${LUPINE_TEAM_ID:-}"
derived_data="${LUPINE_DERIVED_DATA:-${HOME}/Library/Developer/Xcode/DerivedData/Lupine-cli}"
launch=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --sim)
      use_sim=1
      shift
      ;;
    --debug)
      config="Debug"
      shift
      ;;
    --release)
      config="Release"
      shift
      ;;
    --device)
      if [ "$#" -lt 2 ]; then
        echo "Error: --device requires an identifier" >&2
        exit 2
      fi
      device_id="$2"
      shift 2
      ;;
    --device=*)
      device_id=${1#--device=}
      shift
      ;;
    --team)
      if [ "$#" -lt 2 ]; then
        echo "Error: --team requires a team ID" >&2
        exit 2
      fi
      team_id="$2"
      shift 2
      ;;
    --team=*)
      team_id=${1#--team=}
      shift
      ;;
    --derived-data)
      if [ "$#" -lt 2 ]; then
        echo "Error: --derived-data requires a directory" >&2
        exit 2
      fi
      derived_data="$2"
      shift 2
      ;;
    --derived-data=*)
      derived_data=${1#--derived-data=}
      shift
      ;;
    --launch)
      launch=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown option '$1'" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ -z "$config" ]; then
  if [ "$use_sim" -eq 1 ]; then
    config="Debug"
  else
    config="Release"
  fi
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/lupine-install.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

pick_sim() {
  xcrun simctl list devices available -j >"$tmp/sims.json"
  python3 - "$tmp/sims.json" <<'PY'
import json, re, sys

data = json.load(open(sys.argv[1]))
cands = []
for runtime, devices in data.get("devices", {}).items():
    if "iOS" not in runtime:
        continue
    m = re.search(r"iOS[- ](\d+)(?:[-.](\d+))?", runtime)
    ver = (int(m.group(1)), int(m.group(2) or 0)) if m else (0, 0)
    for d in devices:
        if not d.get("isAvailable", False):
            continue
        name = d.get("name", "")
        if "iPhone" not in name:
            continue
        booted = 1 if d.get("state") == "Booted" else 0
        cands.append((booted, ver, name, d["udid"]))

if not cands:
    sys.stderr.write("Error: no available iPhone simulator found.\n")
    sys.exit(1)

cands.sort(key=lambda x: (x[0], x[1], x[2]), reverse=True)
print(cands[0][3])
PY
}

pick_device() {
  xcrun devicectl list devices --json-output "$tmp/devices.json" >/dev/null
  python3 - "$tmp/devices.json" <<'PY'
import json, sys

data = json.load(open(sys.argv[1]))
devices = data.get("result", {}).get("devices", [])
candidates = []
for d in devices:
    hw = d.get("hardwareProperties", {}) or {}
    conn = d.get("connectionProperties", {}) or {}
    props = d.get("deviceProperties", {}) or {}
    if hw.get("platform") != "iOS":
        continue
    if str(hw.get("reality", "")).lower() == "simulated":
        continue
    if conn.get("pairingState") != "paired":
        continue
    tunnel = str(conn.get("tunnelState", "")).lower()
    if tunnel == "unavailable":
        continue
    transport = str(conn.get("transportType", "")).lower()
    if transport == "samemachine":
        continue
    udid = hw.get("udid") or d.get("identifier")
    if not udid:
        continue
    name = props.get("name", udid)
    dtype = str(hw.get("deviceType", "")).lower()
    is_iphone = 1 if "iphone" in dtype or "iphone" in name.lower() else 0
    is_wired = 1 if transport == "wired" else 0
    is_connected = 1 if tunnel == "connected" else 0
    candidates.append((is_iphone, is_wired, is_connected, name, udid, transport, tunnel))

if not candidates:
    sys.stderr.write("Error: no paired, reachable iOS device found. Pass --device <id> or --sim.\n")
    sys.exit(1)

candidates.sort(key=lambda x: (x[0], x[1], x[2], x[3]), reverse=True)
iphones = [c for c in candidates if c[0] == 1]
pool = iphones if iphones else candidates
wired = [c for c in pool if c[1] == 1]
chosen_pool = wired if wired else pool

if len(chosen_pool) > 1:
    sys.stderr.write("Error: multiple reachable iOS devices found; pass --device <id>:\n")
    for c in chosen_pool:
        sys.stderr.write(f"  {c[4]}  {c[3]} ({c[5] or 'unknown'}, {c[6] or 'unknown'})\n")
    sys.exit(1)

print(chosen_pool[0][4])
PY
}

if [ -z "$device_id" ]; then
  if [ "$use_sim" -eq 1 ]; then
    device_id=$(pick_sim)
  else
    device_id=$(pick_device)
  fi
fi

echo "Building Lupine ($config) for $device_id (DerivedData: $derived_data)"
set -- \
  -project Lupine.xcodeproj \
  -scheme Lupine \
  -configuration "$config" \
  -destination "id=$device_id" \
  -derivedDataPath "$derived_data"
if [ "$use_sim" -eq 0 ]; then
  set -- "$@" -allowProvisioningUpdates
fi
if [ -n "$team_id" ]; then
  set -- "$@" "DEVELOPMENT_TEAM=$team_id"
fi
xcodebuild "$@" -quiet build

if [ "$use_sim" -eq 1 ]; then
  app="${derived_data}/Build/Products/${config}-iphonesimulator/Lupine.app"
else
  app="${derived_data}/Build/Products/${config}-iphoneos/Lupine.app"
fi

if [ ! -d "$app" ]; then
  echo "Error: built app not found at $app" >&2
  exit 1
fi

bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${app}/Info.plist")

if [ "$use_sim" -eq 1 ]; then
  xcrun simctl boot "$device_id" >/dev/null 2>&1 || true
  xcrun simctl install "$device_id" "$app"
  echo "Installed $bundle_id on simulator $device_id"
  if [ "$launch" -eq 1 ]; then
    xcrun simctl launch --terminate-running-process "$device_id" "$bundle_id"
  fi
else
  xcrun devicectl device install app --device "$device_id" "$app"
  echo "Installed $bundle_id on device $device_id"
  if [ "$launch" -eq 1 ]; then
    xcrun devicectl device process launch --device "$device_id" --terminate-existing "$bundle_id"
  fi
fi
