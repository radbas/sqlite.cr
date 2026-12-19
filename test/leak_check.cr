# Checks that the shard gives back everything it takes: SQLite's memory, file descriptors and
# threads. Each scenario runs once to warm up, then 20 rounds, after each of which SQLite's memory,
# the open file descriptors and the threads of the process must be exactly as after the warm-up.
# A database kept open for all rounds must stop growing instead, see there.
#
#   crystal run test/leak_check.cr
#
# Not a spec: it needs SQLite's memory statistics, which the shard turns off for the process,
# and a process of its own, whose memory no other spec changes. Linux only, for /proc.
@[Link("sqlite3")]
lib LibLeakCheck
  fun initialize = sqlite3_initialize : Int32
  fun memory_used = sqlite3_memory_used : Int64
end

require "file_utils"
require "../src/radbas-sqlite"

alias SQLite = Radbas::SQLite

# Turned on before SQLite initializes, the statistics stay on: the shard's call to turn them off
# comes later, at the first connection, which SQLite refuses once it is initialized.
SQLite::LibSQLite.config(SQLite::LibSQLite::CONFIG_MEMSTATUS, 1)
LibLeakCheck.initialize
probe = SQLite::Connection.new(":memory:")
if LibLeakCheck.memory_used == 0
  abort "SQLite's memory statistics are off: it initialized before this program turned them on"
end
probe.close

Log.setup(:none)

ROUNDS = 20

SCHEMA = <<-SQL
  CREATE TABLE notes (id INTEGER PRIMARY KEY, text TEXT NOT NULL UNIQUE, data BLOB, at TEXT);
  CREATE INDEX notes_at ON notes (at);
  SQL

record Usage, memory : Int64, descriptors : Int32, threads : Int32 do
  def self.now : Usage
    new(LibLeakCheck.memory_used, Dir.children("/proc/self/fd").size, Dir.children("/proc/self/task").size)
  end

  def to_s(io : IO) : Nil
    io << "SQLite memory " << memory << " B, " << descriptors << " descriptors, " << threads << " threads"
  end
end

class Rollback < Exception
end

failed = false

# Runs *scenario* once, and then `ROUNDS` times, comparing the usage after each round with the
# usage after the warm-up.
check = ->(name : String, scenario : ->) do
  scenario.call
  baseline = Usage.now
  GC.collect
  heap = GC.stats.heap_size
  usages = Array.new(ROUNDS) do
    scenario.call
    Usage.now
  end
  GC.collect
  heaps = "GC heap #{heap >> 10} KiB, then #{GC.stats.heap_size >> 10} KiB"
  if usages.all?(baseline)
    puts "ok   #{name}: #{baseline}, #{heaps}"
  else
    failed = true
    puts "FAIL #{name}: after the warm-up #{baseline}, #{heaps}"
    usages.each_with_index { |usage, round| puts "       round #{round + 1}: #{usage}" unless usage == baseline }
  end
end

# A new file database in a directory of its own, closed and deleted after the block.
def with_database(**options, &)
  dir = File.tempname("radbas-sqlite-leak")
  database = SQLite::Database.new(File.join(dir, "test.db"), **options)
  begin
    database.write(&.exec_script(SCHEMA))
    yield database
  ensure
    database.close
    FileUtils.rm_rf(dir)
  end
end

def insert(transaction : SQLite::Transaction, text : String) : Nil
  transaction.exec "INSERT INTO notes (text, data, at) VALUES (?, ?, ?)", text, Bytes[1, 2, 3], Time.utc
end

# Reads on *count* fibers at once, spread over the threads of the default context.
def read_concurrently(database : SQLite::Database, count : Int32) : Nil
  done = Channel(Exception?).new
  count.times do |index|
    spawn do
      database.read do |transaction|
        transaction.query_all("SELECT id, text, data, at FROM notes WHERE id > ?", index) do |row|
          {row.read(Int64), row.read(String), row.read(Bytes?), row.read(Time)}
        end
        transaction.scalar("SELECT count(*) FROM notes")
      end
      done.send(nil)
    rescue exception
      done.send(exception)
    end
  end
  count.times { done.receive.try { |exception| raise exception } }
end

# Reads once on each of the *pool_size* read connections: every read waits inside its transaction
# until all of them are in theirs, so that each holds a connection of its own.
def read_on_every_connection(database : SQLite::Database, pool_size : Int32) : Nil
  inside = Atomic(Int32).new(0)
  done = Channel(Exception?).new
  pool_size.times do |index|
    spawn do
      database.read do |transaction|
        inside.add(1)
        until inside.get == pool_size
          Fiber.yield
        end
        transaction.query_all("SELECT id, text, data, at FROM notes WHERE id > ?", index) do |row|
          {row.read(Int64), row.read(String), row.read(Bytes?), row.read(Time)}
        end
        transaction.scalar("SELECT count(*) FROM notes")
      end
      done.send(nil)
    rescue exception
      done.send(exception)
    end
  end
  pool_size.times { done.receive.try { |exception| raise exception } }
end

def raises(type : T.class, &) : Nil forall T
  yield
  raise "expected #{T}, nothing raised"
rescue T
end

def write_read_close(database : SQLite::Database) : Nil
  database.write do |transaction|
    50.times { |index| insert(transaction, "note #{index}") }
    # savepoints, one of them rolled back
    database.write { |savepoint| insert(savepoint, "kept") }
    raises(Rollback) { database.write { |savepoint| insert(savepoint, "rolled back"); raise Rollback.new } }
  end
  raises(Rollback) { database.write { |transaction| insert(transaction, "rolled back"); raise Rollback.new } }
  # out of the blocks with break, and next
  database.write { |transaction| insert(transaction, "break"); break }
  database.read do |transaction|
    next 0 if transaction.scalar("SELECT count(*) FROM notes") != 0
    1
  end
  read_concurrently(database, 32)
  # analyzes, and has every read connection opened anew at its next use
  database.optimize
  read_concurrently(database, 32)
