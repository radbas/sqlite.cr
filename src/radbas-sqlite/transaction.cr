# A transaction of a `Database`, or a savepoint nested in one, which runs statements on the
# connection it holds.
#
# It is valid only inside the block it is yielded to, and only in the fiber that started it: the
# connection goes back to the pool afterwards, and is used by one fiber at a time. Outside of
# either, every method raises `MisuseError`. A fiber spawned inside the block starts a transaction
# of its own instead.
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
# transaction.query_all("SELECT id FROM orders #{where}", args: args, as: Int64)
# ```
#
# Each statement is prepared once and cached by its SQL, up to 100 per connection: pass values as
# arguments instead of writing them into the SQL, or each value takes a place in the cache.
class Radbas::SQLite::Transaction
  # 0 for a transaction, 1 and more for nested savepoints
  getter depth : Int32
  # whether it may write: `Database#write` starts writable ones, `Database#read` read-only ones
  getter? writable : Bool

  @fiber : Fiber
  @active = true

  # :nodoc:
  def initialize(@connection : Connection, @writable : Bool, @depth : Int32 = 0)
    @fiber = Fiber.current
  end

  # Runs *sql*, a single statement, and returns the number of rows that it inserted, updated or
  # deleted, 0 for another statement, e.g. `CREATE TABLE`.
  def exec(sql : String, *values, args : Indexable? = nil) : Int64
    connection.exec(sql, *values, args: args)
  end

  # Runs every statement of *script*, without arguments, e.g. a migration read from a file.
  # Raises at the first statement that fails; the statements before it stay, unless the
  # transaction rolls back.
  def exec_script(script : String) : Nil
    connection.exec_script(script)
  end

  # Runs the query *sql* and yields each of its rows.
  def query(sql : String, *values, args : Indexable? = nil, & : Row ->) : Nil
    connection.query(sql, *values, args: args) { |row| yield row }
  end

  # The first row of the query *sql* read as *type*, see `Row#read`. Raises `NoRowsError` if it
  # returns none.
  def query_one(sql : String, *values, args : Indexable? = nil, as type)
    connection.query_one(sql, *values, args: args, as: type)
  end

  # The first row of the query *sql* read as *type*, `nil` if it returns none.
  def query_one?(sql : String, *values, args : Indexable? = nil, as type)
    connection.query_one?(sql, *values, args: args, as: type)
  end

  # Every row of the query *sql* read as *type*.
  def query_all(sql : String, *values, args : Indexable? = nil, as type)
    connection.query_all(sql, *values, args: args, as: type)
  end

  # The first row of the query *sql* mapped by the block. Raises `NoRowsError` if it returns none.
  #
  # ```
  # transaction.query_one("SELECT id, name FROM users WHERE id = ?", id) do |row|
  #   User.new(row.read(Int64), row.read(String))
  # end
  # ```
  def query_one(sql : String, *values, args : Indexable? = nil, & : Row -> T) : T forall T
    connection.query_one(sql, *values, args: args) { |row| yield row }
  end

  # The first row of the query *sql* mapped by the block, `nil` if it returns none.
  def query_one?(sql : String, *values, args : Indexable? = nil, & : Row -> T) : T? forall T
    connection.query_one?(sql, *values, args: args) { |row| yield row }
  end

  # Every row of the query *sql* mapped by the block.
  def query_all(sql : String, *values, args : Indexable? = nil, & : Row -> T) : Array(T) forall T
    connection.query_all(sql, *values, args: args) { |row| yield row }
  end

  # The first column of the first row of the query *sql*, of the type SQLite stores. Raises
  # `NoRowsError` if it returns none.
  def scalar(sql : String, *values, args : Indexable? = nil) : Value
    connection.scalar(sql, *values, args: args)
  end

  # The rowid of the row that the last `INSERT` of the connection inserted.
  def last_insert_id : Int64
    connection.last_insert_id
  end

  # :nodoc:
  #
  # The connection, for `Database` to nest a savepoint on.
  def connection : Connection
    raise MisuseError.new("the transaction ended: use it only inside its block") unless @active
    unless Fiber.current.same?(@fiber)
      raise MisuseError.new("the transaction belongs to another fiber: use it only in the fiber that started it")
    end
    @connection
  end

  # :nodoc:
  #
  # Ends its use, when its block ends: the connection may go to another fiber afterwards.
  def finish : Nil
    @active = false
  end
end
