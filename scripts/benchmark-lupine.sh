#!/bin/sh
# Opt-in macOS core benchmark; deliberately not part of check-lupine.sh.
set -eu
cd "$(dirname "$0")/.."

usage() {
  cat <<'EOF'
Usage: sh scripts/benchmark-lupine.sh [--source <checkout>] [--ledger <path>]

Options:
  --source <dir>   Compile production sources from another checkout using this repo's harness
  --ledger <path>  Read-only benchmark against a ledger directory or primary .beancount/.bean file
                   (prints only counts and timings, never ledger contents)
  -h, --help       Show this help
EOF
}

harness="$PWD/Tests/Benchmark.swift"
source="$PWD"
ledger=""
disable_sandbox=0
if [ "${LUPINE_SWIFTC_DISABLE_SANDBOX:-0}" = "1" ]; then
  disable_sandbox=1
fi

while [ "$#" -gt 0 ]; do
  case "$1" in
    --source)
      if [ "$#" -lt 2 ]; then
        echo "Error: --source requires a directory" >&2
        exit 2
      fi
      source=$(cd "$2" && pwd)
      shift 2
      ;;
    --source=*)
      val=${1#--source=}
      source=$(cd "$val" && pwd)
      shift
      ;;
    --ledger)
      if [ "$#" -lt 2 ]; then
        echo "Error: --ledger requires a path" >&2
        exit 2
      fi
      ledger="$2"
      shift 2
      ;;
    --ledger=*)
      ledger=${1#--ledger=}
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

if [ -n "$ledger" ]; then
  if [ -d "$ledger" ]; then
    ledger=$(cd "$ledger" && pwd)
  elif [ -f "$ledger" ]; then
    ledger="$(cd "$(dirname "$ledger")" && pwd)/$(basename "$ledger")"
  else
    echo "Error: ledger path does not exist: $ledger" >&2
    exit 2
  fi
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/lupine-benchmark.XXXXXX")
trap 'rm -rf "$work"' EXIT
cache_root="${TMPDIR:-/tmp}/lupine-check-module-cache/mac"
mkdir -p "$cache_root"
export TZ=UTC
export LC_ALL=en_US.UTF-8
printf 'source_revision=%s\n' "$(git -C "$source" rev-parse HEAD)"
printf 'harness_revision=%s\n' "$(git rev-parse HEAD)"
printf 'source_dirty_files=%s\n' "$(git -C "$source" status --porcelain | wc -l | tr -d ' ')"
printf 'machine=%s macOS=%s\n' "$(uname -m)" "$(sw_vers -productVersion)"
xcrun swiftc --version

# The harness is always from this checkout; --source selects only production inputs.
set -- \
  "$source/Lupine/Ledger/Models.swift" "$source/Lupine/Ledger/Beancount.swift" \
  "$source/Lupine/Ledger/Booking.swift" "$source/Lupine/Ledger/Reports.swift" \
  "$source/Lupine/Ledger/PriceBook.swift" "$source/Lupine/Ledger/PriceUpdater.swift" "$source/Lupine/Ledger/ACB.swift" \
  "$source/Lupine/Ledger/Budget.swift" "$source/Lupine/Ledger/BudgetEditor.swift" \
  "$source/Lupine/Ledger/Draft.swift" "$source/Lupine/Ledger/Files.swift" \
  "$source/Lupine/Ledger/SampleLedger.swift" "$source/Lupine/App/LedgerStore.swift" "$harness"
if [ "$disable_sandbox" -eq 1 ]; then
  set -- -disable-sandbox "$@"
fi

xcrun swiftc -O -swift-version 5 \
  -enable-upcoming-feature MemberImportVisibility \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  -enable-upcoming-feature InferIsolatedConformances \
  -module-cache-path "$cache_root" \
  -o "$work/benchmark-lupine" "$@"

for run in 1 2 3 4 5; do
  if [ -n "$ledger" ]; then
    TMPDIR="$work/" "$work/benchmark-lupine" "$run" --ledger "$ledger"
  else
    TMPDIR="$work/" "$work/benchmark-lupine" "$run"
  fi
done
