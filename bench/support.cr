# What `bench.cr` and `baseline.cr` share: the database, its queries and the measurements. It uses
# neither this shard nor crystal-db, which can't be linked into one program.
require "json"

BENCH_ROWS    = (ARGV[0]? || "100000").to_i
BENCH_PATH    = ARGV[1]? || "data/bench.db"
BENCH_SECONDS = (ENV["BENCH_SECONDS"]? || "5").to_i

Fiber::ExecutionContext.default.resize(Fiber::ExecutionContext.default_workers_count)

module Bench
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

  # *readers* fibers call *read* for `BENCH_SECONDS`, each with a random of its own, and with
  # *write* one more fiber calls it meanwhile. Each fiber yields after each call, as a server's
  # fibers do on their sockets: one that never waits keeps its thread, and with as many readers as
  # threads, the writer got none.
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
            Fiber.yield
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
          Fiber.yield
        end
      rescue error
        STDERR.puts "#{label}: writer failed: #{error.class}: #{error.message}"
      end
      writes.send(times)
    end
    writes
  end
end
