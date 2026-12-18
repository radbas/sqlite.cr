module Radbas::SQLite
  # SQLite keeps memory statistics unless told not to, under one mutex of the process that every
  # allocation of every connection takes: six threads reading pages waited on each other there.
  # SQLite takes the setting only before it initializes, at the first connection of the process.
  # This runs where the shard is required, so it stays on only if SQLite initialized before that.
  # :nodoc:
  MEMSTATUS_OFF = LibSQLite.config(LibSQLite::CONFIG_MEMSTATUS, 0) == LibSQLite::OK

  # The oldest SQLite this shard runs on, 3.46, in the form of `sqlite3_libversion_number`: older
  # ones lack `PRAGMA optimize` of all tables and its time limit, see `Database#optimize`.
  MIN_SQLITE_VERSION = 3_046_000

  # A value that a statement binds, for a list of arguments built at runtime, see `Connection`.
  alias Argument = (Bool | Int32 | Int64 | Float64 | String | Bytes | Time)?

  # A connection to a SQLite database, used by one fiber at a time.
  #
  # Once it is closed, its statements raise an `Error` with the code `SQLITE_MISUSE`.
  #
  # Each statement runs to its end within the call that runs it, and the statement is reset in
  # any case, also when a step fails. A statement left active would keep the connection's read
  # snapshot open and refuse `COMMIT`, as crystal-sqlite3 does after a failed write.
  #
  # Statements are prepared once and cached, by their SQL, up to *cache_size* of them: past that,
  # the one prepared longest ago is finalized. Pass values as arguments instead of writing them
  # into the SQL, or each value takes a place in the cache.
  #
  # Arguments are `Nil`, `Bool`, integers, floats, `String`, `Bytes` and `Time`, which is stored as
  # text of `SQLite::TIME_FORMAT`. They are passed one by one, or, when a query is built at runtime,
  # as a list in *args*, e.g. an `Array(SQLite::Argument)`:
  #
  # ```
  # conditions = [] of String
  # args = [] of Radbas::SQLite::Argument
  # if status
  #   conditions << "status = ?"
  #   args << status
  # end
  # where = conditions.empty? ? "" : "WHERE #{conditions.join(" AND ")}"
  # connection.query_all("SELECT id FROM orders #{where}", args: args, as: Int64)
  # ```
  class Connection
    DEFAULT_CACHE_SIZE = 100

    @cache = {} of String => Statement

    # Opens the database at *path*, creating the file if missing; `:memory:` opens a database in
    # memory of its own. Raises if the SQLite library is older than 3.46.
    def initialize(path : String, @cache_size : Int32 = DEFAULT_CACHE_SIZE)
      MEMSTATUS_OFF
      if LibSQLite.libversion_number < MIN_SQLITE_VERSION
        raise "SQLite #{String.new(LibSQLite.libversion)} is too old: radbas-sqlite needs 3.46 or later"
      end
      flags = LibSQLite::OPEN_READWRITE | LibSQLite::OPEN_CREATE | LibSQLite::OPEN_NOMUTEX | LibSQLite::OPEN_EXRESCODE
      code = LibSQLite.open_v2(path, out @handle, flags, nil)
      return if code == LibSQLite::OK
      error = Error.from(@handle, code)
      LibSQLite.close_v2(@handle)
      raise error
    end

    # Runs *sql*, a single statement, and returns the number of rows that it inserted, updated or
    # deleted. For another statement, e.g. `CREATE TABLE`, SQLite returns the number of the last
    # one that did.
    def exec(sql : String, *values, args : Indexable? = nil) : Int64
      statement(sql, values, args) { |statement| while statement.step; end }
      LibSQLite.changes64(handle)
    end

    # Runs every statement of *script*, without arguments, e.g. a migration read from a file.
    # Raises at the first statement that fails; the statements before it stay, unless a
    # transaction around it rolls back.
    def exec_script(script : String) : Nil
      code = LibSQLite.exec(handle, script, nil, nil, nil)
      raise Error.from(handle, code) unless code == LibSQLite::OK
    end

    # Runs the query *sql* and yields each of its rows.
    def query(sql : String, *values, args : Indexable? = nil, & : Row ->) : Nil
      statement(sql, values, args) do |statement|
        while statement.step
          yield Row.new(statement)
        end
      end
    end

    # The first row of the query *sql* mapped by the block. Raises `NoRowsError` if it returns none.
    #
    # ```
    # connection.query_one("SELECT id, name FROM users WHERE id = ?", id) do |row|
    #   User.new(row.read(Int64), row.read(String))
    # end
    # ```
    def query_one(sql : String, *values, args : Indexable? = nil, & : Row -> T) : T forall T
      statement(sql, values, args) do |statement|
        raise NoRowsError.new("no rows: #{sql}") unless statement.step
        yield Row.new(statement)
      end
    end

    # The first row of the query *sql* mapped by the block, `nil` if it returns none.
    def query_one?(sql : String, *values, args : Indexable? = nil, & : Row -> T) : T? forall T
      statement(sql, values, args) do |statement|
        yield Row.new(statement) if statement.step
      end
    end

    # Every row of the query *sql* mapped by the block.
    def query_all(sql : String, *values, args : Indexable? = nil, & : Row -> T) : Array(T) forall T
      statement(sql, values, args) do |statement|
        rows = [] of T
        while statement.step
          rows << yield Row.new(statement)
        end
        rows
      end
    end

    # The first row of the query *sql* read as *type*, see `Row#read`. Raises `NoRowsError` if it
    # returns none.
    def query_one(sql : String, *values, args : Indexable? = nil, as type)
      query_one(sql, *values, args: args, &.read(type))
    end

    # The first row of the query *sql* read as *type*, `nil` if it returns none.
    def query_one?(sql : String, *values, args : Indexable? = nil, as type)
      query_one?(sql, *values, args: args, &.read(type))
    end

    # Every row of the query *sql* read as *type*.
    def query_all(sql : String, *values, args : Indexable? = nil, as type)
      query_all(sql, *values, args: args, &.read(type))
    end

    # The first column of the first row of the query *sql*. Raises `NoRowsError` if it returns none.
    def scalar(sql : String, *values, args : Indexable? = nil) : Value
      statement(sql, values, args) do |statement|
        raise NoRowsError.new("no rows: #{sql}") unless statement.step
        Row.new(statement).value
      end
    end

    # The rowid of the row that the last `INSERT` of this connection inserted.
    def last_insert_id : Int64
      LibSQLite.last_insert_rowid(handle)
    end

    # Whether no transaction is open, as after each transaction that ended as it should, and
    # after `#close`.
    def idle? : Bool
      closed? || LibSQLite.get_autocommit(@handle) != 0
    end

    # Finalizes the statements and closes the connection; a second call does nothing. The last
    # connection to a database in WAL mode checkpoints the WAL into the file and deletes it.
    def close : Nil
      return if closed?
      @cache.each_value(&.close)
      @cache.clear
      LibSQLite.close_v2(@handle)
      @handle = Pointer(Void).null.as(LibSQLite::DB)
    end

    def closed? : Bool
      @handle.null?
    end

    def to_unsafe : LibSQLite::DB
      handle
    end

    # the handle, which SQLite freed once the connection is closed
    private def handle : LibSQLite::DB
      check_open
      @handle
    end

    private def check_open : Nil
      raise Error.new("the connection is closed", LibSQLite::MISUSE) if closed?
    end

    # Yields the statement of *sql* with *values*, or the list *args*, bound, and resets it
    # afterwards. A query that runs inside the rows of the same SQL gets a statement of its own,
    # finalized afterwards.
    private def statement(sql : String, values : Tuple, args : Indexable?, &)
      unless args.nil? || values.empty?
        raise ArgumentError.new("arguments given one by one and as args, pass one or the other: #{sql}")
      end
      check_open
      statement = @cache[sql]?
      temporary = statement.try(&.in_use?) || false
      if temporary
        statement = Statement.new(@handle, sql, persistent: false)
      elsif statement.nil?
        statement = Statement.new(@handle, sql, persistent: true)
        evict if @cache.size >= @cache_size
        @cache[sql] = statement
      end
      statement.in_use = true
      begin
        args ? statement.bind(args) : statement.bind(values)
        yield statement
      ensure
        statement.reset
        statement.in_use = false
        statement.close if temporary
      end
    end

    # Finalizes the statement prepared longest ago that isn't running.
    private def evict : Nil
      sql, statement = @cache.find { |_, statement| !statement.in_use? } || return
      @cache.delete(sql)
      statement.close
    end
  end
end
