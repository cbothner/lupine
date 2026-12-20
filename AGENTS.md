# Lupine

- **Project format:** `Lupine.xcodeproj/project.xcproj` (JSON), not `project.pbxproj`.
- **Target:** iPhone-only in practice; proactively install via `scripts/install-ios.sh` (signed Release by default; `--debug` when debugging) whenever a change is ready to test on device.
- **Real ledger:** `~/Documents/ledger` (~23.7k txns, ~91k prices; read-only). Public repo — never commit personal paths, accounts, payees, or amounts.
- **UI & copy:** High-density, Fava-inspired, terse. No helper subtitles, redundant labels, or explanatory prose for obvious controls.
- **Ledger display:** Income/Liability/Equity are negative-signed; Assets/Expenses positive. Register and Budget activity rows show only that account's leg(s) (Budget expense activity positive); neutral register arrows.
