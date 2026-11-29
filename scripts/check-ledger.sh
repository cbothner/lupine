#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 5 -o "$work/check-ledger" \
  ledger/LedgerModels.swift ledger/Beancount.swift ledger/LedgerBooking.swift \
  ledger/LedgerReports.swift ledger/LedgerPriceBook.swift ledger/LedgerACB.swift ledger/LedgerDraft.swift \
  ledger/LedgerFiles.swift ledger/SampleLedger.swift Tests/LedgerChecks.swift
"$work/check-ledger"
xcrun swiftc -swift-version 5 -o "$work/check-store" \
  ledger/LedgerModels.swift ledger/Beancount.swift ledger/LedgerBooking.swift \
  ledger/LedgerReports.swift ledger/LedgerPriceBook.swift ledger/LedgerACB.swift \
  ledger/LedgerFiles.swift ledger/SampleLedger.swift ledger/LedgerStore.swift Tests/LedgerStoreChecks.swift
"$work/check-store"
