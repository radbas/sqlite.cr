# Measures what the library costs and what each of its tunings buys, with plain SQL on a file
# database seeded with orders. The README and the doc comments of `Database` and `Checkpointer`
# quote what the tunings bought in the application they came from; this checks them in the library
# alone.
#
#   crystal run --release bench/bench.cr -- [rows] [database path]
#
# The database file (default `data/bench.db`, 100,000 rows) is deleted and seeded anew on every
# run. Keep it off a tmpfs such as /tmp, where syncs and reads cost nothing.
#
# `BENCH_ONLY` runs only the sections it lists, e.g. `BENCH_ONLY=planner,mmap`, see `Bench.run`.
# `BENCH_SECONDS` is how long each concurrent run lasts (default 5). `BENCH_MEMSTATUS=1` keeps
# SQLite's memory statistics on, which `Database` turns off for the process: compare
# `BENCH_ONLY=concurrency` with and without it.
require "json"
require "../src/radbas-sqlite"

lib LibSQLite3
  fun memory_used = sqlite3_memory_used : Int64
end

BENCH_ROWS    = (ARGV[0]? || "100000").to_i
BENCH_PATH    = ARGV[1]? || "data/bench.db"
BENCH_SECONDS = (ENV["BENCH_SECONDS"]? || "5").to_i

# SQLite takes the setting when it initializes, at the first connection of the process: one opened
# before any `Database` leaves the statistics on.
DB.connect("sqlite3::memory:").close if ENV["BENCH_MEMSTATUS"]? == "1"

Fiber::ExecutionContext.default.resize(Fiber::ExecutionContext.default_workers_count)

