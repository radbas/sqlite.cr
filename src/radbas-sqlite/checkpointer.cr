# :nodoc:
#
# Checkpoints the WAL of a file database on a thread and a connection of its own, so that no commit
# waits for it. `Database` turns SQLite's automatic checkpoint off and calls `#commit` after each
# write.
#
# SQLite's own checkpoint runs inside the commit that takes the WAL past 1,000 pages and syncs the
# file twice, about 20 ms on a laptop's NVMe. The WAL only starts over at a write that finds no
# reader on an older snapshot, which busy readers rarely leave room for: then it stays past the
# limit and every commit checkpoints. One writer next to 8 readers of pages got 40 writes/s.
#
# Every `INTERVAL`, if anything was committed or a reader on an older snapshot held pages back, this
# checkpoints passively, which waits for nobody. Once the WAL holds `RESTART_BYTES`, it restarts it
# instead: it takes the write lock of the database, so writers wait as fibers, copies what came in
# since the last checkpoint, with its two syncs, and waits for the readers on older snapshots to
# finish, after which the next write starts the WAL over. Writers waited 50 to 90 ms for it on a
# laptop whose NVMe takes 20 ms for a sync, nearly all of it syncs and copying, once or twice a
# second under constant writes.
#
# At most every *optimize_interval*, if anything was committed, it also has the database bring the
# statistics of the query planner up to date, as `Database#optimize` does, so that a table filled
# after the start is planned with them.
class Radbas::SQLite::Checkpointer
  # the most checkpoints per second is its inverse, each with two syncs of the file. The thread
  # polls a flag instead of waiting on a channel: a send from another context didn't wake it.
  INTERVAL = 100.milliseconds

  # the size of the WAL from which a checkpoint restarts it, and to which SQLite truncates its file
  # when it starts over
  RESTART_BYTES = 64 << 20

  # how long a restart waits for the readers before it gives up until the next checkpoint, while
  # writers wait for it
  RESTART_TIMEOUT = 1.second

  OPTIMIZE_INTERVAL = 1.minute

  @page_size : Int64
  # whether a commit wasn't checkpointed yet, or a checkpoint couldn't copy every page
  @pending = Atomic(Bool).new(false)
  # whether anything was committed since the statistics were last brought up to date
  @written = Atomic(Bool).new(false)
  @optimized_at : Time::Instant
  @stopped = Atomic(Bool).new(false)
  @context : Fiber::ExecutionContext::Isolated

  # Checkpoints on *connection*, a connection of its own, which it closes. *write_lock* is the one
  # that the writes of the database take. The block brings the statistics up to date, and takes
  # the write lock itself.
  def initialize(
    @connection : Connection,
    @write_lock : Mutex,
    @optimize_interval : Time::Span = OPTIMIZE_INTERVAL,
    &@optimize : -> Nil
  )
    @optimized_at = Time.instant
    @connection.exec "PRAGMA busy_timeout=#{RESTART_TIMEOUT.total_milliseconds.to_i}"
    @page_size = @connection.query_one("PRAGMA page_size", as: Int64)
    @context = Fiber::ExecutionContext::Isolated.new("sqlite-checkpoint") { run }
  end

  # Notes a commit for the next checkpoint. Never waits.
  def commit : Nil
    @pending.set(true)
    @written.set(true)
  end

  # Stops, within an `INTERVAL`, and closes the connection.
  def close : Nil
    @stopped.set(true)
    @context.wait
    @connection.close
  end

  private def run : Nil
    until @stopped.get
      sleep INTERVAL
      checkpoint if @pending.swap(false)
      optimize if Time.instant - @optimized_at >= @optimize_interval && @written.swap(false)
    end
  end

  private def optimize : Nil
    @optimized_at = Time.instant
    @optimize.call
  rescue exception
    # the next commit tries again
    Log.warn(exception: exception) { "updating the statistics failed" }
  end

  private def checkpoint : Nil
    busy, frames, copied = wal_checkpoint("PASSIVE")
    # a reader on an older snapshot held pages back: copy them later, even if nothing is committed
    @pending.set(true) if copied < frames
    return unless busy == 0 && frames * @page_size >= RESTART_BYTES
    @write_lock.synchronize { wal_checkpoint("RESTART") }
  rescue exception
    # the next commit tries again
    Log.warn(exception: exception) { "the WAL checkpoint failed" }
  end

  # Whether it gave up (1), as SQLite answers, the pages in the WAL and those of them in the file,
  # both -1 if it is no WAL.
  private def wal_checkpoint(mode : String) : {Int64, Int64, Int64}
    @connection.query_one("PRAGMA wal_checkpoint(#{mode})", as: {Int64, Int64, Int64})
  end
end
