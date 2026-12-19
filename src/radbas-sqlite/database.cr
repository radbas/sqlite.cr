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
# with cold caches, and opening and closing takes locks on the file that others wait for. One is
# opened anew only after an analysis, see `#optimize`, or after an error that left it inside its
# transaction. A database in memory has a single connection, for reads and writes.
#
# `#write` starts with `BEGIN IMMEDIATE`, not with a deferred `BEGIN`: in WAL mode a deferred
# transaction that reads and then writes fails with `SQLITE_BUSY` at once, and `busy_timeout`
# doesn't help. Writes also take a fiber-aware lock first, which owns the write connection:
# SQLite allows one writer anyway, and a writer waiting in SQLite's busy handler would block its
# thread, possibly the one the lock holder needs.
#
# A transaction commits when its block ends, also by `next`, `break` or `return`, and rolls back
# when it raises. Use it only inside its block and its fiber, see `Transaction`.
#
# The transaction of the current fiber is remembered, so nested calls reuse its connection instead
# of waiting for a second one: a `#read` inside a transaction joins it, and a `#write` inside a
# write is a savepoint, which rolls back alone when its block raises. A `#write` inside a `#read`
# raises, as the read's snapshot can't become a write.
#
# A file database checkpoints its WAL in a `Checkpointer` of its own, not in the commits.
#
# Close a database when it is no longer needed: its connections and the fiber of its checkpoints
# stay until `#close`, also when nothing refers to it anymore.
class Radbas::SQLite::Database
  # How a file database syncs its commits to the disk, see `.new`.
  enum Synchronous
    # A commit is written to the WAL but synced only by the next checkpoint. A crash of the
    # program loses nothing, but a crash of the OS or a power loss may roll back the last commits,
    # never into a corrupt file.
    Normal
    # Each commit syncs the WAL before it returns, so that it survives a power loss: a sync
    # per write, and writes run one at a time. On a laptop's NVMe, whose sync takes 20 ms, one-row
    # writes went from 55,000 to 80,000 a second down to 49.
    Full
  end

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

  # `PRAGMA optimize` of all tables, not just those this connection queried, see `#optimize`
  private OPTIMIZE = "PRAGMA optimize=0x10002"

  # `OPTIMIZE` as a dry run: the `ANALYZE` statements it would run, none while the statistics are
  # current
  private OPTIMIZE_PLAN = "PRAGMA optimize=0x10003"

  getter path : String

  @writer : Connection
  @readers : Pool?
  # `nil` for `:memory:`, which has no WAL, and without *checkpoints*
  @checkpointer : Checkpointer?
  @closed = Atomic(Bool).new(false)

  # Opens the database at *path*, creating the file and its directory if missing; `:memory:` opens
  # one in memory, on a single connection.
  #
  # A file database reads through a pool of *pool_size* connections, and through memory mapped up
  # to *mmap_size* bytes of the file, see `DEFAULT_MMAP_SIZE`. *synchronous* says how its commits
  # are synced to the disk, see `Synchronous`.
  #
  # With *checkpoints*, a file database checkpoints its WAL on a thread of the shard, see
  # `Checkpointer`, which also brings the statistics up to date as `#optimize` does, at most every
  # *optimize_interval* if anything was written. Without, SQLite checkpoints in the commits.
  def initialize(
    @path : String,
    *,
    pool_size : Int32 = DEFAULT_POOL_SIZE,
    @mmap_size : Int64 = DEFAULT_MMAP_SIZE,
    @synchronous : Synchronous = :normal,
    checkpoints : Bool = true,
    optimize_interval : Time::Span = Checkpointer::OPTIMIZE_INTERVAL,
  )
    raise ArgumentError.new("pool size must be at least 1, got #{pool_size}") if pool_size < 1
    # SQLite would open a temporary database of its own for each connection
    raise ArgumentError.new("empty path, pass a file or :memory:") if path.empty?
    @memory = path == ":memory:"
    Dir.mkdir_p(File.dirname(path)) unless @memory
    @checkpoints = checkpoints && !@memory
    @write_lock = Mutex.new
    # first, as it turns WAL mode on
    @writer = connect("PRAGMA journal_mode=wal;")
    begin
      @readers = Pool.new(pool_size) { connect("PRAGMA query_only=on;") } unless @memory
      @checkpointer = checkpointer(optimize_interval) if @checkpoints
    rescue exception
      @readers.try &.close
      @writer.close
      raise exception
    end
  end

  # Runs the block in a read transaction and returns its value. Inside a transaction of the current
  # fiber, it runs in that one instead.
  #
  # Its statements see the database as it was when the first of them ran.
  def read(& : Transaction -> T) : T forall T
    if outer = current
      return yield outer
    end
    check_open
    if readers = @readers
      readers.using { |connection| transaction(connection, writable: false) { |transaction| yield transaction } }
    else
      @write_lock.synchronize { transaction(@writer, writable: false) { |transaction| yield transaction } }
    end
  end

  # Runs the block in a write transaction and returns its value. The transaction commits when the
  # block ends and rolls back when it raises.
  #
  # Inside a write of the current fiber, it runs in a savepoint of it instead, which rolls back
  # alone when the block raises. Inside a read, it raises `MisuseError`.
  def write(& : Transaction -> T) : T forall T
    if outer = current
      raise MisuseError.new("write inside a read, start the write first") unless outer.writable?
      return savepoint(outer) { |transaction| yield transaction }
    end
    check_open
    @write_lock.synchronize do
      transaction(@writer, writable: true) { |transaction| yield transaction }
    ensure
      replace_writer unless @writer.idle?
      # in `ensure`, as a `break` or `return` in the block skips what follows it. After a rollback,
      # the checkpoint finds nothing to copy.
      @checkpointer.try &.commit
    end
  end

  # The transaction of the current fiber, `nil` outside of one.
  def current : Transaction?
    Fiber.current.radbas_sqlite_transactions.try &.[self]?
  end

  # Analyzes the tables whose statistics are missing, or whose size changed tenfold since their
  # last analysis, with `PRAGMA optimize` of all tables, which costs next to nothing while the
  # statistics are current. Without them, SQLite guesses that an index returns few rows per value:
  # a filter on a frequent value (80% of 100k rows) sorted by another column read the whole index
  # of the filter and sorted 80k rows (31 ms), where the statistics have it walk the index of the
  # sort and stop after a page (0.9 ms). Run it after a migration, and now and then, e.g. hourly;
  # the `Checkpointer` runs it too, see `.new`.
  #
  # An analysis writes, so it runs on the write connection, under the write lock, in a transaction
  # of its own: inside a transaction, it raises `MisuseError`. SQLite limits the time it takes.
  #
  # SQLite loads the statistics with the schema, and an analysis doesn't change the schema version,
  # unless it creates SQLite's tables of statistics: an open connection would go on planning with
  # the statistics it had. So after an analysis, each read connection is opened anew before it is
  # next handed out. An analysis by another process, or by another `Database` of the same file,
  # reaches only the connections that open after it.
  def optimize : Nil
    raise MisuseError.new("optimize inside a transaction, run it after the transaction") if current
    check_open
    analyze
  end

  # Stops the checkpoints and closes every connection, waiting for the reads under way; a second
  # call does nothing. The writer closes last, so it checkpoints the WAL into the file and deletes
  # it. Inside a transaction, it raises `MisuseError`: it would wait for its connection.
  #
  # Afterwards, `#read`, `#write` and `#optimize` raise a `MisuseError`.
  def close : Nil
    raise MisuseError.new("close inside a transaction, close after it") if current
    return if @closed.swap(true)
    @checkpointer.try &.close
    @readers.try &.close
    @write_lock.synchronize { @writer.close }
  end

  private def check_open : Nil
    raise MisuseError.new("the database is closed") if @closed.get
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

  # A `Checkpointer` on a connection of its own, which is closed if it fails to start.
  private def checkpointer(optimize_interval : Time::Span) : Checkpointer
    connection = connect
    begin
      Checkpointer.new(connection, @write_lock, optimize_interval) { analyze }
    rescue exception
      connection.close
      raise exception
    end
  end

  # Runs `OPTIMIZE` on the write connection, under the write lock, if its dry run finds a table to
  # analyze, and then has the readers opened anew. `#optimize` and the `Checkpointer` run it. Only
  # an analysis counts as a commit for the checkpoints: the checkpointer optimizes after commits,
  # and its own dry runs would have it optimize at every interval.
  private def analyze : Nil
    analyzed = @write_lock.synchronize do
      transaction(@writer, writable: true) do |transaction|
        next false if transaction.query_all(OPTIMIZE_PLAN, as: String).empty?
        transaction.exec OPTIMIZE
        true
      end
    ensure
      replace_writer unless @writer.idle?
    end
    return unless analyzed
    @checkpointer.try &.commit
    @readers.try &.renew
  end

  private def file_pragmas : String
    pragmas = "PRAGMA synchronous=#{@synchronous.to_s.downcase}; PRAGMA foreign_keys=on;" \
              "PRAGMA busy_timeout=#{BUSY_TIMEOUT.total_milliseconds.to_i};" \
              "PRAGMA mmap_size=#{@mmap_size}; PRAGMA journal_size_limit=#{Checkpointer::RESTART_BYTES};"
    @checkpoints ? "#{pragmas} PRAGMA wal_autocheckpoint=0;" : pragmas
  end

  private def transaction(connection : Connection, writable : Bool, & : Transaction -> T) : T forall T
    transaction = Transaction.new(connection, writable)
    connection.exec(writable ? "BEGIN IMMEDIATE" : "BEGIN DEFERRED")
    transactions[self] = transaction
    raised = false
    begin
      yield transaction
    rescue exception
      raised = true
      rollback(connection, "ROLLBACK")
      raise exception
    ensure
      transaction.finish
      transactions.delete(self)
      # in `ensure`, as a `break` or `return` in the block skips what follows it
      commit(connection, "COMMIT", "ROLLBACK") unless raised
    end
  end

  private def savepoint(outer : Transaction, & : Transaction -> T) : T forall T
    transaction = Transaction.new(outer.connection, writable: true, depth: outer.depth + 1)
    name = "sp#{transaction.depth}"
    connection = transaction.connection
    connection.exec "SAVEPOINT #{name}"
    transactions[self] = transaction
    raised = false
    begin
      yield transaction
    rescue exception
      raised = true
      rollback(connection, "ROLLBACK TO #{name}", "RELEASE #{name}")
      raise exception
    ensure
      transaction.finish
      transactions[self] = outer
      commit(connection, "RELEASE #{name}", "ROLLBACK TO #{name}", "RELEASE #{name}") unless raised
    end
  end

  # the open transactions of the current fiber, by database
  private def transactions : Hash(Database, Transaction)
    Fiber.current.radbas_sqlite_transactions ||= {} of Database => Transaction
  end

  # Runs *sql*, which ends a transaction or a savepoint, and the *rollbacks* if it fails.
  private def commit(connection : Connection, sql : String, *rollbacks : String) : Nil
    connection.exec sql
  rescue exception
    rollback(connection, *rollbacks)
    raise exception
  end

  # SQLite may have rolled back already, e.g. after `SQLITE_FULL`: the original error matters more.
  # A connection that is left inside its transaction is replaced, see `Pool` and `#write`.
  private def rollback(connection : Connection, *statements : String) : Nil
    statements.each do |sql|
      connection.exec sql
    rescue Error
    end
  end

  # Replaces the write connection, which a failed rollback left inside its transaction. A database
  # in memory lives in its connection, so there it is rolled back once more instead.
  #
  # Never raises, which would replace the error of the write: if the new connection fails to open,
  # it keeps the old one, and the next write tries again.
  private def replace_writer : Nil
    Log.warn { "the write connection came back inside a transaction" }
    if @memory
      rollback(@writer, "ROLLBACK")
    else
      replacement = connect
      @writer.close
      @writer = replacement
    end
  rescue exception
    Log.error(exception: exception) { "opening a new write connection failed, keeping the old one" }
  end
end
