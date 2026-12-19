# :nodoc:
#
# Checkpoints the WAL of a file database on a connection of its own, in a fiber on `CONTEXT`, a
# thread that checkpoints every database of the process, so that no commit waits for it.
# `Database` turns SQLite's automatic checkpoint off and calls `#commit` after each write.
#
# SQLite's own checkpoint runs inside the commit that takes the WAL past 1,000 pages and syncs the
# file twice, about 20 ms on a laptop's NVMe. The WAL only starts over at a write that finds no
# reader on an older snapshot, which busy readers rarely leave room for: then it stays past the
# limit and every commit checkpoints. One writer next to 8 readers of pages got 40 writes/s.
#
# A commit wakes it, at most once every `INTERVAL`, and so does a reader on an older snapshot that
# held pages back, every `INTERVAL` until they are copied; it sleeps while nothing is written. It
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
  # the most checkpoints per second is its inverse, each with two syncs of the file
  INTERVAL = 100.milliseconds

  # the size of the WAL from which a checkpoint restarts it, and to which SQLite truncates its file
  # when it starts over
  RESTART_BYTES = 64 << 20

  # how long a restart waits for the readers before it gives up until the next checkpoint, while
  # writers wait for it
  RESTART_TIMEOUT = 1.second

  OPTIMIZE_INTERVAL = 1.minute

  # The thread of the checkpoints of every database, started with the first one: a checkpoint
  # blocks its thread for its syncs, which is then none of the program's. A restart that waits for
  # the readers of one database, see `RESTART_TIMEOUT`, delays the checkpoints of the others. One
  # for all, as an `Isolated` context per database would cost a thread each, and Crystal 1.22.3
  # keeps the event loop of an ended one open: three file descriptors for each database opened and
  # closed.
  CONTEXT = Fiber::ExecutionContext::Concurrent.new("sqlite-checkpoints")

  @page_size : Int64
  # holds a wake-up for the commits since the last checkpoint; never closed, so that a commit
  # never fails
  @wake = Channel(Nil).new(1)
  # closed by `#close`, which ends a wait or a pause at once; nothing is sent on it
  @stop = Channel(Nil).new
  # whether anything was committed since the statistics were last brought up to date
  @written = Atomic(Bool).new(false)
  @optimized_at : Time::Instant
  # closed when the fiber ends
  @done = Channel(Nil).new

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
    CONTEXT.spawn(name: "sqlite-checkpoint") { run }
  end

  # Notes a commit for the next checkpoint. Never waits: a wake-up that is pending already
  # covers it. After `#close`, e.g. for a write that ran while the database closed, it does
  # nothing: the write connection checkpoints when it closes, after the writes.
  def commit : Nil
    @written.set(true)
    select
    when @wake.send(nil)
    else
    end
  end

  # Stops, after the checkpoint under way if there is one, and closes the connection.
  def close : Nil
    @stop.close
    @done.receive?
    @connection.close
  end

  private def run : Nil
    behind = false
    while wait(behind)
      behind = checkpoint
      optimize if optimize_in <= Time::Span.zero && @written.swap(false)
      break unless pause
    end
  ensure
    @done.close
  end

  # Sleeps for an `INTERVAL`, whose commits share the next checkpoint. False once closed.
  private def pause : Bool
    select
    when @stop.receive?
      false
    when timeout(INTERVAL)
      true
    end
  end

  # Waits for a commit, or for as long as pages that were held back or statistics wait for their
  # turn. False once closed.
  private def wait(behind : Bool) : Bool
    span = behind ? INTERVAL : (optimize_in if @written.get)
    return wait unless span
    select
    when @wake.receive
      true
    when @stop.receive?
      false
    when timeout(span)
      true
    end
  end

  # Waits for a commit. False once closed.
  private def wait : Bool
    select
    when @wake.receive
      true
    when @stop.receive?
      false
    end
  end

  # how long until the statistics may be brought up to date again
  private def optimize_in : Time::Span
    @optimize_interval - (Time.instant - @optimized_at)
  end

  private def optimize : Nil
    @optimized_at = Time.instant
    @optimize.call
  rescue exception
    # the next commit tries again
    Log.warn(exception: exception) { "updating the statistics failed" }
  end

  # Checkpoints, and returns whether a reader on an older snapshot held pages back, to be copied
  # later, even if nothing is committed.
  private def checkpoint : Bool
    busy, frames, copied = wal_checkpoint("PASSIVE")
    if busy == 0 && frames * @page_size >= RESTART_BYTES
      @write_lock.synchronize { wal_checkpoint("RESTART") }
    end
    copied < frames
  rescue exception
    # the next commit tries again
    Log.warn(exception: exception) { "the WAL checkpoint failed" }
    false
  end

  # Whether it gave up (1), as SQLite answers, the pages in the WAL and those of them in the file,
  # both -1 if it is no WAL.
  private def wal_checkpoint(mode : String) : {Int64, Int64, Int64}
    @connection.query_one("PRAGMA wal_checkpoint(#{mode})", as: {Int64, Int64, Int64})
  end
end
