# :nodoc:
#
# A prepared statement of a `Connection`, which runs it with `#bind`, `#step` and `#reset`.
#
# Strings and bytes are bound without a copy (`SQLITE_STATIC`): the caller's arguments outlive
# the statement's run, as `Connection` resets it and clears its bindings before it returns.
class Radbas::SQLite::Statement
  # tells SQLite to copy a bound value, for one that may be gone before the statement runs
  TRANSIENT = Pointer(Void).new(UInt64::MAX)

  getter sql : String
  # whether a run of the statement is under way, e.g. a query whose rows are still iterated
  property? in_use = false
  # the column that `Row#read` without an index reads next, 0 at each row
  property column = 0

  # Prepares *sql*, a single statement. *persistent* tells SQLite that it is kept for many runs.
  def initialize(db : LibSQLite::DB, @sql : String, persistent : Bool)
    flags = persistent ? LibSQLite::PREPARE_PERSISTENT : 0_u32
    code = LibSQLite.prepare_v3(db, sql, sql.bytesize, flags, out @handle, out tail)
    raise Error.from(db, code, sql) unless code == LibSQLite::OK
    raise ArgumentError.new("no statement in #{sql.inspect}") if @handle.null?
    rest = sql.to_slice[tail - sql.to_unsafe..]
    return if rest.all?(&.unsafe_chr.ascii_whitespace?)
    LibSQLite.finalize(@handle)
    raise ArgumentError.new("more than one statement, run them with #exec_script: #{sql.inspect}")
  end

  # Binds *args* to the parameters, in their order. Raises `ArgumentError` if their number differs.
  def bind(args : Indexable) : Nil
    count = LibSQLite.bind_parameter_count(@handle)
    unless args.size == count
      raise ArgumentError.new("#{count} parameters, got #{args.size} arguments: #{@sql}")
    end
    args.each_with_index(1) { |value, index| bind(index, value) }
  end

  # Steps to the next row: `true` for a row, `false` when done. Raises the error of a failed step.
  def step : Bool
    @column = 0
    code = LibSQLite.step(@handle)
    return true if code == LibSQLite::ROW
    return false if code == LibSQLite::DONE
    raise Error.from(LibSQLite.db_handle(@handle), code, @sql)
  end

  # Readies the statement for its next run and lets go of its arguments. The error of a failed
  # step is raised by `#step` already, which `sqlite3_reset` returns again.
  def reset : Nil
    @column = 0
    LibSQLite.reset(@handle)
    LibSQLite.clear_bindings(@handle)
  end

  def close : Nil
    LibSQLite.finalize(@handle)
  end

  def to_unsafe : LibSQLite::Stmt
    @handle
  end

  private def bind(index : Int32, value : Nil) : Nil
    check LibSQLite.bind_null(@handle, index)
  end

  private def bind(index : Int32, value : Bool) : Nil
    check LibSQLite.bind_int64(@handle, index, value ? 1_i64 : 0_i64)
  end

  # raises `OverflowError` for a `UInt64` past `Int64::MAX`
  private def bind(index : Int32, value : Int) : Nil
    check LibSQLite.bind_int64(@handle, index, value.to_i64)
  end

  private def bind(index : Int32, value : Float) : Nil
    check LibSQLite.bind_double(@handle, index, value.to_f64)
  end

  private def bind(index : Int32, value : String) : Nil
    check LibSQLite.bind_text(@handle, index, value, value.bytesize, nil)
  end

  # an empty blob as one: SQLite binds a blob without a pointer as NULL
  private def bind(index : Int32, value : Bytes) : Nil
    return check LibSQLite.bind_zeroblob(@handle, index, 0) if value.empty?
    check LibSQLite.bind_blob(@handle, index, value, value.size, nil)
  end

  # in the form of `SQLite::TIME_FORMAT`, a string of its own that SQLite copies
  private def bind(index : Int32, value : Time) : Nil
    text = SQLite.format_time(value)
    check LibSQLite.bind_text(@handle, index, text, text.bytesize, TRANSIENT)
  end

  private def check(code : Int32) : Nil
    raise Error.from(LibSQLite.db_handle(@handle), code, @sql) unless code == LibSQLite::OK
  end
end
