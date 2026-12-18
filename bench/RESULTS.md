# Results

2026-12-18, radbas-sqlite b690243, SQLite 3.55.0, Crystal 1.22.3, 100,000 rows (29 MB), Intel Core i7-1068NG7 (4 cores, 8 threads, a laptop), 8 threads, the database on ext4 on NVMe. Run with `crystal run --release bench/bench.cr`, then again with `BENCH_MEMSTATUS=1 BENCH_ONLY=concurrency`. On a laptop, turbo and heat move the numbers: compare ratios more than absolute numbers, and run again before you trust a small difference.

## What each tuning bought

| tuning | without | with | the claim, measured in the application |
| --- | ---: | ---: | --- |
| `Database#optimize`: `status = paid` (80 %) sorted by `due`, 50 rows | 11.05 ms | 0.023 ms | 31 ms → 0.9 ms |
| memory map: the open orders (10 %) sorted by a JSON value | 13.7 ms | 9.5 ms | 16 ms → 8 ms |
| memory map: full scan, sum of a JSON value | 59.6 ms | 53.0 ms | 28 ms → 18 ms |
| `Checkpointer`: one writer next to 8 readers of pages | 51 writes/s | 8,054 writes/s | 40 writes/s without |
| pool kept open: 8 readers of pages | 21,632 pages/s | 57,388 pages/s | 2,500 → 8,600 reads/s |
| memory statistics off: 8 readers of pages | 11,969 pages/s | 59,830 pages/s | 6,300 → 15,500 pages/s |

- **Statistics.** Without them, SQLite takes the index on `status` for the filter and sorts all 80,000 paid orders. With them, it walks the index on `due` and stops after 50 rows.
- **Memory map.** It pays off for the sort, which reads rows scattered across the file, and less for the full scan, where most of the time goes to the JSON.
- **Checkpoints.** Without the `Checkpointer`, the WAL never starts over next to 8 readers, so every commit checkpoints and syncs the file twice. A write then takes 19 ms (median), against 0.04 ms.
- **Pool.** crystal-db's default keeps one idle connection and closes the rest after each use, so 8 readers got 2.7 times fewer pages. For reads of one row (3 µs), the readers rarely overlap, and the default makes no difference.
- **Memory statistics.** With them on, 8 readers of pages got fewer pages than one reader alone (11,969/s against 16,407/s). Reads of one row allocate too little to show it.

## The cost of the API

| one fiber | median ms | per s |
| --- | ---: | ---: |
| empty read | 0.000 | 2,638,522 |
| empty write | 0.003 | 370,233 |
| crystal-db: one row, outside of a transaction | 0.003 | 398,248 |
| read one row | 0.003 | 347,222 |
| read 50 rows as JSON | 0.055 | 18,320 |
| write: insert one row | 0.028 | 36,186 |
| write: update one row | 0.012 | 82,203 |
| write: insert, and update in a savepoint | 0.030 | 33,150 |
| write: update, and read one row in a joined read | 0.012 | 83,710 |

A read of one row costs about as much in a `#read` as through crystal-db without a transaction. Concurrently, 32 readers of one row got 547,622 reads/s through `#read` and 626,737/s through crystal-db alone. Neither scales much past one reader (324,050/s): that is crystal-db's pool, which takes a mutex for every checkout and release.

## Failures seen

Over about 20 short runs of `BENCH_ONLY=concurrency,pool` on 10,000 rows, two configurations had readers fail:

- `pages + writer, SQLite checkpoints` (`Database` with `checkpoints: false`): `no more rows available` once, then `cannot start a transaction within a transaction` twice. A query of `json_group_array` always returns a row, so the first is a step that failed with the message of `SQLITE_DONE`. The others look like a connection back in the pool inside its transaction, which `Database#rollback` would leave there if the rollback failed, since it swallows that error. Neither is confirmed.
- `pages, crystal-db's 1 idle connection` (plain crystal-db, no `Database`): `bad parameter or other API misuse`, `unable to close due to unfinalized statements or unfinished backups`, and `cannot start a transaction within a transaction`.

None of the runs with the `Checkpointer`, the default, failed. The application saw `cannot start a transaction within a transaction` once, under 32 readers and a writer. This is not explained yet.
