lib LibSQLite3
  CONFIG_MEMSTATUS = 9

  fun config = sqlite3_config(op : Int32, ...) : Int32
end

# A SQLite database, opened for many concurrent readers and one writer at a time.
#
# ```
# database = Radbas::SQLite::Database.new("./data/app.db")
#
# database.write do |transaction|
#   transaction.connection.exec "INSERT INTO notes (text) VALUES (?)", "hello"
# end
# count = database.read do |transaction|
#   transaction.connection.scalar("SELECT count(*) FROM notes").as(Int64)
# end
#
# database.close
# ```
#
# Transactions are run here rather than by crystal-db, whose `BEGIN` is deferred: in WAL mode a
# deferred transaction that reads and then writes fails with `SQLITE_BUSY` at once, and
# `busy_timeout` doesn't help. So `#write` starts with `BEGIN IMMEDIATE`. Writes of this process
# also take a fiber-aware lock first: SQLite allows one writer anyway, and a writer waiting in
# SQLite's busy handler would block its thread, possibly the one the lock holder needs.
#
# The transaction of the current fiber is remembered, so nested calls reuse its connection instead
# of waiting for a second one (with `:memory:` there is only one): a `#read` inside a transaction
# joins it, and a `#write` inside a write is a savepoint, which rolls back alone when its block
# raises. A `#write` inside a `#read` raises, as the read's snapshot can't become a write.
#
# A file database checkpoints its WAL in a `Checkpointer` of its own, not in the commits.
#
# The pool keeps all of its *pool_size* connections open. A connection that closes and opens again
# parses the schema anew and starts with cold caches, and opening and closing takes locks on the
# file that readers and the writer wait for: with crystal-db's default of one idle connection,
# concurrent requests ran one at a time.
#
# SQLite keeps memory statistics unless told not to, under one mutex of the process that every
# allocation of every connection takes, and its JSON functions allocate for every row: six threads
# reading pages waited on each other there. The first database turns them off, for the whole
# process; with them, listing pages over HTTP managed 6,300 pages/s instead of 15,500.
class Radbas::SQLite::Database
  # one connection per thread, and as many again for background work and for fibers waiting on
  # the write lock
  DEFAULT_POOL_SIZE = Fiber::ExecutionContext.default_workers_count * 2

  # Reads the first GiB of the file through memory mapped by the OS, shared by all connections,
  # instead of a `read` per page: sorting 10k rows by a value read from their JSON took 8 ms instead
  # of 16, a full scan of 100k rows 18 ms instead of 28. It is address space, not memory. The cost:
  # a disk failure under a mapped page ends the process instead of raising.
  DEFAULT_MMAP_SIZE = 1_i64 << 30

  # `PRAGMA optimize` of all tables, not just those this connection queried, which costs nothing
  # while the statistics are current. It analyzes a table whose size changed tenfold, a write, so it
  # runs under the write lock: `#optimize` and the `Checkpointer` run it. A new connection ran it
  # outside, and failed with `SQLITE_BUSY` under constant writes, as its deferred transaction read
  # before it wrote, and so did the write it got in the way of. An analysis on one connection
  # changes the schema version, so the others load the new statistics.
  OPTIMIZE = "PRAGMA optimize=0x10002"

  @@memstatus_off = Atomic(Bool).new(false)

  # The crystal-db database, for what this class doesn't offer. Its transactions bypass the write
  # lock, and `DB::Database#setup_connection` replaces the setup of this class.
  getter db : DB::Database

  # `nil` for `:memory:`, which has no WAL, and without *checkpoints*
  @checkpointer : Checkpointer?
  @transactions = {} of Fiber => Transaction

  # The URL of the database at *path* for crystal-db, with *pool_size* connections. Without
  # *auto_checkpoint*, SQLite never checkpoints the WAL on its own.
  def self.url(path : String, pool_size : Int32 = DEFAULT_POOL_SIZE, *, auto_checkpoint : Bool = false) : String
    # each connection would get its own in-memory database
    return "sqlite3::memory:?max_pool_size=1&foreign_keys=on" if path == ":memory:"

    url = "sqlite3:#{path}?journal_mode=wal&synchronous=normal&busy_timeout=5000&foreign_keys=on" \
          "&max_pool_size=#{pool_size}&max_idle_pool_size=#{pool_size}"
    auto_checkpoint ? url : "#{url}&wal_autocheckpoint=0"
  end

  # Opens the database at *path*, creating the file and its directory if missing; `:memory:` opens
  # one in memory, on a single connection.
  #
  # With *checkpoints*, a file database checkpoints its WAL on a thread of its own, see
  # `Checkpointer`, which also runs `OPTIMIZE` at most every *optimize_interval* if anything was
  # written. Without, SQLite checkpoints in the commits.
  def initialize(
    path : String,
    pool_size : Int32 = DEFAULT_POOL_SIZE,
    *,
    mmap_size : Int64 = DEFAULT_MMAP_SIZE,
    checkpoints : Bool = true,
    optimize_interval : Time::Span = Checkpointer::OPTIMIZE_INTERVAL,
  )
    raise ArgumentError.new("pool size must be at least 1, got #{pool_size}") if pool_size < 1
    memory = path == ":memory:"
    Dir.mkdir_p(File.dirname(path)) unless memory
    checkpoints &&= !memory
    url = self.class.url(path, pool_size, auto_checkpoint: !checkpoints)
    self.class.turn_off_memstatus
    @db = DB.open(url)
    @db.setup_connection do |connection|
      connection.exec "PRAGMA mmap_size=#{mmap_size}"
      connection.exec "PRAGMA journal_size_limit=#{Checkpointer::RESTART_BYTES}"
    end
    @write_lock = Mutex.new
    @transactions_lock = Mutex.new
    @checkpointer = Checkpointer.new(url, @write_lock, optimize_interval) if checkpoints
  end

  # Runs the block in a read transaction and returns its value. Inside a transaction of the current
  # fiber, it runs in that one instead.
  #
  # Its statements see the database as it was when the first of them ran. Write in `#write`
  # instead: a read that writes may fail with `SQLITE_BUSY`.
  def read(& : Transaction -> T) : T forall T
    if outer = current
      return yield outer
    end
    @db.using_connection do |connection|
      transaction(Transaction.new(connection, writable: false), "BEGIN DEFERRED") { |transaction| yield transaction }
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
      @db.using_connection do |connection|
        transaction(Transaction.new(connection, writable: true), "BEGIN IMMEDIATE") { |transaction| yield transaction }
      end
    end
    @checkpointer.try &.commit
    result
  end

  # The transaction of the current fiber, `nil` outside of one.
  def current : Transaction?
    @transactions_lock.synchronize { @transactions[Fiber.current]? }
  end

  # Analyzes the tables whose statistics are missing or out of date, see `OPTIMIZE`. Without them,
  # SQLite guesses that an index returns few rows per value: a filter on a frequent value (80% of
  # 100k rows) sorted by another column read the whole index of the filter and sorted 80k rows
  # (31 ms), where the statistics have it walk the index of the sort and stop after a page (0.9 ms).
  # Run it after a migration, and now and then, e.g. hourly.
  def optimize : Nil
    write(&.connection.exec(OPTIMIZE))
  end

  # Stops the checkpoints and closes every connection, so the last one checkpoints the WAL into the
  # file and deletes it. They are closed one by one first: `DB::Database#close` of crystal-db 0.15
  # closes only every other one, since closing a connection removes it from the list the pool
  # iterates.
  def close : Nil
    @checkpointer.try &.close
    connections = [] of DB::Connection
    @db.pool.each_resource { |connection| connections << connection }
    connections.each(&.close)
    @db.close
  end

  # Turns SQLite's memory statistics off, once. SQLite takes the setting only before it initializes,
  # at the first connection of the process, and is left as it is if one opened before.
  protected def self.turn_off_memstatus : Nil
    return unless @@memstatus_off.compare_and_set(false, true)[1]
    LibSQLite3.config(LibSQLite3::CONFIG_MEMSTATUS, 0)
  end

  private def transaction(transaction : Transaction, begin_sql : String, & : Transaction -> T) : T forall T
    connection = transaction.connection
    connection.exec begin_sql
    self.current = transaction
    begin
      result = yield transaction
      connection.exec "COMMIT"
      result
    rescue exception
      rollback(connection, "ROLLBACK")
      raise exception
    ensure
      self.current = nil
    end
  end

  private def savepoint(outer : Transaction, & : Transaction -> T) : T forall T
    transaction = Transaction.new(outer.connection, writable: true, depth: outer.depth + 1)
    name = "sp#{transaction.depth}"
    connection = transaction.connection
    connection.exec "SAVEPOINT #{name}"
    self.current = transaction
    begin
      result = yield transaction
      connection.exec "RELEASE #{name}"
      result
    rescue exception
      rollback(connection, "ROLLBACK TO #{name}")
      rollback(connection, "RELEASE #{name}")
      raise exception
    ensure
      self.current = outer
    end
  end

  # SQLite may have rolled back already, e.g. after `SQLITE_FULL`: the original error matters more.
  # SQLite's errors are `SQLite3::Exception`s, not `DB::Error`s.
  private def rollback(connection : DB::Connection, sql : String) : Nil
    connection.exec sql
  rescue ::SQLite3::Exception | DB::Error
  end

  private def current=(transaction : Transaction?) : Nil
    @transactions_lock.synchronize do
      if transaction
        @transactions[Fiber.current] = transaction
      else
        @transactions.delete(Fiber.current)
      end
    end
  end
end
