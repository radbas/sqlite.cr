# :nodoc:
#
# A prepared statement of a `Connection`, which runs it with `#bind`, `#step` and `#reset`.
#
# Strings and bytes are bound without a copy (`SQLITE_STATIC`): the caller's arguments outlive
# the statement's run, as `Connection` resets it before it returns. SQLite keeps the pointers
# afterwards but never reads them, as every run binds each parameter anew before its first step
# (`#bind` checks their number).
#
# The bindings aren't cleared after a run: `sqlite3_clear_bindings` expires a statement whose plan
# depends on a parameter, e.g. `LIMIT ?` or `json_each(?)`, and SQLite prepares it again at its next
# step. A page of radbas's records with one id in `json_each(?)` and a `LIMIT ?` took 34 µs instead
# of 4.7.
class Radbas::SQLite::Statement
  # tells SQLite to copy a bound value, for one that may be gone before the statement runs
  TRANSIENT = Pointer(Void).new(UInt64::MAX)

  getter sql : String
  # whether a run of the statement is under way, e.g. a query whose rows are still iterated
  property? in_use = false
  # the column that `Row#read` without an index reads next, 0 at each row
  property column = 0
  # counts the steps, resets and the finalization: a `Row` is valid only while it is the one it
  # was created at
  getter generation = 0_u64

  # Prepares *sql*, a single statement. *persistent* tells SQLite that it is kept for many runs.
  def initialize(db : LibSQLite::DB, @sql : String, persistent : Bool)
    flags = persistent ? LibSQLite::PREPARE_PERSISTENT : 0_u32
    code = LibSQLite.prepare_v3(db, sql, sql.bytesize, flags, out @handle, out tail)
    raise Error.from(db, code, sql) unless code == LibSQLite::OK
    raise ArgumentError.new("no statement in #{sql.inspect}") if @handle.null?
    return if blank?(db, sql.to_slice[tail - sql.to_unsafe..])
    LibSQLite.finalize(@handle)
    raise ArgumentError.new("more than one statement, run them with #exec_script: #{sql.inspect}")
  end

  # Whether *rest* holds no statement, only whitespace or comments, e.g. `-- note` after the `;`:
  # SQLite prepares no statement of it.
  private def blank?(db : LibSQLite::DB, rest : Bytes) : Bool
    return true if rest.all?(&.unsafe_chr.ascii_whitespace?)
    code = LibSQLite.prepare_v3(db, rest, rest.size, 0_u32, out handle, nil)
    LibSQLite.finalize(handle)
    code == LibSQLite::OK && handle.null?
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
    @generation &+= 1
    code = LibSQLite.step(@handle)
    return true if code == LibSQLite::ROW
    return false if code == LibSQLite::DONE
    raise Error.from(LibSQLite.db_handle(@handle), code, @sql)
  end

  # Readies the statement for its next run. The error of a failed step is raised by `#step`
  # already, which `sqlite3_reset` returns again.
  def reset : Nil
    @column = 0
    @generation &+= 1
    LibSQLite.reset(@handle)
  end

  # Finalizes the statement; a second call does nothing.
  def close : Nil
    return if @handle.null?
    @generation &+= 1
    LibSQLite.finalize(@handle)
    @handle = Pointer(Void).null.as(LibSQLite::Stmt)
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
