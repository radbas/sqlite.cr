# SQLite.cr

[![CI](https://github.com/radbas/sqlite.cr/actions/workflows/ci.yml/badge.svg)](https://github.com/radbas/sqlite.cr/actions/workflows/ci.yml)

SQLite for production use in Crystal: a database opened for many readers and one writer, transactions that don't fail with `SQLITE_BUSY`, nested transactions as savepoints, WAL checkpoints away from the commits, and migrations in `PRAGMA user_version`.

It needs Crystal 1.22 or later and SQLite 3.46 or later, whose `PRAGMA optimize` checks all tables and limits its time, and has no dependencies: it binds to the SQLite library on its own instead of through [crystal-db](https://github.com/crystal-lang/crystal-db) and [crystal-sqlite3](https://github.com/crystal-lang/crystal-sqlite3), whose pool, statement cache and error handling it doesn't share (see [Why not crystal-db](#why-not-crystal-db)).

## What it decides for you

It makes choices for you instead of offering options, and keeps only the ones that measured well (see [bench/RESULTS.md](bench/RESULTS.md)):

- WAL with `synchronous=normal` (or `full`, see [Durability](#durability)), `foreign_keys=on` and a 5 s `busy_timeout` on every connection to a file
- writes one at a time, each in `BEGIN IMMEDIATE`; no deferred write transactions
- statements only inside a `#read` or `#write`, in the fiber that runs it: the database hands out no connection outside of them, and a transaction or row used outside of its block raises
- strict column types: no conversion between `TEXT`, `INTEGER` and the like
- times as RFC 3339 text in UTC with milliseconds
- SQLite's memory statistics turned off for the whole process

Only the pool size, the memory map, the syncs, the checkpoints and the optimize interval can be changed. If you need another journal mode, many processes writing the same file, or writes that run in parallel, use crystal-db and crystal-sqlite3, or a database server.

## Installation

1. Add the dependency to your `shard.yml`:

   ```yaml
   dependencies:
     radbas-sqlite:
       github: radbas/sqlite.cr
       version: ~> 0.5
   ```

2. Run `shards install`

## Usage

```crystal
require "radbas-sqlite"

database = Radbas::SQLite::Database.new("./data/app.db")

# a write: commits when the block ends, also by `return` or `break`; rolls back when it raises
database.write do |transaction|
  transaction.exec "INSERT INTO notes (text) VALUES (?)", "hello"
end

# a read: one snapshot for all of its statements; returns the block's value
count = database.read do |transaction|
  transaction.query_one("SELECT count(*) FROM notes", as: Int64)
end

# on shutdown: checkpoints the WAL into the file and deletes it; reads and writes raise afterwards.
# Required: the connections stay open until then.
database.close
```

## The database

`Database.new(path)` opens the file at *path*, creating it and its directory if missing, or `":memory:"` for a database in memory on a single connection. Its options are named:

```crystal
Radbas::SQLite::Database.new("./data/app.db",
  pool_size: 16,              # read connections, by default twice the threads
  mmap_size: 1_i64 << 30,     # bytes of the file read through memory, 0 for none
  synchronous: :normal,       # or :full, see "Durability"
  checkpoints: true,          # false leaves the checkpoints to SQLite, see "Checkpoints"
  optimize_interval: 1.minute # how often the statistics are brought up to date after writes
)
```

A file database has one connection for writes and a pool of *pool_size* for reads, all of them kept open: a connection that closes and opens again parses the schema anew and takes file locks that others wait for. They are opened with:

- `journal_mode=wal`, so readers never wait for the writer, with `synchronous=normal` unless `synchronous: :full`
- `busy_timeout=5000` and `foreign_keys=on`
- `query_only=on` for the readers, so a write in a `#read` fails at once
- `mmap_size` of 1 GiB (`mmap_size:`), so pages are read from memory shared by all connections
- no mutex of SQLite's own (`SQLITE_OPEN_NOMUTEX`), as only one fiber at a time uses a connection: the one in whose transaction it is
- SQLite's memory statistics turned off for the process. They take one mutex for every allocation of every connection, which halved the throughput of concurrent readers.

## Statements

A transaction runs its statements on the connection that it holds, and only inside its block and in the fiber that started it: afterwards the connection serves another fiber, maybe on another thread. Used outside of either, it raises `MisuseError` instead.

```crystal
record Note, id : Int64, text : String

def note(row : Radbas::SQLite::Row) : Note
  Note.new(row.read(Int64), row.read(String))
end

database.write do |transaction|
  transaction.exec("UPDATE notes SET text = ? WHERE id = ?", "hi", 1) # => rows changed, 0 for e.g. CREATE TABLE
  transaction.last_insert_id                                         # => rowid of the last INSERT

  transaction.query_one("SELECT text FROM notes WHERE id = ?", 1, as: String)  # raises NoRowsError if none
  transaction.query_one?("SELECT text FROM notes WHERE id = ?", 1, as: String) # nil if none
  transaction.query_all("SELECT id, text FROM notes", as: {Int64, String})     # Array({Int64, String})
  transaction.scalar("SELECT count(*) FROM notes")                             # Int64 | Float64 | String | Bytes | Nil

  # the same with a block that maps each row, e.g. to a record
  transaction.query_one("SELECT id, text FROM notes WHERE id = ?", 1) { |row| Note.new(row.read(Int64), row.read(String)) }
  transaction.query_one?("SELECT id, text FROM notes WHERE id = ?", 1, &->note(Radbas::SQLite::Row))
  transaction.query_all("SELECT id, text FROM notes", &->note(Radbas::SQLite::Row)) # Array(Note)

  transaction.query("SELECT id, text, tag FROM notes") do |row|
    row.read(Int64)          # the next column, here the first
    row.read(String)         # the next column, here the second
    row.read(String, 1)      # a column by its index
    row.read(String?, "tag") # a column by its name, nil for NULL
  end

  transaction.exec_script(File.read("schema.sql")) # every statement of a script, without arguments
end
```

Arguments are `Nil`, `Bool`, integers, floats, `String`, `Bytes` and `Time`; another type doesn't compile. Their number must match the parameters', and `#exec` and the queries refuse SQL with more than one statement, which SQLite would ignore after the first: run those with `#exec_script`.

A query built at runtime, e.g. with optional filters, passes its arguments as a list in `args:`, often an `Array(Radbas::SQLite::Argument)`, instead of one by one:

```crystal
conditions = [] of String
args = [] of Radbas::SQLite::Argument
if status
  conditions << "status = ?"
  args << status
end
args << limit
where = conditions.empty? ? "" : "WHERE #{conditions.join(" AND ")}"
transaction.query_all("SELECT id FROM orders #{where} ORDER BY id LIMIT ?", args: args, as: Int64)
```

`Row#read` without an index reads the next column, so a mapper lists its reads in the order of the `SELECT`. Each row starts at the first column; a read by index or by name leaves the next column as it is, and a tuple reads as many next columns as it has types.

Reads are strict about the type SQLite stores: `TEXT` read as `Int64` raises `ColumnTypeError` instead of being converted, and so does `NULL` read as a type that isn't nilable. Only floats read `INTEGER` values too, and an integer that doesn't fit the type read raises `OverflowError`. A `Row` is valid only inside its block: once its query moves on to the next row or ends, reading it raises `MisuseError` instead of reading another row or freed memory.

Each statement is prepared once per connection and cached by its SQL, up to 100 of them: pass values as arguments instead of writing them into the SQL. Its bindings are never cleared, which would make SQLite prepare a statement whose plan depends on a parameter again for each run, e.g. one with `LIMIT ?`. It runs to its end in the call that runs it and is reset in any case, also when a step fails, so a failed statement never stays active and holds a read snapshot or blocks `COMMIT`. A query may run another query inside its rows, even the same SQL.

SQLite's errors are `Radbas::SQLite::Error`s with the SQL, the primary `code` and the `extended_code`, e.g. 2067 for `SQLITE_CONSTRAINT_UNIQUE`. `BusyError` (`SQLITE_BUSY`, `SQLITE_LOCKED`) and `ConstraintError` are subclasses to rescue. `MisuseError` (`SQLITE_MISUSE`) is a mistake in the program, not in the data: a database used after `#close`, a `#write` inside a `#read`, `#optimize` or `#close` inside a transaction, or a transaction or row used outside of its block. `ArgumentError` is a wrong argument, e.g. a number of arguments other than the parameters'.

## Transactions

`#write` starts with `BEGIN IMMEDIATE`, not with crystal-db's deferred `BEGIN`: in WAL mode, a deferred transaction that reads and then writes fails with `SQLITE_BUSY` at once, and `busy_timeout` doesn't help. Writes of the process also take a fiber-aware lock first, so they queue as fibers instead of blocking threads in SQLite's busy handler.

The transaction of the current fiber is remembered, so code that runs in one can call `#read` and `#write` again without knowing it:

```crystal
database.write do |transaction|
  transaction.exec "INSERT INTO orders (id) VALUES (?)", 42

  # a read joins the transaction, and sees its writes
  database.read { |same| same.scalar("SELECT count(*) FROM orders") }

  # a write is a savepoint, which rolls back alone when its block raises
  begin
    database.write do |savepoint|
      savepoint.exec "INSERT INTO audit (order_id) VALUES (?)", 42
      raise "rolls back the audit entry only"
    end
  rescue
  end
end

database.current # => nil, outside of a transaction
```

A transaction commits when its block ends, also by `next`, `break` or `return`, and rolls back when it raises. A `#write` inside a `#read` raises `MisuseError`: start the write first. A fiber spawned inside a transaction doesn't share it: its `#read` and `#write` start transactions of their own.

A connection that a failed `ROLLBACK` left inside its transaction is closed and replaced instead of handed out again. If the replacement fails to open, the old connection stays, and its next use tries again, so the pool never shrinks.

## Checkpoints

SQLite checkpoints the WAL into the file inside the commit that takes the WAL past 1,000 pages, which syncs the file twice. Under busy readers, the WAL rarely starts over, and then every commit checkpoints: one writer next to 8 readers got 40 writes/s.

So a file database turns SQLite's checkpoints off and checkpoints on a thread of the shard, one for all databases of the process, after a commit and at most every 100 ms, without waiting for anybody. It sleeps while nothing is written. Once the WAL holds 64 MiB, it restarts the WAL under the write lock. It also runs `PRAGMA optimize` at most every minute (`optimize_interval:`) after writes, so the query planner has statistics for tables filled after the start. `Database#optimize` runs it now, e.g. after a migration, but not inside a transaction. Both run it on the write connection, and only if it finds a table to analyze, with the time limit that SQLite sets for it. SQLite loads the statistics with the schema, and an analysis doesn't change the schema version once the tables of statistics exist, so an open connection would go on planning with the statistics it had: after an analysis, each reader is opened anew before it is next handed out. An analysis by another process reaches only the connections that open after it.

Pass `checkpoints: false` to leave the checkpoints to SQLite.

## Durability

With `synchronous: :normal`, the default, a commit is written to the WAL but synced to the disk only by the next checkpoint. A crash of the program loses nothing, but a crash of the OS or a power loss may roll back the last commits, never into a corrupt file. With `synchronous: :full`, each commit syncs the WAL before it returns and survives a power loss, at the cost of a sync per write. Writes run one at a time, so they wait for each other's syncs: on a laptop's NVMe, whose sync takes 20 ms, one-row writes went from 55,000 to 80,000 a second down to 49, with one writing fiber or eight. A disk that syncs faster does better. Under `:full`, group changes into fewer writes.

## Migrations

`Migrator` runs SQL scripts that a database lacks and keeps its version in `PRAGMA user_version`. Scripts are only ever appended: the position of a script is its version.

```crystal
MIGRATIONS = Radbas::SQLite::Migrator.new([
  {{ read_file("#{__DIR__}/migrations/001_initial.sql") }},
  {{ read_file("#{__DIR__}/migrations/002_tags.sql") }},
])

# in a write, so that a failing script leaves the database as it was
database.write { |transaction| MIGRATIONS.run(transaction) }
```

`#run` and `#check` raise a `NewerVersionError` for a database that a newer program migrated, and `#check` raises an `OutdatedVersionError` for one that lacks migrations. Both are `VersionError`s with the `current` and `latest` version.

## Times

`Time` arguments are stored, and `Row#read(Time)` reads, the form of `TIME_FORMAT`. `Radbas::SQLite.format_time(time)` writes a time as RFC 3339 in UTC with milliseconds, `2026-12-01T09:30:00.123Z`, the form of `TIME_FORMAT`. All times have the same length, so string order is time order, and a `TEXT` column of times can be compared and indexed as it is. SQLite writes the same form with `strftime('%Y-%m-%dT%H:%M:%fZ')`. `parse_time` reads it, and `truncate_time` drops what it can't hold.

## Why not crystal-db

This library ran on crystal-db and crystal-sqlite3 before, and its benchmark failed now and then with `cannot start a transaction within a transaction`. The cause is [crystal-sqlite3#115](https://github.com/crystal-lang/crystal-sqlite3/issues/115): a statement whose step fails isn't reset, so it stays active, holds its read snapshot and makes the next `COMMIT` fail, and the connection goes back to the pool inside its transaction. Other open issues come from the same design:

- crystal-db's pool takes a mutex and updates a set for every checkout and release, so 32 readers of one row on 8 threads got 2.9 times the reads of one, against 4.5 times here
- every distinct SQL string stays prepared until its connection closes ([crystal-db#114](https://github.com/crystal-lang/crystal-db/issues/114))
- a query inside the rows of a query on the same connection crashes ([crystal-sqlite3#70](https://github.com/crystal-lang/crystal-sqlite3/issues/70))
- errors lose SQLite's extended code ([crystal-sqlite3#66](https://github.com/crystal-lang/crystal-sqlite3/issues/66)), and failing to open becomes a `DB::ConnectionRefused` without SQLite's message
- a result set is a cursor whose rows need `move_next` first

Here, every statement runs inside a `#read` or `#write`, a query yields one `Row` per step, statements are always reset, the cache is bounded, and the pool is a channel of connections. Results of crystal-db with the same pragmas and pool are in [bench/RESULTS.md](bench/RESULTS.md).

## Development

```sh
shards install
mkdir -p bin && crystal build -o bin/ameba lib/ameba/bin/ameba.cr

crystal spec
crystal run test/leak_check.cr # SQLite's memory, file descriptors and threads after close, Linux only
crystal tool format --check
bin/ameba
crystal docs
```

`bench/bench.cr` measures what the transactions cost and what each tuning above buys, on a database it seeds under `data/`. `bench/baseline.cr` runs the same reads through crystal-db and crystal-sqlite3, a development dependency, on that database. [bench/RESULTS.md](bench/RESULTS.md) holds a run:

```sh
crystal run --release bench/bench.cr -- [rows] [database path]
crystal run --release bench/baseline.cr -- [rows] [database path]
```

## Contributing

1. Fork it (<https://github.com/radbas/sqlite.cr/fork>)
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create a new Pull Request

## Contributors

- [Johannes Rabausch](https://github.com/jrabausch) - creator and maintainer