end

check.call("a file database with checkpoints", -> { with_database { |database| write_read_close(database) } })
check.call("a file database without checkpoints", -> { with_database(checkpoints: false) { |database| write_read_close(database) } })
check.call("a file database with synchronous: :full", -> do
  with_database(synchronous: SQLite::Database::Synchronous::Full) { |database| write_read_close(database) }
end)
check.call("a database in memory", -> do
  database = SQLite::Database.new(":memory:")
  database.write(&.exec_script(SCHEMA))
  write_read_close(database)
  database.close
end)

check.call("errors", -> do
  with_database(pool_size: 2) do |database|
    database.write { |transaction| insert(transaction, "unique") }
    database.write do |transaction|
      raises(SQLite::Error) { transaction.exec "SELEC 1" }
      raises(ArgumentError) { transaction.exec "SELECT 1; SELECT 2" }
      raises(ArgumentError) { transaction.exec "SELECT ?" }
      raises(ArgumentError) { transaction.exec "SELECT ?", 1, args: [2] }
      raises(SQLite::ConstraintError) { insert(transaction, "unique") }
      raises(SQLite::ColumnTypeError) { transaction.query_all("SELECT id, text FROM notes") { |row| {row.read(Int64), row.read(Int64)} } }
      raises(SQLite::NoRowsError) { transaction.query_one("SELECT id FROM notes WHERE id < 0", as: Int64) }
      raises(OverflowError) { transaction.query_one("SELECT 300", as: UInt8) }
      raises(SQLite::Error) { transaction.exec_script "CREATE TABLE more (a); CREATE TABLE (;" }
      raises(Rollback) { transaction.query("SELECT id FROM notes") { raise Rollback.new } }
      # a query inside the rows of the same SQL, on a statement of its own
      transaction.query("SELECT id FROM notes") { transaction.query("SELECT id FROM notes") { } }
      # more SQL than the cache holds
      150.times { |index| transaction.scalar("SELECT #{index}") }
    end
    raises(SQLite::ConstraintError) { database.write { |transaction| insert(transaction, "unique") } }
    # misuse
    raises(SQLite::MisuseError) { database.read { database.write { } } }
    raises(SQLite::MisuseError) { database.read { database.optimize } }
    raises(SQLite::MisuseError) { database.write(&.itself).scalar("SELECT 1") }
    raises(SQLite::MisuseError) { database.read { |transaction| transaction.query_one("SELECT 1", &.itself) }.read(Int64) }
    raises(SQLite::MisuseError) { SQLite::Migrator.new([SCHEMA]).run(database.read(&.itself)) }
  end
end)

check.call("connections replaced in the pool", -> do
  pool = SQLite::Pool.new(2) { SQLite::Connection.new(":memory:") }
  pool.using(&.exec("BEGIN"))
  pool.renew
  2.times { pool.using(&.scalar("SELECT 1")) }
  pool.close
end)

check.call("a connection closed inside its query", -> do
  connection = SQLite::Connection.new(":memory:")
  connection.query("SELECT 1") { raises(SQLite::MisuseError) { connection.close } }
  connection.close
  raises(SQLite::MisuseError) { connection.scalar("SELECT 1") }
end)

# Open for all rounds, the same calls on the same data must stop taking more memory, once the
# caches of its connections hold their statements and pages, and its WAL went through a checkpoint
# and started over: memory can rise in any round until then, as the checkpoints run on a thread of
# their own, at times that the threads decide. So the most SQLite memory of the second half of the
# rounds must be no more than that of the first: a leak of a byte per call would add 20,000 bytes.
# Descriptors and threads stay exact. Each round reads on every read connection, so that the first
# rounds fill all of their caches.
POOL_SIZE = 8
dir = File.tempname("radbas-sqlite-leak")
database = SQLite::Database.new(File.join(dir, "test.db"), pool_size: POOL_SIZE)
database.write do |transaction|
  transaction.exec_script(SCHEMA)
  100.times { |index| insert(transaction, "note #{index}") }
end
round = -> do
  200.times do |index|
    id = index % 100 + 1
    database.write do |transaction|
      transaction.exec "UPDATE notes SET at = ? WHERE id = ?", Time.utc, id
      database.write(&.exec("UPDATE notes SET data = ? WHERE id = ?", Bytes[index.to_u8], id))
    end
    read_on_every_connection(database, POOL_SIZE)
  end
end
round.call
baseline = Usage.now
usages = Array.new(ROUNDS) do
  round.call
  Usage.now
end
first, second = usages.in_groups_of(ROUNDS // 2, Usage.now).map(&.compact.max_of(&.memory))
name = "a database kept open, 2,000 calls a round"
if second <= first && usages.all? { |usage| {usage.descriptors, usage.threads} == {baseline.descriptors, baseline.threads} }
  puts "ok   #{name}: SQLite memory at most #{first} B, then #{second} B, #{baseline.descriptors} descriptors, #{baseline.threads} threads"
else
  failed = true
  puts "FAIL #{name}: after the warm-up #{baseline}"
  usages.each_with_index { |usage, index| puts "       round #{index + 1}: #{usage}" }
end
database.close
FileUtils.rm_rf(dir)

exit(failed ? 1 : 0)
