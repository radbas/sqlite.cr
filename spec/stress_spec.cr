require "./spec_helper"

private ACCOUNTS =        10
private BALANCE  = 1_000_i64

private class Rollback < Exception
end

private def total(transaction) : {Int64, Int64}
  transaction.query_one("SELECT sum(balance), count(*) FROM accounts", as: {Int64, Int64})
end

# Moves money between two accounts, logs it, and now and then credits an account in a savepoint
# that rolls back, or rolls the whole transfer back. Returns whether it committed.
private def transfer(database, random : Random) : Bool
  from, to = random.rand(1..ACCOUNTS), random.rand(1..ACCOUNTS)
  amount = random.rand(1..50)
  database.write do |transaction|
    transaction.exec "UPDATE accounts SET balance = balance - ? WHERE id = ?", amount, from
    transaction.exec "UPDATE accounts SET balance = balance + ? WHERE id = ?", amount, to
    transaction.exec "INSERT INTO log (from_id, to_id, amount) VALUES (?, ?, ?)", from, to, amount
    if random.rand(3) == 0
      begin
        database.write do |savepoint|
          savepoint.exec "UPDATE accounts SET balance = balance + 1000 WHERE id = ?", to
          raise Rollback.new
        end
      rescue Rollback
      end
    end
    total(transaction).should eq({ACCOUNTS * BALANCE, ACCOUNTS})
    raise Rollback.new if random.rand(10) == 0
  end
  true
rescue Rollback
  false
end

# Runs *count* workers on *context* and waits for them; raises the first error of one.
private def run_workers(context, count : Int32, &work : Int32 ->) : Nil
  done = Channel(Exception?).new
  count.times do |index|
    context.spawn do
      work.call(index)
      done.send(nil)
    rescue exception
      done.send(exception)
    end
  end
  errors = Array.new(count) { done.receive }.compact
  raise errors.first unless errors.empty?
end

describe "a database on several threads" do
  it "keeps every snapshot consistent under transfers, savepoints that roll back and analyses" do
    with_database do |database|
      database.write do |transaction|
        transaction.exec "CREATE TABLE accounts (id INTEGER PRIMARY KEY, balance INTEGER NOT NULL)"
        transaction.exec "CREATE TABLE log (id INTEGER PRIMARY KEY, from_id INTEGER, to_id INTEGER, amount INTEGER)"
        transaction.exec "CREATE INDEX log_from ON log (from_id)"
        ACCOUNTS.times { |index| transaction.exec "INSERT INTO accounts (id, balance) VALUES (?, ?)", index + 1, BALANCE }
      end
      context = Fiber::ExecutionContext::Parallel.new("stress", 8)
      deadline = Time.instant + 1.second
      committed = Atomic(Int64).new(0)
      reads = Atomic(Int64).new(0)
      # 4 writers, 11 readers, and one fiber that brings the statistics up to date, which has the
      # readers opened anew while the log grows
      run_workers(context, 16) do |index|
        random = Random.new(index)
        until Time.instant > deadline
          case index
          when 0..3
            committed.add(1) if transfer(database, random)
          when 4..14
            database.read do |transaction|
              total(transaction).should eq({ACCOUNTS * BALANCE, ACCOUNTS})
              logged = transaction.scalar("SELECT count(*) FROM log")
              Fiber.yield # writers commit meanwhile
              transaction.scalar("SELECT count(*) FROM log").should eq logged
            end
            reads.add(1)
          else
            database.optimize
            sleep 10.milliseconds
          end
          Fiber.yield
        end
      end
      committed.get.should be > 100
      reads.get.should be > 100
      database.read do |transaction|
        total(transaction).should eq({ACCOUNTS * BALANCE, ACCOUNTS})
        transaction.scalar("SELECT count(*) FROM log").should eq committed.get
        transaction.scalar("SELECT count(*) FROM sqlite_stat1 WHERE tbl = 'log'").as(Int64).should be > 0
        transaction.scalar("PRAGMA integrity_check").should eq "ok"
      end
    end
  end

  it "ends every read and write with MisuseError when it closes under load" do
    with_path do |path|
      database = Radbas::SQLite::Database.new(path)
      database.write(&.exec("CREATE TABLE notes (id INTEGER PRIMARY KEY, text TEXT NOT NULL)"))
      context = Fiber::ExecutionContext::Parallel.new("closing", 8)
      ended = Channel(Exception).new
      16.times do |index|
        context.spawn do
          loop do
            if index.even?
              database.write(&.exec("INSERT INTO notes (text) VALUES (?)", "note #{index}"))
            else
              database.read(&.scalar("SELECT count(*) FROM notes"))
            end
            Fiber.yield
          end
        rescue exception
          ended.send(exception)
        end
      end
      sleep 200.milliseconds
      database.close
      16.times do
        select
        when exception = ended.receive
          raise exception unless exception.is_a?(Radbas::SQLite::MisuseError)
        when timeout(5.seconds)
          fail "a worker still runs 5 s after the database closed"
        end
      end
      reopened = Radbas::SQLite::Database.new(path)
      reopened.read do |transaction|
        transaction.scalar("SELECT count(*) FROM notes").as(Int64).should be > 0
        transaction.scalar("PRAGMA integrity_check").should eq "ok"
      end
      reopened.close
      File.exists?("#{path}-wal").should be_false
    end
  end
end
