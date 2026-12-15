#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

usage() {
  cat <<'EOF'
Usage: sh scripts/check-lupine.sh [options]

Options:
  --only <suites>   Run only the named check suite(s), comma-separated (e.g. budget,store)
  --list            List available check suites and exit
  --no-ios, --fast  Skip type-checking all Lupine/*.swift against the iOS 17.0 Simulator SDK
  --xcode           Also run a Debug iOS Simulator xcodebuild check
  -h, --help        Show this help
EOF
}

run_ios=1
run_xcode=0
list_only=0
only_suites=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --only)
      if [ "$#" -lt 2 ]; then
        echo "Error: --only requires a suite name" >&2
        exit 2
      fi
      if [ -n "$only_suites" ]; then
        only_suites="$only_suites,$2"
      else
        only_suites="$2"
      fi
      shift 2
      ;;
    --only=*)
      val=${1#--only=}
      if [ -n "$only_suites" ]; then
        only_suites="$only_suites,$val"
      else
        only_suites="$val"
      fi
      shift
      ;;
    --list)
      list_only=1
      run_ios=0
      shift
      ;;
    --no-ios|--fast)
      run_ios=0
      shift
      ;;
    --xcode)
      run_xcode=1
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

for test_file in Tests/*Checks.swift; do
  suite_type=$(basename "$test_file" .swift)
  if [ "$suite_type" != "LupineChecks" ] && ! grep -q "$suite_type" Tests/LupineChecks.swift; then
    echo "Error: $test_file is not wired into Tests/LupineChecks.swift" >&2
    exit 1
  fi
done

work=$(mktemp -d "${TMPDIR:-/tmp}/lupine-check.XXXXXX")
trap 'rm -rf "$work"' EXIT
cache_root="${TMPDIR:-/tmp}/lupine-check-module-cache"
mkdir -p "$work/tmp" "$cache_root/mac" "$cache_root/ios"

export TZ=UTC
export LC_ALL=en_US.UTF-8

swift_sources=$(find Lupine -type f -name '*.swift' | LC_ALL=C sort)

ios_pid=""
ios_count=0
if [ "$run_ios" -eq 1 ]; then
  set --
  for src in $swift_sources; do
    ios_count=$((ios_count + 1))
    set -- "$@" "$src"
  done
  ios_sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
  ios_arch=$(uname -m)
  (
    xcrun swiftc -typecheck \
      -sdk "$ios_sdk" \
      -target "${ios_arch}-apple-ios17.0-simulator" \
      -D DEBUG \
      -swift-version 5 \
      -enable-upcoming-feature MemberImportVisibility \
      -enable-upcoming-feature NonisolatedNonsendingByDefault \
      -enable-upcoming-feature InferIsolatedConformances \
      -warnings-as-errors \
      -module-cache-path "$cache_root/ios" \
      "$@"
  ) >"$work/ios.log" 2>&1 &
  ios_pid=$!
fi

set --
for src in $swift_sources; do
  if ! grep -Eq '^[[:space:]]*import SwiftUI([[:space:]]|$)' "$src"; then
    set -- "$@" "$src"
  fi
done
for test_file in Tests/*Checks.swift; do
  set -- "$@" "$test_file"
done

mac_status=0
if xcrun swiftc \
  -swift-version 5 \
  -enable-upcoming-feature MemberImportVisibility \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  -enable-upcoming-feature InferIsolatedConformances \
  -warnings-as-errors \
  -module-cache-path "$cache_root/mac" \
  -o "$work/check-lupine" "$@"; then
  if [ "$list_only" -eq 1 ]; then
    TMPDIR="$work/tmp" "$work/check-lupine" --list || mac_status=$?
  elif [ -n "$only_suites" ]; then
    TMPDIR="$work/tmp" "$work/check-lupine" --only "$only_suites" || mac_status=$?
  else
    TMPDIR="$work/tmp" "$work/check-lupine" || mac_status=$?
  fi
else
  mac_status=$?
fi

ios_status=0
if [ -n "$ios_pid" ]; then
  if wait "$ios_pid"; then
    echo "  [PASS] ios-typecheck ($ios_count Lupine/**/*.swift, iOS 17.0 simulator)"
  else
    ios_status=$?
    echo "  [FAIL] ios-typecheck:" >&2
    cat "$work/ios.log" >&2
  fi
fi

xcode_status=0
if [ "$run_xcode" -eq 1 ]; then
  if xcodebuild -project Lupine.xcodeproj -scheme Lupine -configuration Debug \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$work/derived" \
    CODE_SIGNING_ALLOWED=NO -quiet build; then
    echo "  [PASS] xcodebuild (iOS Simulator Debug)"
  else
    xcode_status=$?
    echo "  [FAIL] xcodebuild (iOS Simulator Debug)" >&2
  fi
fi

if [ "$mac_status" -ne 0 ] || [ "$ios_status" -ne 0 ] || [ "$xcode_status" -ne 0 ]; then
  exit 1
fi