module Bench
  alias Database = Radbas::SQLite::Database

  SCHEMA = <<-SQL
    CREATE TABLE orders (
      id INTEGER PRIMARY KEY,
      status TEXT NOT NULL,
      due TEXT,
      total INTEGER NOT NULL,
      data TEXT NOT NULL
    );
    CREATE INDEX orders_status ON orders (status);
    CREATE INDEX orders_due ON orders (due);
    SQL

  INSERT = "INSERT INTO orders (status, due, total, data) VALUES (?, ?, ?, ?)"
  UPDATE = "UPDATE orders SET total = ? WHERE id = ?"
  # one row by its id
  ROW = "SELECT data FROM orders WHERE id = ?"
  # 50 rows from an id on, as one JSON array that SQLite builds, as an API would hand them out
  PAGE = "SELECT json_group_array(json_set(data, '$.id', id)) " \
         "FROM (SELECT id, data FROM orders WHERE id >= ? ORDER BY id LIMIT 50)"
  # a frequent value (80%) sorted by another indexed column
  FREQUENT = "SELECT id FROM orders WHERE status = 'paid' ORDER BY due LIMIT 50"
  SCAN     = "SELECT sum(data ->> '$.total') FROM orders"
  # the open orders (10%) sorted by a value of their JSON
  SORT = "SELECT id FROM orders WHERE status = 'open' ORDER BY data ->> '$.total' LIMIT 50"

  FIRST_DAY = Time.utc(2020, 1, 1)
  TAGS      = (0...20).map { |index| "t#{index}" }

  # The columns of the order *index*: one in ten is open, one in ten cancelled, the rest paid; one
  # in five has no due date.
  def self.order(index : Int32, random : Random) : {String, String?, Int64, String}
    status = index % 10 == 0 ? "open" : index % 10 == 1 ? "cancelled" : "paid"
    due = (FIRST_DAY + (index % 2000).days).to_s("%F") unless index % 5 == 0
    total = random.rand(1_000_000).to_i64
    data = JSON.build do |json|
      json.object do
        json.field "number", index
        json.field "status", status
        json.field "due", due
        json.field "total", total
        json.field "customer", "customer #{random.rand(1000)}"
        json.field "tags", TAGS.sample(3, random)
        json.field "note", "order #{index}: " + "lorem ipsum dolor sit amet " * 3
      end
    end
    {status, due, total, data}
  end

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
      database.write { |transaction| Radbas::SQLite.exec_script(transaction.connection, SCHEMA) }
      (1..BENCH_ROWS).each_slice(10_000) do |slice|
        database.write do |transaction|
          slice.each { |index| transaction.connection.exec INSERT, *order(index, random) }
        end
      end
    end
  end

  # Prints the median and the 95th percentile of *runs* calls of the block, after 3 to warm up.
  def self.measure(label : String, runs : Int32, &) : Nil
    3.times { yield }
    times = Array.new(runs) { Time.measure { yield }.total_milliseconds }.sort!
    report(label, runs, times)
  end

  def self.report(label : String, runs : Int32, times : Array(Float64)) : Nil
    return puts "%-64s %7d %10s" % {label, runs, "none"} if times.empty?
    median = times[times.size // 2]
    p95 = times[Math.min(times.size - 1, (times.size * 0.95).to_i)]
    puts "%-64s %7d %10.3f %10.3f %10.0f" % {label, runs, median, p95, 1000 / median}
  end

  # Whether to run the section *name*: all of them, unless `BENCH_ONLY` lists some.
  def self.section?(name : String) : Bool
    ENV["BENCH_ONLY"]?.presence.try(&.split(',').map(&.strip).includes?(name)) != false
  end

  def self.heading(title : String) : Nil
    puts
    puts "== #{title}"
    puts "%-64s %7s %10s %10s %10s" % {"", "runs", "median ms", "p95 ms", "per s"}
  end

  # How SQLite runs *sql*, e.g. `SEARCH orders USING INDEX orders_status (status=?)`.
  def self.plan(database : Database, sql : String) : String
    database.read(&.connection.query_all("EXPLAIN QUERY PLAN #{sql}", as: {Int64, Int64, Int64, String}))
      .join("; ", &.[3])
  end

  # *readers* fibers call *read* for `BENCH_SECONDS`, each with a random of its own, and with
  # *write* one more fiber calls it meanwhile.
  def self.concurrent(label : String, readers : Int32, read : Random -> Nil, write : (-> Nil)? = nil) : Nil
    deadline = Time.instant + BENCH_SECONDS.seconds
    done = Channel(Array(Float64)).new
    readers.times do |reader|
      spawn do
        random = Random.new(reader)
        times = [] of Float64
        begin
          while Time.instant < deadline
            times << Time.measure { read.call(random) }.total_milliseconds
          end
        rescue error
          # report instead of leaving the main fiber waiting for this one forever
          STDERR.puts "#{label}: reader failed: #{error.class}: #{error.message}"
        end
        done.send(times)
      end
    end
    writes = write.try { |writer| writer(label, writer, deadline) }
    reads = Array.new(readers) { done.receive }.flatten.sort!
    report("#{label}, #{readers} readers: reads (#{(reads.size / BENCH_SECONDS).round.to_i}/s)", reads.size, reads)
    return unless writes
    written = writes.receive.sort!
    report("#{label}, #{readers} readers: writes (#{(written.size / BENCH_SECONDS).round.to_i}/s)", written.size, written)
  end

  private def self.writer(label : String, write : -> Nil, deadline : Time::Instant) : Channel(Array(Float64))
    writes = Channel(Array(Float64)).new
    spawn do
      times = [] of Float64
      begin
        while Time.instant < deadline
          times << Time.measure { write.call }.total_milliseconds
        end
      rescue error
        STDERR.puts "#{label}: writer failed: #{error.class}: #{error.message}"
      end
      writes.send(times)
    end
    writes
  end

  def self.read_row(database : Database) : Random -> Nil
    ->(random : Random) do
      database.read(&.connection.query_one(ROW, random.rand(1..BENCH_ROWS), as: String))
      nil
    end
  end

  def self.read_page(database : Database) : Random -> Nil
    ->(random : Random) do
      database.read(&.connection.query_one(PAGE, random.rand(1..BENCH_ROWS), as: String))
      nil
    end
  end

  def self.insert(database : Database) : -> Nil
    random = Random.new(7)
    -> do
      database.write(&.connection.exec(INSERT, *order(BENCH_ROWS + 1, random)))
      nil
    end
  end

  def self.run : Nil
    seconds = Time.measure { seed }.total_seconds
    version, memory = open do |database|
      {database.read(&.connection.scalar("SELECT sqlite_version()").as(String)), LibSQLite3.memory_used}
    end
    puts "radbas-sqlite bench: #{BENCH_ROWS} rows, #{Fiber::ExecutionContext.default.capacity} threads, " \
         "#{BENCH_PATH} (#{(File.size(BENCH_PATH) / 1_000_000).round(1)} MB), SQLite #{version}, " \
         "memory statistics #{memory > 0 ? "on" : "off"}, seeded in #{seconds.round(1)} s"

    # first, while the file has no statistics
    if section?("planner")
      heading "planner statistics"
      open do |database|
        frequent = plan(database, FREQUENT)
        measure("status = paid (80%) sorted by due, 50 rows: no statistics", 20) do
          database.read(&.connection.query_all(FREQUENT, as: Int64))
        end
        database.optimize
        measure("the same after Database#optimize", 200) do
          database.read(&.connection.query_all(FREQUENT, as: Int64))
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
        measure("crystal-db: one row, outside of a transaction", 5000) { database.db.query_one(ROW, id.call, as: String) }
        measure("read one row", 5000) { database.read(&.connection.query_one(ROW, id.call, as: String)) }
        measure("read 50 rows as JSON", 1000) { database.read(&.connection.query_one(PAGE, id.call, as: String)) }
        measure("write: insert one row", 5000) { database.write(&.connection.exec(INSERT, *order(BENCH_ROWS + 1, random))) }
        measure("write: update one row", 5000) { database.write(&.connection.exec(UPDATE, random.rand(1_000_000), id.call)) }
        measure("write: insert, and update in a savepoint", 5000) do
          database.write do |transaction|
            transaction.connection.exec INSERT, *order(BENCH_ROWS + 1, random)
            database.write(&.connection.exec(UPDATE, random.rand(1_000_000), id.call))
          end
        end
        measure("write: update, and read one row in a joined read", 5000) do
          database.write do |transaction|
            transaction.connection.exec UPDATE, random.rand(1_000_000), id.call
            database.read(&.connection.query_one(ROW, id.call, as: String))
          end
        end
      end
    end

    if section?("mmap")
      heading "memory map"
      {"mmap 1 GiB" => Database::DEFAULT_MMAP_SIZE, "no mmap" => 0_i64}.each do |name, size|
        open(mmap_size: size, checkpoints: false) do |database|
          measure("full scan, sum of a JSON value: #{name}", 20) { database.read(&.connection.scalar(SCAN)) }
          measure("open (10%) sorted by a JSON value, 50 rows: #{name}", 50) do
            database.read(&.connection.query_all(SORT, as: Int64))
          end
        end
      end
    end

    if section?("concurrency")
      heading "concurrency, #{BENCH_SECONDS} s each"
      open do |database|
        [1, 8, 32].each { |readers| concurrent("rows", readers, read_row(database)) }
        crystal_db = ->(random : Random) do
          database.db.query_one(ROW, random.rand(1..BENCH_ROWS), as: String)
          nil
        end
        [1, 8, 32].each { |readers| concurrent("rows, crystal-db outside of a transaction", readers, crystal_db) }
        [1, 8, 32].each { |readers| concurrent("pages of 50", readers, read_page(database)) }
      end
      {"Checkpointer" => true, "SQLite checkpoints" => false}.each do |name, checkpoints|
        open(checkpoints: checkpoints) do |database|
          [1, 8].each { |readers| concurrent("pages + writer, #{name}", readers, read_page(database), insert(database)) }
        end
      end
    end

    if section?("pool")
      heading "pool, #{BENCH_SECONDS} s each"
      open do |database|
        [8, 32].each { |readers| concurrent("pages, all connections kept open", readers, read_page(database)) }
      end
      # crystal-db's default of one idle connection, the rest as `Database` opens them
      db = DB.open(Database.url(BENCH_PATH).sub(/&max_idle_pool_size=\d+/, ""))
      db.setup_connection(&.exec("PRAGMA mmap_size=#{Database::DEFAULT_MMAP_SIZE}"))
      begin
        read = ->(random : Random) do
          db.using_connection do |connection|
            connection.exec "BEGIN DEFERRED"
            connection.query_one(PAGE, random.rand(1..BENCH_ROWS), as: String)
            connection.exec "COMMIT"
          end
          nil
        end
        [8, 32].each { |readers| concurrent("pages, crystal-db's 1 idle connection", readers, read) }
      ensure
        db.close
      end
    end
  end
end

Bench.run
