#!/bin/sh
# Opt-in macOS core benchmark; deliberately not part of check-ledger.sh.
set -eu
cd "$(dirname "$0")/.."
harness="$PWD/Tests/LedgerBenchmark.swift"
source="$PWD"
if [ "$#" -ne 0 ]; then
  if [ "$#" -ne 2 ] || [ "$1" != "--source" ]; then
    echo "Usage: sh scripts/benchmark-ledger.sh [--source /path/to/source-checkout]" >&2
    exit 2
  fi
  source=$(cd "$2" && pwd)
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/ledger-benchmark.XXXXXX")
trap 'rm -rf "$work"' EXIT
export TZ=UTC
export LC_ALL=en_US.UTF-8
printf 'source_revision=%s\n' "$(git -C "$source" rev-parse HEAD)"
printf 'harness_revision=%s\n' "$(git rev-parse HEAD)"
printf 'source_dirty_files=%s\n' "$(git -C "$source" status --porcelain | wc -l | tr -d ' ')"
printf 'machine=%s macOS=%s\n' "$(uname -m)" "$(sw_vers -productVersion)"
xcrun swiftc --version
# The harness is always from this checkout; --source selects only production inputs.
xcrun swiftc -O -swift-version 5 -o "$work/benchmark-ledger" \
  "$source/ledger/LedgerModels.swift" "$source/ledger/Beancount.swift" \
  "$source/ledger/LedgerBooking.swift" "$source/ledger/LedgerReports.swift" \
  "$source/ledger/LedgerPriceBook.swift" "$source/ledger/LedgerPriceUpdater.swift" "$source/ledger/LedgerACB.swift" \
  "$source/ledger/LedgerBudget.swift" "$source/ledger/LedgerBudgetEditor.swift" \
  "$source/ledger/LedgerDraft.swift" "$source/ledger/LedgerFiles.swift" \
  "$source/ledger/SampleLedger.swift" "$source/ledger/LedgerStore.swift" "$harness"
for run in 1 2 3 4 5; do
  TMPDIR="$work/" "$work/benchmark-ledger" "$run"
done
