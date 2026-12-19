<p align="center">
  <img src="docs/app-icon.png" width="112" height="112" alt="Lupine app icon">
</p>

<h1 align="center">Lupine</h1>

<p align="center">
  A native iOS client for a plain Beancount ledger folder — no server, no Fava instance to babysit, no proprietary database.
</p>

| Income Statement | Balance Sheet | Budget | Journal |
| :---: | :---: | :---: | :---: |
| ![Income Statement](docs/income.jpg) | ![Balance Sheet](docs/balance.jpg) | ![Budget](docs/budget.jpg) | ![Journal](docs/journal.jpg) |

Pick your primary `.beancount` (or `.bean`) file in Files (for example, in iCloud Drive). Lupine follows the `include` directives it contains, reads and writes your files in place with `NSFileCoordinator`, and parses everything natively in Swift. If your primary file includes other files, iOS prompts once for its containing folder so Lupine can access them too. If you just want to poke around first, tap **Explore Sample** — edits there stay in memory.

## What's in it

- **Income & Balance** — Period activity for Income Statement, cumulative balances as of the end date for Balance Sheet. Defaults to **This year** in **CAD**. Single-child account chains collapse automatically, and Fava `collapse-pattern` options are honored. Tap any account for its own register (including subaccounts and all legs of matching transactions).
- **Budget** — Envelope budgeting compatible with `fava-envelope`: monthly allocations, carryover, activity, remaining balance, and inline allocation editing (hidden if your ledger has no `envelope` directives).
- **Journal** — Chronological register with full account names and signed units. Tap a transaction to inspect, edit, or delete it right in its source file. Long-press a row to duplicate it or jump to another posting's account.
- **Entry** — Tap **+** for a transaction, or long-press **+** for a `balance` assertion. Postings accept independent signs, currencies, `@` prices, and `{cost}` lots; leave one amount blank to auto-balance on submit (or fill it inline). Writes are validated for balance and lot booking before touching disk and default to your primary ledger file.
- **Reloading** — Pull to refresh, use **Ledger Files → Reload**, or just switch back to the app. Unchanged files hit a cached parse result, so reloads are fast. If a reload fails (e.g. missing folder access), the last loaded report stays visible with a warning and editing locks until access returns.

## Valuation, prices, and Canadian ACB

- Switch statements between **Cost**, **Market**, **Units**, **CAD**, and **USD**. A `0` price directive is treated as a real market value; amounts with no conversion path stay in their native currency. `display_precision` controls rounding without altering source numbers.
- Charts plot one currency at a time (daily for month/three-month views, monthly for year/all-time). Account rows keep currencies separate.
- On open (once per day), Lupine fetches missing Yahoo Finance quotes for active holdings with standard `bean-price` metadata (`price: "CAD:yahoo/<ticker>"`) and Bank of Canada USD/CAD rates when `CAD` is an operating currency, then silently appends them to `prices.beancount` (or your existing price file / root file).
- Under **Balance → Market**, you can toggle gain basis between **Lots** (FIFO unless specified) and **Canadian ACB**. Declare taxable accounts with `YYYY-MM-DD custom "acb-account" "Assets:Broker:Taxable"` or pick them via **ACB Accounts…**. Pooling runs in CAD using trade-date FX and handles `acb-residency`, `acb-opening-value`, `acb-opening-fmv`, transfers within the pool, splits, and returns of capital. It doesn't rewrite lots or track superficial losses, so don't file taxes off it blindly.

## Statement importing

If your ledger defines `custom "fava-option" "import_config" "import/import.py"`, Lupine can run those same `beangulp` / Fava Python importers on-device using an embedded CPython 3.13 runtime (`Vendor/Python.xcframework`) with native PDFKit-backed `pdftotext` and `pdfplumber` shims.

Share a PDF or CSV from Files, Safari, Mail, or a banking app via the iOS Share Sheet (or pick one from **Ledger Files → Import Statement…** / **Import from `<dir>`…**). Lupine matches the importer, flags duplicates against your live ledger, lets you clean up `Expenses:FIXME` postings/payees/memos, and appends accepted entries atomically.

## Beancount compatibility

The reader, booker, and reporter are written from scratch in Swift — CPython is only loaded when you run an importer.

- **Supported:** nested `include`s and globs (confined to the selected folder), common lot booking, Beancount tolerance settings, `balance` assertions, `pad`, `price` directives, `beancount.plugins.implicit_prices`, `plugins.auto_open_subaccounts`, `fava-option` `collapse-pattern`, `fava-envelope`, and `display_precision` / `inferred_tolerance_default`.
- **Not supported:** merged/average lot booking and other Python plugins. Check **Ledger Notices** whenever something looks off — unsupported directives or broken includes are surfaced there instead of silently disappearing.

## Building & testing

Requires Xcode with iOS 17+ deployment target:

1. Open `Lupine.xcodeproj`.
2. Select your development team under **Signing & Capabilities** for a physical iPhone (and adjust the bundle IDs / App Group if you aren't signing under the original team).
3. Run the `Lupine` scheme.

To refresh the vendored Python runtime:

```sh
sh scripts/setup-python-xcframework.sh
```

Tests run against temporary synthetic fixtures only and typecheck all Swift files against the iOS 17.0 Simulator SDK:

```sh
sh scripts/check-lupine.sh              # all suites + iOS typecheck
sh scripts/check-lupine.sh --fast       # skip iOS typecheck
sh scripts/check-lupine.sh --only store # run one suite
```

For synthetic lifecycle benchmarks, see `sh scripts/benchmark-lupine.sh` and [docs/benchmark-lupine.md](docs/benchmark-lupine.md).

### Sample previews

The four Xcode previews (**Income**, **Balance**, **Budget**, **Journal**) use a 402 × 874 pt iPhone 16 Pro canvas. To launch straight into the bundled sample on a simulator without touching any saved folder bookmark, add `--preview-sample` in **Edit Scheme → Run → Arguments** (plus `balance`, `budget`, or `journal` if you don't want to start on Income).
