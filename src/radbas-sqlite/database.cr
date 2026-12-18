class Fiber
  # :nodoc:
  #
  # The open transactions of this fiber, by database, see `Radbas::SQLite::Database#current`. Only
  # the fiber itself reads and writes them, so they need no lock.
  property radbas_sqlite_transactions : Hash(Radbas::SQLite::Database, Radbas::SQLite::Transaction)?
end

# A SQLite database, opened for many concurrent readers and one writer at a time.
#
# ```
# database = Radbas::SQLite::Database.new("./data/app.db")
#
# database.write do |transaction|
#   transaction.exec "INSERT INTO notes (text) VALUES (?)", "hello"
# end
# count = database.read(&.query_one("SELECT count(*) FROM notes", as: Int64))
#
# database.close
# ```
#
# A file database has one connection for writes and a pool of *pool_size* for reads, which are
# opened with `query_only`: a write in a `#read` fails at once instead of with `SQLITE_BUSY`
# later. All of them stay open: a connection that opens anew parses the schema again and starts
# with cold caches, and opening and closing takes locks on the file that others wait for. A
# database in memory has a single connection, for reads and writes.
#
# `#write` starts with `BEGIN IMMEDIATE`, not with a deferred `BEGIN`: in WAL mode a deferred
# transaction that reads and then writes fails with `SQLITE_BUSY` at once, and `busy_timeout`
# doesn't help. Writes also take a fiber-aware lock first, which owns the write connection:
# SQLite allows one writer anyway, and a writer waiting in SQLite's busy handler would block its
# thread, possibly the one the lock holder needs.
#
# The transaction of the current fiber is remembered, so nested calls reuse its connection instead
# of waiting for a second one: a `#read` inside a transaction joins it, and a `#write` inside a
# write is a savepoint, which rolls back alone when its block raises. A `#write` inside a `#read`
# raises, as the read's snapshot can't become a write.
#
# A file database checkpoints its WAL in a `Checkpointer` of its own, not in the commits.
class Radbas::SQLite::Database
  # one read connection per thread, and as many again for fibers that wait on something else
  # inside a read
  DEFAULT_POOL_SIZE = Fiber::ExecutionContext.default_workers_count * 2

  # Reads the first GiB of the file through memory mapped by the OS, shared by all connections,
  # instead of a `read` per page: sorting 10k rows by a value read from their JSON took 8 ms instead
  # of 16, a full scan of 100k rows 18 ms instead of 28. It is address space, not memory. The cost:
  # a disk failure under a mapped page ends the process instead of raising.
  DEFAULT_MMAP_SIZE = 1_i64 << 30

  # how long a connection waits for a lock of another process before it raises `BusyError`
  BUSY_TIMEOUT = 5.seconds

  # `PRAGMA optimize` of all tables, not just those this connection queried, which costs nothing
  # while the statistics are current. It analyzes a table whose size changed tenfold, a write, so it
  # runs under the write lock: `#optimize` and the `Checkpointer` run it. An analysis on one
  # connection changes the schema version, so the others load the new statistics.
  OPTIMIZE = "PRAGMA optimize=0x10002"

  getter path : String

  @writer : Connection
  @readers : Pool?
  # `nil` for `:memory:`, which has no WAL, and without *checkpoints*
  @checkpointer : Checkpointer?

  # Opens the database at *path*, creating the file and its directory if missing; `:memory:` opens
  # one in memory, on a single connection.
  #
  # With *checkpoints*, a file database checkpoints its WAL on a thread of its own, see
  # `Checkpointer`, which also runs `OPTIMIZE` at most every *optimize_interval* if anything was
  # written. Without, SQLite checkpoints in the commits.
  def initialize(
    @path : String,
    pool_size : Int32 = DEFAULT_POOL_SIZE,
    *,
    @mmap_size : Int64 = DEFAULT_MMAP_SIZE,
    checkpoints : Bool = true,
    optimize_interval : Time::Span = Checkpointer::OPTIMIZE_INTERVAL,
  )
    raise ArgumentError.new("pool size must be at least 1, got #{pool_size}") if pool_size < 1
    @memory = path == ":memory:"
    Dir.mkdir_p(File.dirname(path)) unless @memory
    @checkpoints = checkpoints && !@memory
    @write_lock = Mutex.new
    # first, as it turns WAL mode on
    @writer = connect("PRAGMA journal_mode=wal;")
    unless @memory
      @readers = Pool.new(pool_size) { connect("PRAGMA query_only=on;") }
    end
    @checkpointer = Checkpointer.new(connect, @write_lock, optimize_interval) if @checkpoints
  end

  # Runs the block in a read transaction and returns its value. Inside a transaction of the current
  # fiber, it runs in that one instead.
  #
  # Its statements see the database as it was when the first of them ran.
  def read(& : Transaction -> T) : T forall T
    if outer = current
      return yield outer
    end
    if readers = @readers
      readers.using { |connection| transaction(connection, writable: false) { |transaction| yield transaction } }
    else
      @write_lock.synchronize { transaction(@writer, writable: false) { |transaction| yield transaction } }
    end
  end

  # Runs the block in a write transaction and returns its value. The transaction commits when the
  # block returns and rolls back when it raises.
  #
  # Inside a write of the current fiber, it runs in a savepoint of it instead, which rolls back
  # alone when the block raises. Inside a read, it raises `ArgumentError`.
  def write(& : Transaction -> T) : T forall T
    if outer = current
      raise ArgumentError.new("write inside a read, start the write first") unless outer.writable?
      return savepoint(outer) { |transaction| yield transaction }
    end
    result = @write_lock.synchronize do
      transaction(@writer, writable: true) { |transaction| yield transaction }
    ensure
      replace_writer unless @writer.idle?
    end
    @checkpointer.try &.commit
    result
  end

  # The transaction of the current fiber, `nil` outside of one.
  def current : Transaction?
    Fiber.current.radbas_sqlite_transactions.try &.[self]?
  end

  # Analyzes the tables whose statistics are missing or out of date, see `OPTIMIZE`. Without them,
  # SQLite guesses that an index returns few rows per value: a filter on a frequent value (80% of
  # 100k rows) sorted by another column read the whole index of the filter and sorted 80k rows
  # (31 ms), where the statistics have it walk the index of the sort and stop after a page (0.9 ms).
  # Run it after a migration, and now and then, e.g. hourly.
  def optimize : Nil
    write(&.exec(OPTIMIZE))
  end

  # Stops the checkpoints and closes every connection, waiting for the reads under way. The writer
  # closes last, so it checkpoints the WAL into the file and deletes it.
  def close : Nil
    @checkpointer.try &.close
    @readers.try &.close
    @write_lock.synchronize { @writer.close }
  end

  # A connection to the database, set up with *pragmas* after the common ones.
  private def connect(pragmas : String = "") : Connection
    connection = Connection.new(@path)
    begin
      connection.exec_script(@memory ? "PRAGMA foreign_keys=on;" : "#{pragmas}#{file_pragmas}")
    rescue exception
      connection.close
      raise exception
    end
    connection
  end

  private def file_pragmas : String
    pragmas = "PRAGMA synchronous=normal; PRAGMA foreign_keys=on;" \
              "PRAGMA busy_timeout=#{BUSY_TIMEOUT.total_milliseconds.to_i};" \
              "PRAGMA mmap_size=#{@mmap_size}; PRAGMA journal_size_limit=#{Checkpointer::RESTART_BYTES};"
    @checkpoints ? "#{pragmas} PRAGMA wal_autocheckpoint=0;" : pragmas
  end

  private def transaction(connection : Connection, writable : Bool, & : Transaction -> T) : T forall T
    transaction = Transaction.new(connection, writable)
    connection.exec(writable ? "BEGIN IMMEDIATE" : "BEGIN DEFERRED")
    transactions[self] = transaction
    begin
      result = yield transaction
      connection.exec "COMMIT"
      result
    rescue exception
      rollback(connection, "ROLLBACK")
      raise exception
    ensure
      transactions.delete(self)
    end
  end

  private def savepoint(outer : Transaction, & : Transaction -> T) : T forall T
    transaction = Transaction.new(outer.connection, writable: true, depth: outer.depth + 1)
    name = "sp#{transaction.depth}"
    connection = transaction.connection
    connection.exec "SAVEPOINT #{name}"
    transactions[self] = transaction
    begin
      result = yield transaction
      connection.exec "RELEASE #{name}"
      result
    rescue exception
      rollback(connection, "ROLLBACK TO #{name}")
      rollback(connection, "RELEASE #{name}")
      raise exception
    ensure
      transactions[self] = outer
    end
  end

  # the open transactions of the current fiber, by database
  private def transactions : Hash(Database, Transaction)
    Fiber.current.radbas_sqlite_transactions ||= {} of Database => Transaction
  end

  # SQLite may have rolled back already, e.g. after `SQLITE_FULL`: the original error matters more.
  # A connection that is left inside its transaction is replaced, see `Pool` and `#write`.
  private def rollback(connection : Connection, sql : String) : Nil
    connection.exec sql
  rescue Error
  end

  # Replaces the write connection, which a failed rollback left inside its transaction. A database
  # in memory lives in its connection, so there it is rolled back once more instead.
  private def replace_writer : Nil
    Log.warn { "the write connection came back inside a transaction" }
    if @memory
      rollback(@writer, "ROLLBACK")
    else
      @writer.close
      @writer = connect
    end
  end
end
