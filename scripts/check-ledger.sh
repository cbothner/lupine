#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 5 -o "$work/check-ledger" \
  ledger/LedgerModels.swift ledger/Beancount.swift ledger/LedgerBooking.swift \
  ledger/LedgerReports.swift ledger/LedgerPriceBook.swift ledger/LedgerPriceUpdater.swift ledger/LedgerACB.swift \
  ledger/LedgerBudget.swift ledger/LedgerBudgetEditor.swift \
  ledger/LedgerDraft.swift ledger/LedgerEntrySuggestions.swift \
  ledger/LedgerFiles.swift ledger/SampleLedger.swift ledger/LedgerStore.swift ledger/LedgerReportPresentation.swift \
  Tests/LedgerChecks.swift Tests/LedgerStoreChecks.swift Tests/LedgerBudgetChecks.swift Tests/LedgerPresentationChecks.swift
"$work/check-ledger"
