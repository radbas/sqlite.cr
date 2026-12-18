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

  delegate exec,
    exec_script,
    query,
    query_one,
    query_one?,
    query_all,
    scalar,
    last_insert_id,
    to: @connection

  # :nodoc:
  def initialize(
    @connection : Connection,
    @writable : Bool,
    @depth : Int32 = 0,
  )
  end
end
