# :nodoc:
#
# A fixed number of connections, all of them open for as long as the pool is: a connection that
# opens anew parses the schema again, and opening and closing takes locks on the file that others
# wait for.
#
# A connection that comes back with a transaction open, e.g. after a `ROLLBACK` that failed, is
# closed and replaced instead of handed out again.
class Radbas::SQLite::Pool
  # connections lost because a replacement failed to open
  @lost = Atomic(Int32).new(0)

  # Opens *size* connections with *factory*.
  def initialize(@size : Int32, &@factory : -> Connection)
    @idle = Channel(Connection).new(@size)
    @size.times { @idle.send(@factory.call) }
  end

  # Yields an idle connection, waiting for one if there is none.
  def using(& : Connection -> T) : T forall T
    connection = @idle.receive
    begin
      yield connection
    ensure
      checked(connection).try { |checked| @idle.send(checked) }
    end
  end

  # Waits for every connection to come back, and closes them.
  def close : Nil
    (@size - @lost.get).times { @idle.receive.close }
    @idle.close
  end

  private def checked(connection : Connection) : Connection?
    return connection if connection.idle?
    Log.warn { "replacing a connection that came back inside a transaction" }
    connection.close
    @factory.call
  rescue exception
    # raising would replace the error of the block
    Log.error(exception: exception) { "opening a connection failed, the pool has one less" }
    @lost.add(1)
    nil
  end
end
