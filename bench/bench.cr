# Measures what the library costs and what each of its tunings buys, with plain SQL on a file
# database seeded with orders. The README and the doc comments of `Database` and `Checkpointer`
# quote what the tunings bought in the application they came from; this checks them in the library
# alone. `baseline.cr` runs the same reads through crystal-db and crystal-sqlite3.
#
#   crystal run --release bench/bench.cr -- [rows] [database path]
#
# The database file (default `data/bench.db`, 100,000 rows) is deleted and seeded anew on every
# run. Keep it off a tmpfs such as /tmp, where syncs and reads cost nothing.
#
# `BENCH_ONLY` runs only the sections it lists, e.g. `BENCH_ONLY=planner,mmap`, see `Bench.run`.
# `BENCH_SECONDS` is how long each concurrent run lasts (default 5). `BENCH_MEMSTATUS=1` keeps
# SQLite's memory statistics on, which the library turns off for the process: compare
# `BENCH_ONLY=concurrency` with and without it.
require "./support"

@[Link("sqlite3")]
lib LibBench
  fun initialize = sqlite3_initialize : Int32
end

# The shard turns the statistics off where it is required, which SQLite refuses once it is
# initialized: initialized before, it keeps them on.
LibBench.initialize if ENV["BENCH_MEMSTATUS"]? == "1"

require "../src/radbas-sqlite"

lib Radbas::SQLite::LibSQLite
  fun memory_used = sqlite3_memory_used : Int64
end

module Bench
  alias Database = Radbas::SQLite::Database

  # Opens the bench's database, with the options of `Database.new`, and closes it after the block.
  # The statistics are brought up to date only by `Database#optimize`.
  def self.open(**options, &)
    database = Database.new(BENCH_PATH, **options.merge(optimize_interval: 1.hour))
    begin
      yield database
    ensure
      database.close
    end
  end

  # Deletes the database and inserts *BENCH_ROWS* orders, in writes of 10,000.
  def self.seed : Nil
    {BENCH_PATH, "#{BENCH_PATH}-wal", "#{BENCH_PATH}-shm"}.each { |file| File.delete?(file) }
    random = Random.new(42)
    open do |database|
      database.write(&.exec_script(SCHEMA))
      (1..BENCH_ROWS).each_slice(10_000) do |slice|
        database.write do |transaction|
          slice.each { |index| transaction.exec INSERT, *order(index, random) }
        end
      end
    end
  end

  # How SQLite runs *sql*, e.g. `SEARCH orders USING INDEX orders_status (status=?)`.
  def self.plan(database : Database, sql : String) : String
    database.read(&.query_all("EXPLAIN QUERY PLAN #{sql}", as: {Int64, Int64, Int64, String}))
      .join("; ", &.[3])
  end

  def self.read_row(database : Database) : Random -> Nil
    ->(random : Random) do
      database.read(&.query_one(ROW, random.rand(1..BENCH_ROWS), as: String))
      nil
    end
  end

  def self.read_page(database : Database) : Random -> Nil
    ->(random : Random) do
      database.read(&.query_one(PAGE, random.rand(1..BENCH_ROWS), as: String))
      nil
    end
  end

  def self.insert(database : Database) : -> Nil
    random = Random.new(7)
    -> do
      database.write(&.exec(INSERT, *order(BENCH_ROWS + 1, random)))
      nil
    end
  end

  def self.run : Nil
    seconds = Time.measure { seed }.total_seconds
    version = String.new(Radbas::SQLite::LibSQLite.libversion)
    memory = open { Radbas::SQLite::LibSQLite.memory_used }
    puts "radbas-sqlite bench: #{BENCH_ROWS} rows, #{Fiber::ExecutionContext.default.capacity} threads, " \
         "#{BENCH_PATH} (#{(File.size(BENCH_PATH) / 1_000_000).round(1)} MB), SQLite #{version}, " \
         "memory statistics #{memory > 0 ? "on" : "off"}, seeded in #{seconds.round(1)} s"

    # first, while the file has no statistics
    if section?("planner")
      heading "planner statistics"
      open do |database|
        frequent = plan(database, FREQUENT)
        measure("status = paid (80%) sorted by due, 50 rows: no statistics", 20) do
          database.read(&.query_all(FREQUENT, as: Int64))
        end
        database.optimize
        measure("the same after Database#optimize", 200) do
          database.read(&.query_all(FREQUENT, as: Int64))
        end
        puts "  plan without statistics: #{frequent}"
        puts "  plan with statistics:    #{plan(database, FREQUENT)}"
      end
    else
      open(&.optimize)
    end

    if section?("transactions")
      heading "transactions, one fiber"
      open do |database|
        random = Random.new(1)
        id = -> { random.rand(1..BENCH_ROWS) }
        measure("empty read", 5000) { database.read { } }
        measure("empty write", 5000) { database.write { } }
        measure("read one row", 5000) { database.read(&.query_one(ROW, id.call, as: String)) }
        measure("read 50 rows as JSON", 1000) { database.read(&.query_one(PAGE, id.call, as: String)) }
        measure("write: insert one row", 5000) { database.write(&.exec(INSERT, *order(BENCH_ROWS + 1, random))) }
        measure("write: update one row", 5000) { database.write(&.exec(UPDATE, random.rand(1_000_000), id.call)) }
        measure("write: insert, and update in a savepoint", 5000) do
          database.write do |transaction|
            transaction.exec INSERT, *order(BENCH_ROWS + 1, random)
            database.write(&.exec(UPDATE, random.rand(1_000_000), id.call))
          end
        end
        measure("write: update, and read one row in a joined read", 5000) do
          database.write do |transaction|
            transaction.exec UPDATE, random.rand(1_000_000), id.call
            database.read(&.query_one(ROW, id.call, as: String))
          end
        end
      end
    end

    if section?("mmap")
      heading "memory map"
      {"mmap 1 GiB" => Database::DEFAULT_MMAP_SIZE, "no mmap" => 0_i64}.each do |name, size|
        open(mmap_size: size, checkpoints: false) do |database|
          measure("full scan, sum of a JSON value: #{name}", 20) { database.read(&.scalar(SCAN)) }
          measure("open (10%) sorted by a JSON value, 50 rows: #{name}", 50) do
            database.read(&.query_all(SORT, as: Int64))
          end
        end
      end
    end

    if section?("concurrency")
      heading "concurrency, #{BENCH_SECONDS} s each"
      open do |database|
        [1, 8, 32].each { |readers| concurrent("rows", readers, read_row(database)) }
        [1, 8, 32].each { |readers| concurrent("pages of 50", readers, read_page(database)) }
      end
      {"Checkpointer" => true, "SQLite checkpoints" => false}.each do |name, checkpoints|
        open(checkpoints: checkpoints) do |database|
          [1, 8].each { |readers| concurrent("pages + writer, #{name}", readers, read_page(database), insert(database)) }
        end
      end
    end
  end
end

Bench.run
