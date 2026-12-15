# Synthetic lifecycle benchmark (macOS core only)

This opt-in benchmark uses the Xcode command-line Swift compiler with `-O -swift-version 5`. It never restores a bookmark or opens an existing ledger. Each process creates its own synthetic folder under the shell-owned temporary directory, which the script removes on exit. Fixture generation and compilation are not timed. There is no simulator, device, UI paint or iCloud measurement.

## Reproduce and compare

Run from the checkout containing this harness. To compare two revisions with the same harness, prepare clean source checkouts and run sequentially:

```sh
sh scripts/benchmark-lupine.sh --source /path/to/baseline-88c075f
sh scripts/benchmark-lupine.sh --source /path/to/integrated-checkout
```

Omit `--source` to use the current checkout. Both runs use the same source list, compiler flags, timezone (`UTC`), fixture bytes and five fresh processes. Check the printed source/harness commits, dirty-file counts, OS, compiler version and fixture identity before comparing. Local filesystem caches are not cold: the files were just generated and the direct load follows the launch-core load.

`assessment-v1` is the assessment's 20,000 transactions, 16 files and 55 accounts, with CAD/USD, FX, splits and costed FUND lots. Periods end on the last fixture transaction. All loads must have the expected accounts, files and row counts with no notices; report rows and computed net worth must survive an unchanged refresh. The validated append must return 20,001 transactions, and an untimed coordinated read and exact root-byte comparison check that it reached disk.

## Measured comparison

The harness at `178ee74` ran five fresh processes against each clean source, first `88c075f` then `178ee74`. Both commands exited 0. Environment: arm64, macOS 27.2.1, Apple Swift 6.4.2. All ten runs reported 2,162,270 bytes, fixture identity `86c4a1aec58962ab`, report rows `120,20000,16097` and unrealized gain `CAD 320`. All write and disk-byte guards passed.

Milliseconds, in run order (no excluded runs):

| Phase | Baseline `88c075f` | Explicit source `178ee74` |
| --- | --- | --- |
| Store init (no restore or UI) | 40.295 / 80.846 / 21.017 / 17.178 / 9.568 | 0.528 / 0.031 / 0.042 / 0.035 / 0.044 |
| Store connect | 1338 / 1351 / 779 / 899 / 639 | 564 / 498 / 491 / 488 / 498 |
| First actual 30-day Cost report | 49 / 44 / 26 / 27 / 24 | 19 / 18 / 18 / 18 / 18 |
| Launch core → first report | 1428 / 1477 / 826 / 943 / 672 | 583 / 516 / 510 / 506 / 516 |
| Coordinated load/parse/booking | 1312 / 975 / 633 / 761 / 743 | 495 / 507 / 479 / 493 / 495 |
| Report: 30-day Cost | 46 / 27 / 22 / 30 / 25 | 19 / 18 / 17 / 18 / 17 |
| Report: all Cost | 136 / 81 / 59 / 66 / 88 | 50 / 51 / 46 / 47 / 46 |
| Report: all Market, scoped journal | 147 / 114 / 75 / 87 / 118 | 65 / 67 / 63 / 62 / 63 |
| Unchanged store refresh | 1356 / 1007 / 552 / 685 / 796 | 471 / 492 / 470 / 439 / 445 |
| Report after refresh (forced, uncached) | 36 / 39 / 23 / 22 / 26 | 18 / 21 / 19 / 18 / 18 |
| Validated append and coordinated write | 1045 / 1029 / 645 / 595 / 662 | 500 / 511 / 530 / 483 / 482 |
| Unchanged refresh revision delta | 1 / 1 / 1 / 1 / 1 | 0 / 0 / 0 / 0 / 0 |

The launch proxy runs from store init until the first actual report is built; it excludes process startup, bookmark resolution, rendering and cloud materialization. The append timer includes `await store.save(...)` through successful coordinated write and store publication, not the next report. After unchanged coordinated reads and parsing, the new store does not rebook or publish a new document revision. The direct report calls are deliberately uncached and do not measure that reuse.

**The baseline was substantially noisier.** Its ranges changed between passes, and even unmodified report calculations varied. Machine load and thermal state were not controlled. Earlier steady-state assessment timings (473–495 ms load, 476–485 ms validated append, approximately 17/45/61 ms reports) are closer to the new runs; they used five iterations in one process, not five fresh processes. Neither comparison establishes a load/write throughput improvement. The deliberate gains are removing the initial sample work, skipping booking and report recomputation for unchanged reads, and not blanking the previous report during updates.
