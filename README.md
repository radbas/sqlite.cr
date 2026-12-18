# SQLite.cr

[![CI](https://github.com/radbas/sqlite.cr/actions/workflows/ci.yml/badge.svg)](https://github.com/radbas/sqlite.cr/actions/workflows/ci.yml)

SQLite for production use in Crystal: a database opened for many readers and one writer, transactions that don't fail with `SQLITE_BUSY`, nested transactions as savepoints, WAL checkpoints away from the commits, and migrations in `PRAGMA user_version`.

It needs Crystal 1.22 or later and SQLite 3.45 or later. Its only dependency is [crystal-sqlite3](https://github.com/crystal-lang/crystal-sqlite3), and it hands out the [crystal-db](https://github.com/crystal-lang/crystal-db) types that come with it (`DB::Database`, `DB::Connection`).

## Installation

1. Add the dependency to your `shard.yml`:

   ```yaml
   dependencies:
     radbas-sqlite:
       github: radbas/sqlite.cr
       version: ~> 0.1
   ```

2. Run `shards install`

## Usage

```crystal
require "radbas-sqlite"

database = Radbas::SQLite::Database.new("./data/app.db")

# a write: commits when the block returns, rolls back when it raises
database.write do |transaction|
  transaction.connection.exec "INSERT INTO notes (text) VALUES (?)", "hello"
end

# a read: one snapshot for all of its statements; returns the block's value
count = database.read do |transaction|
  transaction.connection.scalar("SELECT count(*) FROM notes").as(Int64)
end

# on shutdown: checkpoints the WAL into the file and deletes it
database.close
```

## The database

`Database.new(path, pool_size)` opens the file at *path*, creating it and its directory if missing, or `":memory:"` for a database in memory on a single connection. A file database is opened with:

- `journal_mode=wal`, so readers never wait for the writer, with `synchronous=normal`
- `busy_timeout=5000` and `foreign_keys=on`
- a pool that keeps all of its *pool_size* connections open (by default twice the threads): a connection that closes and opens again parses the schema anew and takes file locks that others wait for
- `mmap_size` of 1 GiB (`mmap_size:`), so pages are read from memory shared by all connections
- SQLite's memory statistics turned off for the process. They take one mutex for every allocation of every connection, which halved the throughput of concurrent readers.

`Database#db` is the crystal-db database, for what this library doesn't offer. Its transactions don't take the write lock.

## Transactions

`#write` starts with `BEGIN IMMEDIATE`, not with crystal-db's deferred `BEGIN`: in WAL mode, a deferred transaction that reads and then writes fails with `SQLITE_BUSY` at once, and `busy_timeout` doesn't help. Writes of the process also take a fiber-aware lock first, so they queue as fibers instead of blocking threads in SQLite's busy handler.

The transaction of the current fiber is remembered, so code that runs in one can call `#read` and `#write` again without knowing it:

```crystal
database.write do |transaction|
  transaction.connection.exec "INSERT INTO orders (id) VALUES (?)", 42

  # a read joins the transaction, and sees its writes
  database.read { |same| same.connection.scalar("SELECT count(*) FROM orders") }

  # a write is a savepoint, which rolls back alone when its block raises
  begin
    database.write do |savepoint|
      savepoint.connection.exec "INSERT INTO audit (order_id) VALUES (?)", 42
      raise "rolls back the audit entry only"
    end
  rescue
  end
end

database.current # => nil, outside of a transaction
```

A `#write` inside a `#read` raises `ArgumentError`: start the write first.

## Checkpoints

SQLite checkpoints the WAL into the file inside the commit that takes the WAL past 1,000 pages, which syncs the file twice. Under busy readers, the WAL rarely starts over, and then every commit checkpoints: one writer next to 8 readers got 40 writes/s.

So a file database turns SQLite's checkpoints off and checkpoints on a thread of its own, every 100 ms after a commit, without waiting for anybody. Once the WAL holds 64 MiB, it restarts the WAL under the write lock. It also runs `PRAGMA optimize` at most every minute (`optimize_interval:`) after writes, so the query planner has statistics for tables filled after the start. `Database#optimize` runs it now, e.g. after a migration.

Pass `checkpoints: false` to leave the checkpoints to SQLite.

## Migrations

`Migrator` runs SQL scripts that a database lacks and keeps its version in `PRAGMA user_version`. Scripts are only ever appended: the position of a script is its version.

```crystal
MIGRATIONS = Radbas::SQLite::Migrator.new([
  {{ read_file("#{__DIR__}/migrations/001_initial.sql") }},
  {{ read_file("#{__DIR__}/migrations/002_tags.sql") }},
])

# in a write, so that a failing script leaves the database as it was
database.write { |transaction| MIGRATIONS.run(transaction.connection) }
```

`#run` and `#check` raise a `NewerVersionError` for a database that a newer program migrated, and `#check` raises an `OutdatedVersionError` for one that lacks migrations. Both are `VersionError`s with the `current` and `latest` version.

`Radbas::SQLite.exec_script(connection, script)` runs every statement of a script; `DB::Connection#exec` runs only the first one.

## Times

`Radbas::SQLite.format_time(time)` writes a time as RFC 3339 in UTC with milliseconds, `2026-12-01T09:30:00.123Z`, the form of `TIME_FORMAT`. All times have the same length, so string order is time order, and a `TEXT` column of times can be compared and indexed as it is. SQLite writes the same form with `strftime('%Y-%m-%dT%H:%M:%fZ')`. `parse_time` reads it, and `truncate_time` drops what it can't hold.

## Development

```sh
shards install
mkdir -p bin && crystal build -o bin/ameba lib/ameba/bin/ameba.cr

crystal spec
crystal tool format --check
bin/ameba
crystal docs
```

`bench/bench.cr` measures what the transactions cost and what each tuning above buys, on a database it seeds under `data/`; [bench/RESULTS.md](bench/RESULTS.md) holds a run:

```sh
crystal run --release bench/bench.cr -- [rows] [database path]
```

## Contributing

1. Fork it (<https://github.com/radbas/sqlite.cr/fork>)
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create a new Pull Request

## Contributors

- [Johannes Rabausch](https://github.com/jrabausch) - creator and maintainer
