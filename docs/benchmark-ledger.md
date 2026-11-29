# Synthetic lifecycle benchmark (macOS core only)

Opt-in, not run by `scripts/check-ledger.sh`. Requires macOS and the Xcode command-line Swift compiler. Uses release optimization (`xcrun swiftc -O -swift-version 5`), no simulator, UI, device or iCloud. It never restores a bookmark, reads application defaults or opens an existing ledger. Each process creates and deletes its own synthetic folder under the shell-owned temporary directory; the shell removes that directory and executable on exit, including after a failed guard. Fixture generation and compilation are not timed.

## Reproduce and compare

From a checkout containing this harness:

```sh
sh scripts/benchmark-ledger.sh | tee /tmp/ledger-baseline.txt
```

The script compiles production files from its own checkout by default. To compare two revisions with **the same harness**, prepare clean source checkouts, then run sequentially from the harness checkout (not in parallel with builds/checks):

```sh
# Read-only production inputs; no app launch or modification of these checkouts.
sh scripts/benchmark-ledger.sh --source /absolute/path/to/baseline-88c075f | tee /tmp/ledger-baseline.txt
sh scripts/benchmark-ledger.sh --source /absolute/path/to/integrated-head | tee /tmp/ledger-integrated.txt
```

Both commands use identical source lists, compiler flags, timezone (`UTC`), fixture bytes and five fresh processes. Output identifies source/harness commits, dirty-file counts, OS, architecture, compiler version and fixture fingerprint. Keep this metadata with the timings. Confirm source checkouts are clean except for intentional harness/docs additions, and compare fixture fingerprints before comparing times. Temporary paths differ by design; no cache-purge privileges or persistent ledger paths are required. Local filesystem caches are **not cold**: files were just generated, and the direct load follows the launch-core load. Times are descriptive, not performance pass/fail thresholds.

## Fixture and correctness guards

`assessment-v1` reproduces the earlier assessment's 20,000 transactions, 16 files (root, nested include index and 14 globbed transaction files), 55 accounts, four transactions/day starting 2011-01-01. Includes CAD/USD, explicit FX prices, split postings and 80 costed FUND acquisitions with price directives. The period ends on the last fixture transaction, never today's date. Each process uses the same bytes; the sample store initializer itself uses the production sample's current date.

Every load must produce exactly the expected files/accounts/transactions and zero notices. Reports must contain 120 recent rows, 20,000 all-time rows, and the exact posting-derived scoped row count. Market comparison must be present without an issue. After refresh, report row count and net worth must match. Validated append must return 20,001 transactions without notices; an untimed coordinated reload and exact synthetic root-byte comparison verify the write reached disk. These guards validate the workload; this is not an accounting parity suite or a Beancount reference comparison.

## Metrics and boundaries

| Metric | Included |
| --- | --- |
| `store_init_no_bookmark` | `LedgerStore()` sample creation/parse/booking, no `restore()` |
| `store_connect_coordinated_load` | `await connect(folder, remember: false)`, including detached task and publication |
| `first_report_30d_cost` | Actual synchronous `LedgerReports.make` after connect, not sample, cache lookup or UI paint |
| `launch_core_to_first_report` | Init through completion of that first report; excludes process startup, fixture generation and rendering |
| `coordinated_load_parse_booking` | `LedgerFiles.load`: security-scope attempt, coordinated file reads, include expansion, parse and booking |
| `report_30d_cost` / `report_all_cost` | Direct reports, nil account filter |
| `report_all_market_scoped` | All-time market report with `Expenses:Fixture` journal filter and default lot gain basis (filter does not restrict whole-ledger valuation) |
| `unchanged_store_refresh` | `await store.refresh()` before any write; includes baseline parse/booking and publication |
| `report_after_unchanged_refresh_uncached` | Explicit direct 30-day cost recomputation, **not** an integrated cache-hit measurement |
| `validated_append_coordinated_write` | Full candidate validation/booking, stale-write checks and coordinated atomic append via `LedgerFiles.save`; excludes untimed verification reload |

