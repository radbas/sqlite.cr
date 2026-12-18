# A transaction of a `Database`, or a savepoint nested in one, on its connection.
#
# Valid only inside the block it is yielded to: the connection goes back to the pool afterwards.
class Radbas::SQLite::Transaction
  getter connection : DB::Connection
  # 0 for a transaction, 1 and more for nested savepoints
  getter depth : Int32
  # whether it may write: `Database#write` starts writable ones, `Database#read` read-only ones
  getter? writable : Bool

  # :nodoc:
  def initialize(@connection : DB::Connection, @writable : Bool, @depth : Int32 = 0)
  end
end
