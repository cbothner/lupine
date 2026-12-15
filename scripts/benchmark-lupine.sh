#!/bin/sh
# Opt-in macOS core benchmark; deliberately not part of check-lupine.sh.
set -eu
cd "$(dirname "$0")/.."
harness="$PWD/Tests/Benchmark.swift"
source="$PWD"
if [ "$#" -ne 0 ]; then
  if [ "$#" -ne 2 ] || [ "$1" != "--source" ]; then
    echo "Usage: sh scripts/benchmark-lupine.sh [--source /path/to/source-checkout]" >&2
    exit 2
  fi
  source=$(cd "$2" && pwd)
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/lupine-benchmark.XXXXXX")
trap 'rm -rf "$work"' EXIT
export TZ=UTC
export LC_ALL=en_US.UTF-8
printf 'source_revision=%s\n' "$(git -C "$source" rev-parse HEAD)"
printf 'harness_revision=%s\n' "$(git rev-parse HEAD)"
printf 'source_dirty_files=%s\n' "$(git -C "$source" status --porcelain | wc -l | tr -d ' ')"
printf 'machine=%s macOS=%s\n' "$(uname -m)" "$(sw_vers -productVersion)"
xcrun swiftc --version
# The harness is always from this checkout; --source selects only production inputs.
xcrun swiftc -O -swift-version 5 -o "$work/benchmark-lupine" \
  "$source/Lupine/Ledger/Models.swift" "$source/Lupine/Ledger/Beancount.swift" \
  "$source/Lupine/Ledger/Booking.swift" "$source/Lupine/Ledger/Reports.swift" \
  "$source/Lupine/Ledger/PriceBook.swift" "$source/Lupine/Ledger/PriceUpdater.swift" "$source/Lupine/Ledger/ACB.swift" \
  "$source/Lupine/Ledger/Budget.swift" "$source/Lupine/Ledger/BudgetEditor.swift" \
  "$source/Lupine/Ledger/Draft.swift" "$source/Lupine/Ledger/Files.swift" \
  "$source/Lupine/Ledger/SampleLedger.swift" "$source/Lupine/App/LedgerStore.swift" "$harness"
for run in 1 2 3 4 5; do
  TMPDIR="$work/" "$work/benchmark-lupine" "$run"
done
