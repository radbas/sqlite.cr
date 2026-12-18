module Radbas::SQLite
  # SQLite keeps memory statistics unless told not to, under one mutex of the process that every
  # allocation of every connection takes: six threads reading pages waited on each other there.
  # SQLite takes the setting only before it initializes, at the first connection of the process.
  # This runs where the shard is required, so it stays on only if SQLite initialized before that.
  # :nodoc:
  MEMSTATUS_OFF = LibSQLite.config(LibSQLite::CONFIG_MEMSTATUS, 0) == LibSQLite::OK

  # A connection to a SQLite database, used by one fiber at a time.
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
  # text of `SQLite::TIME_FORMAT`.
  class Connection
    DEFAULT_CACHE_SIZE = 100

    @cache = {} of String => Statement

    # Opens the database at *path*, creating the file if missing; `:memory:` opens a database in
    # memory of its own.
    def initialize(path : String, @cache_size : Int32 = DEFAULT_CACHE_SIZE)
      MEMSTATUS_OFF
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
    def exec(sql : String, *args) : Int64
      statement(sql, args) { |statement| while statement.step; end }
      LibSQLite.changes64(@handle)
    end

    # Runs every statement of *script*, without arguments, e.g. a migration read from a file.
    # Raises at the first statement that fails; the statements before it stay, unless a
    # transaction around it rolls back.
    def exec_script(script : String) : Nil
      code = LibSQLite.exec(@handle, script, nil, nil, nil)
      raise Error.from(@handle, code) unless code == LibSQLite::OK
    end

    # Runs the query *sql* and yields each of its rows.
    def query(sql : String, *args, & : Row ->) : Nil
      statement(sql, args) do |statement|
        while statement.step
          yield Row.new(statement)
        end
      end
    end

    # The first row of the query *sql* read as *type*, see `Row#read`. Raises `NoRowsError` if it
    # returns none.
    def query_one(sql : String, *args, as type)
      statement(sql, args) do |statement|
        raise NoRowsError.new("no rows: #{sql}") unless statement.step
        Row.new(statement).read(type)
      end
    end

    # The first row of the query *sql* read as *type*, `nil` if it returns none.
    def query_one?(sql : String, *args, as type)
      statement(sql, args) do |statement|
        Row.new(statement).read(type) if statement.step
      end
    end

    # Every row of the query *sql* read as *type*.
    def query_all(sql : String, *args, as type)
      statement(sql, args) do |statement|
        rows = [] of typeof(Row.new(statement).read(type))
        while statement.step
          rows << Row.new(statement).read(type)
        end
        rows
      end
    end

    # The first column of the first row of the query *sql*. Raises `NoRowsError` if it returns none.
    def scalar(sql : String, *args) : Value
      statement(sql, args) do |statement|
        raise NoRowsError.new("no rows: #{sql}") unless statement.step
        Row.new(statement).value
      end
    end

    # The rowid of the row that the last `INSERT` of this connection inserted.
    def last_insert_id : Int64
      LibSQLite.last_insert_rowid(@handle)
    end

    # Whether no transaction is open, as after each transaction that ended as it should.
    def idle? : Bool
      LibSQLite.get_autocommit(@handle) != 0
    end

    # Finalizes the statements and closes the connection. The last connection to a database in
    # WAL mode checkpoints the WAL into the file and deletes it.
    def close : Nil
      @cache.each_value(&.close)
      @cache.clear
      LibSQLite.close_v2(@handle)
    end

    def to_unsafe : LibSQLite::DB
      @handle
    end

    # Yields the statement of *sql* with *args* bound, and resets it afterwards. A query that runs
    # inside the rows of the same SQL gets a statement of its own, finalized afterwards.
    private def statement(sql : String, args : Tuple, &)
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
        statement.bind(args)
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