`unchanged_refresh_revision_delta` exposes whether the store published a new revision. The pinned baseline publishes even if bytes did not change. A future backend may still parse on refresh while the UI coordinator skips an unchanged report. This harness intentionally uses only the pinned revision's APIs; direct report timings remain apples-to-apples after integration, but do **not** demonstrate lifecycle coordinator cache behavior. The integration owner should separately exercise/measure that feature's actual API rather than label these unconditional report calls cache hits.

The launch measurement is a portable core proxy, not the app's SwiftUI `.task` pipeline: it explicitly calls the store then builds a report. No bookmark resolution, folder picker, process startup, first paint, main-actor responsiveness or cloud materialization claim is made.

## Baseline evidence

Command: `sh scripts/benchmark-ledger.sh --source "$PWD"` — exit 0, five fresh processes, all correctness guards passed. Production revision and pre-commit harness base: `88c075f8f3c722e0092c6cb6c760979db9c9e02e`; the three dirty paths were only this new harness, script and document (no production changes). Environment: arm64, macOS 27.2.1, Apple Swift 6.4.2 (`swiftlang-6.4.2.1.9 clang-2100.4.1.1`), target `arm64-apple-macosx27.2.0`.

All five runs reported exactly 2,162,270 fixture bytes and FNV-1a identity `86c4a1aec58962ab`, report rows `120,20000,16097`, market unrealized gain `CAD 320`, and unchanged-refresh revision delta `1`. All append/reload/disk-byte guards passed. `sh scripts/check-ledger.sh` also passed (`Ledger checks passed`).

Milliseconds, all observed runs (no outlier removal):

| Metric | Run 1 | Run 2 | Run 3 | Run 4 | Run 5 | Min–max |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Store init, no bookmark | 31.963 | 22.446 | 16.534 | 75.772 | 16.531 | 16.531–75.772 |
| Store connect | 1118.849 | 1252.428 | 1413.025 | 2450.930 | 867.779 | 867.779–2450.930 |
| First real 30d cost report | 35.355 | 52.568 | 41.487 | 90.124 | 33.553 | 33.553–90.124 |
| Launch core → first report | 1186.185 | 1327.466 | 1471.090 | 2616.846 | 917.881 | 917.881–2616.846 |
| Coordinated load/parse/booking | 1116.985 | 1010.735 | 1163.440 | 2787.360 | 878.449 | 878.449–2787.360 |
| Report: 30d cost | 37.775 | 33.117 | 43.103 | 98.681 | 44.524 | 33.117–98.681 |
| Report: all cost | 95.738 | 109.656 | 85.454 | 299.631 | 70.416 | 70.416–299.631 |
| Report: all market, scoped journal | 126.341 | 155.128 | 155.922 | 301.847 | 206.294 | 126.341–301.847 |
| Unchanged store refresh | 1135.480 | 1047.223 | 1141.995 | 1908.377 | 2316.057 | 1047.223–2316.057 |
| Report after refresh, uncached | 33.653 | 35.629 | 29.727 | 29.714 | 224.793 | 29.714–224.793 |
| Validated append/coordinated write | 1248.647 | 1129.983 | 1458.626 | 793.966 | 1653.447 | 793.966–1653.447 |

**Variance is substantial; these numbers establish phase/workload evidence, not a reliable speedup denominator.** Machine load and thermal state were not controlled. Rerun both source revisions back-to-back under comparable quiet conditions before drawing performance conclusions. No integrated-head result is claimed here; that run belongs to integration.

Earlier assessment ranges (473–495 ms load, 476–485 ms validated append, approximately 17/45/61 ms recent/all/scoped reports) are context only, not a threshold: that earlier harness ran five iterations in one process, whereas this harness isolates each lifecycle in a fresh process and adds the launch/refresh phases. The source is unchanged; the observed difference alone is not evidence of a production regression.
