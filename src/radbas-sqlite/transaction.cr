# A transaction of a `Database`, or a savepoint nested in one, on its connection.
#
# Its statements run on `#connection`, see `Connection` for `#exec`, `#query` and the others.
# Valid only inside the block it is yielded to: the connection goes back to the pool afterwards.
class Radbas::SQLite::Transaction
  getter connection : Connection
  # 0 for a transaction, 1 and more for nested savepoints
  getter depth : Int32
  # whether it may write: `Database#write` starts writable ones, `Database#read` read-only ones
  getter? writable : Bool

  delegate exec_script, last_insert_id, to: @connection

  # Forwarded one by one, not with `delegate`: its splat is named `args`, which would clash with
  # the named argument `args`.

  # See `Connection#exec`.
  def exec(sql : String, *values, args : Indexable? = nil) : Int64
    @connection.exec(sql, *values, args: args)
  end

  # See `Connection#query`.
  def query(sql : String, *values, args : Indexable? = nil, & : Row ->) : Nil
    @connection.query(sql, *values, args: args) { |row| yield row }
  end

  # See `Connection#query_one`.
  def query_one(sql : String, *values, args : Indexable? = nil, as type)
    @connection.query_one(sql, *values, args: args, as: type)
  end

  # See `Connection#query_one?`.
  def query_one?(sql : String, *values, args : Indexable? = nil, as type)
    @connection.query_one?(sql, *values, args: args, as: type)
  end

  # See `Connection#query_all`.
  def query_all(sql : String, *values, args : Indexable? = nil, as type)
    @connection.query_all(sql, *values, args: args, as: type)
  end

  # See `Connection#query_one`.
  def query_one(sql : String, *values, args : Indexable? = nil, & : Row -> T) : T forall T
    @connection.query_one(sql, *values, args: args) { |row| yield row }
  end

  # See `Connection#query_one?`.
  def query_one?(sql : String, *values, args : Indexable? = nil, & : Row -> T) : T? forall T
    @connection.query_one?(sql, *values, args: args) { |row| yield row }
  end

  # See `Connection#query_all`.
  def query_all(sql : String, *values, args : Indexable? = nil, & : Row -> T) : Array(T) forall T
    @connection.query_all(sql, *values, args: args) { |row| yield row }
  end

  # See `Connection#scalar`.
  def scalar(sql : String, *values, args : Indexable? = nil) : Value
    @connection.scalar(sql, *values, args: args)
  end

  # :nodoc:
  def initialize(
    @connection : Connection,
    @writable : Bool,
    @depth : Int32 = 0,
  )
  end
end
