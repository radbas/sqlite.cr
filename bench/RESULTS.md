# Results

2026-12-18, radbas-sqlite 0.2.0, SQLite 3.55.0, Crystal 1.22.3, 100,000 rows (29 MB), Intel Core i7-1068NG7 (4 cores, 8 threads, a laptop), 8 threads, the database on ext4 on NVMe. Run with `crystal run --release bench/bench.cr`, then again with `BENCH_MEMSTATUS=1 BENCH_ONLY=concurrency`, then `crystal run --release bench/baseline.cr`. On a laptop, turbo and heat move the numbers: compare ratios more than absolute numbers, and run again before you trust a small difference.

Each fiber of a concurrent run now yields after each call, as a server's fibers do on their sockets. Without that, readers that never wait kept all 8 threads and the writer got none. That costs throughput, so these numbers can't be compared with those of 0.1.0.

## Against crystal-db and crystal-sqlite3

`baseline.cr` runs the same reads through crystal-db 0.15 and crystal-sqlite3 0.24, set up as 0.1.0 of this library was: all connections kept open, the same pragmas, memory statistics off, and each read in `BEGIN DEFERRED` and `COMMIT`.

| reads per second | radbas-sqlite | crystal-db |
| --- | ---: | ---: |
| one row, 1 reader | 242,201 | 240,159 |
| one row, 8 readers | 724,980 | 677,696 |
| one row, 32 readers | 1,081,065 | 694,654 |
| 50 rows as JSON, 1 reader | 17,480 | 17,234 |
| 50 rows as JSON, 8 readers | 60,105 | 63,393 |
| 50 rows as JSON, 32 readers | 61,682 | 66,962 |

- **One row.** Single-fiber reads cost the same: 2.9 µs for both over 500,000 reads in a loop. With more readers than threads, crystal-db's pool stops scaling. It takes a mutex and updates a set on every checkout and release. The channel of connections here doesn't stop scaling.
- **Pages of 50.** Most of the time goes to SQLite's JSON functions. Alternating runs of both gave 55,000 to 62,000 pages/s here and 59,000 to 63,000 there. Neither the `SQLITE_PREPARE_PERSISTENT` flag nor its absence changed that. A gap of this size is within the noise of this laptop, but it was in favor of crystal-db each time.
- **Failures.** In 20 runs of `BENCH_ONLY=concurrency BENCH_SECONDS=1` on 10,000 rows, this library had none. crystal-db had `cannot start a transaction within a transaction` twice in 10 runs. A one-idle-connection pool, which an earlier baseline also ran, ended with `bad parameter or other API misuse` and a segfault in `libsqlite3`. See [crystal-sqlite3#115](https://github.com/crystal-lang/crystal-sqlite3/issues/115): a statement whose step fails is never reset.

## Bindings kept after a run (0.4.0)

Up to 0.3.0, a statement's bindings were cleared after each run. `sqlite3_clear_bindings` expires a statement whose plan depends on a parameter, e.g. `LIMIT ?`, so SQLite prepared it again at its next step. The queries of this benchmark write their `LIMIT` into the SQL and didn't show it, but radbas binds it. Its page of records with one id in `json_each(?)` and `LIMIT ?` took 34 µs instead of 4.7 on the same connection (SQLite 3.55.0, 100,000 rows). Through radbas's API, a record read with one reference expanded took 0.090 ms instead of 0.044, and a create 0.25 ms instead of 0.20. An integer parameter prepares it again only for another value. A text or float parameter that the planner compares with STAT4 samples, e.g. `status = ?` or a cursor's `due < ?`, prepares it again on every run, whatever the value: SQLite compares only integers with the value it planned for. A page of radbas's records filtered on `status = ?` took 117 µs instead of 84 that way, in crystal-sqlite3 as well.

## What each tuning bought

| tuning | without | with | the claim, measured in the application |
| --- | ---: | ---: | --- |
| `Database#optimize`: `status = paid` (80 %) sorted by `due`, 50 rows | 10.84 ms | 0.020 ms | 31 ms → 0.9 ms |
| memory map: the open orders (10 %) sorted by a JSON value | 11.9 ms | 8.3 ms | 16 ms → 8 ms |
| memory map: full scan, sum of a JSON value | 53.7 ms | 48.0 ms | 28 ms → 18 ms |
| `Checkpointer`: one writer next to 8 readers of pages | 219 writes/s | 8,851 writes/s | 40 writes/s without |
| memory statistics off: 8 readers of pages | 11,813 pages/s | 60,105 pages/s | 6,300 → 15,500 pages/s |

- **Statistics.** Without them, SQLite takes the index on `status` for the filter and sorts all 80,000 paid orders. With them, it walks the index on `due` and stops after 50 rows.
- **Memory map.** It pays off for the sort, which reads rows scattered across the file, and less for the full scan, where most of the time goes to the JSON.
- **Checkpoints.** Without the `Checkpointer`, the WAL never starts over next to 8 readers, so commits checkpoint and sync the file twice: their 95th percentile is 19.7 ms, against 0.07 ms. The readers pay for the writes instead: 31,105 pages/s next to the `Checkpointer`'s writer, 52,305 next to the 219 writes/s.
- **Memory statistics.** With them on, 8 readers of pages got fewer pages than one reader alone (11,813/s against 14,993/s). Reads of one row allocate too little to show it.

The pool always keeps all of its connections open: crystal-db's default of one idle connection got 2.7 times fewer pages under 0.1.0.

## The cost of the API

| one fiber | median ms | per s |
| --- | ---: | ---: |
| empty read | 0.000 | 4,878,049 |
| empty write | 0.002 | 434,972 |
| read one row | 0.004 | 224,820 |
| read 50 rows as JSON | 0.057 | 17,515 |
| write: insert one row | 0.022 | 46,471 |
| write: update one row | 0.014 | 71,291 |
| write: insert, and update in a savepoint | 0.034 | 29,063 |
| write: update, and read one row in a joined read | 0.013 | 76,711 |

Each call is timed on its own, to the microsecond, so a call of a few µs is rounded. Over 500,000 reads in a loop, one row took 2.9 µs.
