# :nodoc:
#
# A fixed number of connections, all of them open for as long as the pool is: a connection that
# opens anew parses the schema again, and opening and closing takes locks on the file that others
# wait for.
#
# A connection is opened anew in two cases: when it comes back with a transaction open, e.g. after
# a `ROLLBACK` that failed, and after `#renew`, e.g. after an analysis: SQLite loads the statistics
# of the query planner with the schema, and an open connection keeps planning with those it loaded.
# If the new one fails to open, the old one stays and the next use tries again, so the pool never
# shrinks.
class Radbas::SQLite::Pool
  # counts the calls of `#renew`; each idle connection carries the count it was opened at
  @generation = Atomic(Int32).new(0)

  # Opens *size* connections with *factory*. If one fails to open, it closes those that did.
  def initialize(@size : Int32, &@factory : -> Connection)
    @idle = Channel({Connection, Int32}).new(@size)
    opened = [] of Connection
    begin
      @size.times { opened << @factory.call }
    rescue exception
      opened.each(&.close)
      raise exception
    end
    opened.each { |connection| @idle.send({connection, 0}) }
  end

  # Yields an idle connection, waiting for one if there is none. Raises an `Error` once the pool is
  # closed.
  def using(& : Connection -> T) : T forall T
    idle = @idle.receive? || raise Error.new("the pool is closed", LibSQLite::MISUSE)
    connection, generation = current(*idle)
    begin
      yield connection
    ensure
      @idle.send(returned(connection, generation))
    end
  end

  # Has every connection that is open now opened anew before it is next handed out. Never waits.
  def renew : Nil
    @generation.add(1)
  end

  # Waits for every connection to come back, and closes them. A second call does nothing.
  def close : Nil
    return if @idle.closed?
    @size.times { @idle.receive[0].close }
    @idle.close
  end

  # the connection to hand out: opened anew if it is older than the last `#renew`, or if a
  # replacement failed when it came back inside a transaction
  private def current(connection : Connection, generation : Int32) : {Connection, Int32}
    return {connection, generation} if generation == @generation.get && connection.idle?
    replace(connection, generation)
  end

  # the connection to put back, opened anew if it came back inside a transaction
  private def returned(connection : Connection, generation : Int32) : {Connection, Int32}
    return {connection, generation} if connection.idle?
    Log.warn { "replacing a connection that came back inside a transaction" }
    replace(connection, generation)
  end

  # Never raises, which would replace the error of the block: if the new connection fails to open,
  # it keeps the old one, which its next use tries to replace again.
  private def replace(connection : Connection, generation : Int32) : {Connection, Int32}
    current = @generation.get
    replacement = @factory.call
    connection.close
    {replacement, current}
  rescue exception
    Log.error(exception: exception) { "opening a connection anew failed, keeping the old one" }
    {connection, generation}
  end
end
