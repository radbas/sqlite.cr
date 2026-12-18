# Runs the reads of `bench.cr` through crystal-db and crystal-sqlite3, which this shard used before
# it bound to SQLite on its own, on the database that `bench.cr` seeded: run that first.
#
#   crystal run --release bench/baseline.cr -- [rows] [database path]
#
# The pool is set up as this shard's `Database` was on crystal-db: every connection kept open,
# the same pragmas, SQLite's memory statistics off, and each read in `BEGIN DEFERRED` and
# `COMMIT`. `BENCH_ONLY` and `BENCH_SECONDS` work as in `bench.cr`.
require "./support"
require "sqlite3"

lib LibSQLite3
  fun config = sqlite3_config(op : Int32, ...) : Int32
end

# before the first connection, as `Radbas::SQLite::Connection` does: 9 is SQLITE_CONFIG_MEMSTATUS
LibSQLite3.config(9, 0)

module Baseline
  POOL_SIZE = Fiber::ExecutionContext.default_workers_count * 2
  URL       = "sqlite3:#{BENCH_PATH}?journal_mode=wal&synchronous=normal&busy_timeout=5000&foreign_keys=on" \
              "&wal_autocheckpoint=0&max_pool_size=#{POOL_SIZE}&max_idle_pool_size=#{POOL_SIZE}"

  # Opens the database, with all connections kept open, and closes it after the block.
  # `DB::Database#close` of crystal-db 0.15 closes only every other connection: close them one by
  # one first.
  def self.open(&)
    db = DB.open(URL)
    db.setup_connection(&.exec("PRAGMA mmap_size=#{1_i64 << 30}"))
    begin
      yield db
    ensure
      connections = [] of DB::Connection
      db.pool.each_resource { |connection| connections << connection }
      connections.each(&.close)
      db.close
    end
  end

  # *sql* with an id in a read transaction, as `Database#read` ran it.
  def self.read(db : DB::Database, sql : String) : Random -> Nil
    ->(random : Random) do
      db.using_connection do |connection|
        connection.exec "BEGIN DEFERRED"
        connection.query_one(sql, random.rand(1..BENCH_ROWS), as: String)
        connection.exec "COMMIT"
      end
      nil
    end
  end

  def self.run : Nil
    raise "#{BENCH_PATH} is missing: run bench/bench.cr first" unless File.exists?(BENCH_PATH)
    version = open(&.scalar("SELECT sqlite_version()"))
    puts "crystal-db and crystal-sqlite3 #{SQLite3::VERSION} baseline: #{BENCH_ROWS} rows, " \
         "#{Fiber::ExecutionContext.default.capacity} threads, #{BENCH_PATH}, SQLite #{version}"

    if Bench.section?("transactions")
      Bench.heading "transactions, one fiber"
      open do |db|
        random = Random.new(1)
        row = read(db, Bench::ROW)
        page = read(db, Bench::PAGE)
        Bench.measure("one row, outside of a transaction", 5000) do
          db.query_one(Bench::ROW, random.rand(1..BENCH_ROWS), as: String)
        end
        Bench.measure("read one row", 5000) { row.call(random) }
        Bench.measure("read 50 rows as JSON", 1000) { page.call(random) }
      end
    end

    if Bench.section?("concurrency")
      Bench.heading "concurrency, #{BENCH_SECONDS} s each"
      open do |db|
        [1, 8, 32].each { |readers| Bench.concurrent("rows", readers, read(db, Bench::ROW)) }
        [1, 8, 32].each { |readers| Bench.concurrent("pages of 50", readers, read(db, Bench::PAGE)) }
      end
    end
  end
end

Baseline.run
