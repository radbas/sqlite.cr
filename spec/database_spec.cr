require "./spec_helper"

private def create_table(database) : Nil
  database.write { |transaction| transaction.exec "CREATE TABLE notes (id INTEGER PRIMARY KEY, text TEXT NOT NULL)" }
end

private def count(database) : Int64
  database.read { |transaction| transaction.query_one("SELECT count(*) FROM notes", as: Int64) }
end

private def insert(transaction, text = "note") : Nil
  transaction.exec "INSERT INTO notes (text) VALUES (?)", text
end

# Inserts a note and returns from inside the write.
private def insert_and_return(database) : Symbol
  database.write do |transaction|
    insert(transaction)
    return :returned
  end
  :finished
end

# Counts the notes, returning from inside the read.
private def count_and_return(database) : Int64
  database.read do |transaction|
    return transaction.query_one("SELECT count(*) FROM notes", as: Int64)
  end
end

# Inserts a note in a savepoint and returns from inside it.
private def insert_nested_and_return(database) : Symbol
  database.write do |transaction|
    insert(transaction)
    return :returned
  end
  :finished
end

# A table with statistics of a single row, under which SQLite scans it for `a = ? AND b = ?`.
private def create_pairs(database) : Nil
  database.write(&.exec_script(<<-SQL))
    CREATE TABLE pairs (id INTEGER PRIMARY KEY, a TEXT, b TEXT);
    CREATE INDEX pairs_a ON pairs (a);
    CREATE INDEX pairs_b ON pairs (b);
    INSERT INTO pairs (a, b) VALUES ('x', 'y');
    ANALYZE;
    SQL
end

# 2,000 rows more, all with the same `a` and each with a `b` of its own: analyzed, `b` finds a row
# through its index.
private def insert_pairs(database) : Nil
  database.write(&.exec(<<-SQL))
    WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2000)
    INSERT INTO pairs (a, b) SELECT 'x', 'b' || i FROM n
    SQL
end

# How a read connection plans the query of a pair.
private def plan(database) : String
  database.read(&.query_all("EXPLAIN QUERY PLAN SELECT id FROM pairs WHERE a = 'x' AND b = 'y'", &.read(String, 3))).join(" ")
end

describe Radbas::SQLite::Database do
  it "creates the directory of the file" do
    with_database do |_, path|
      File.exists?(path).should be_true
    end
  end

  it "opens a file database in WAL mode with foreign keys" do
    with_database do |database|
      database.read do |transaction|
        transaction.scalar("PRAGMA journal_mode").should eq "wal"
        transaction.scalar("PRAGMA foreign_keys").should eq 1
      end
    end
  end

  it "syncs each commit with synchronous: :full" do
    with_database do |database|
      database.write(&.scalar("PRAGMA synchronous")).should eq 1 # NORMAL
      database.read(&.scalar("PRAGMA synchronous")).should eq 1
    end
    with_path do |path|
      database = Radbas::SQLite::Database.new(path, synchronous: :full)
      database.write(&.scalar("PRAGMA synchronous")).should eq 2 # FULL
      database.read(&.scalar("PRAGMA synchronous")).should eq 2
      database.close
    end
  end

  it "turns SQLite's checkpoints off unless asked for" do
    with_database do |database|
      database.read(&.scalar("PRAGMA wal_autocheckpoint")).should eq 0
      database.write(&.scalar("PRAGMA wal_autocheckpoint")).should eq 0
    end
    with_path do |path|
      database = Radbas::SQLite::Database.new(path, checkpoints: false)
      database.write(&.scalar("PRAGMA wal_autocheckpoint")).should eq 1000
      database.close
    end
  end

  it "refuses a pool without connections" do
    expect_raises(ArgumentError) { Radbas::SQLite::Database.new(":memory:", pool_size: 0) }
  end

  # SQLite would open a temporary database of its own for each connection.
  it "refuses an empty path" do
    expect_raises(ArgumentError, "empty path") { Radbas::SQLite::Database.new("") }
  end

  describe "#write" do
    it "commits when the block returns, and returns its value" do
      with_database do |database|
        create_table(database)
        database.write { |transaction| insert(transaction); 42 }.should eq 42
        count(database).should eq 1
      end
    end

    it "rolls back when the block raises" do
      with_database do |database|
        create_table(database)
        expect_raises(Exception, "boom") do
          database.write { |transaction| insert(transaction); raise "boom" }
        end
        count(database).should eq 0
      end
    end

    it "nests a write as a savepoint, which rolls back alone" do
      with_database do |database|
        create_table(database)
        database.write do |outer|
          outer.depth.should eq 0
          insert(outer, "outer")
          expect_raises(Exception, "inner") do
            database.write do |inner|
              inner.depth.should eq 1
              inner.connection.should be outer.connection
              insert(inner, "inner")
              raise "inner"
            end
          end
          database.write { |inner| insert(inner, "kept") }
        end
        database.read do |transaction|
          transaction.query_all("SELECT text FROM notes ORDER BY id", as: String).should eq %w[outer kept]
        end
      end
    end

    it "raises inside a read" do
      with_database do |database|
        database.read do
          expect_raises(Radbas::SQLite::MisuseError, "write inside a read") { database.write { } }
        end
      end
    end

    # A `return` or `break` skips what follows the block: the transaction was neither committed nor
    # rolled back, and the write connection was replaced, which dropped the write.
    it "commits when the block ends with return or break" do
      with_database do |database|
        create_table(database)
        writer = database.@writer
        insert_and_return(database).should eq :returned
        database.write { |transaction| insert(transaction); break }
        count(database).should eq 2
        database.@writer.should be writer
      end
    end

    it "releases a savepoint whose block ends with return" do
      with_database do |database|
        create_table(database)
        database.write do |outer|
          insert_nested_and_return(database).should eq :returned
          database.current.should be outer
          outer.connection.scalar("SELECT count(*) FROM notes").should eq 1
          expect_raises(Exception, "inner") { database.write { raise "inner" } }
        end
        count(database).should eq 1
      end
    end

    it "stays usable after a commit that failed" do
      with_database do |database|
        create_table(database)
        # ends the transaction, so that COMMIT and ROLLBACK fail after the block
        expect_raises(Radbas::SQLite::Error, /no transaction is active/) do
          database.write { |transaction| insert(transaction, "committed early"); transaction.exec "COMMIT" }
        end
        database.write { |transaction| insert(transaction) }
        count(database).should eq 2
      end
    end

    it "runs concurrent writes one after the other" do
      with_database do |database|
        create_table(database)
        database.write do |transaction|
          transaction.exec "CREATE TABLE counter (value INTEGER NOT NULL)"
          transaction.exec "INSERT INTO counter VALUES (0)"
        end
        done = Channel(Exception?).new
        20.times do
          spawn do
            database.write do |transaction|
              value = transaction.query_one("SELECT value FROM counter", as: Int64)
              Fiber.yield
              transaction.exec "UPDATE counter SET value = ?", value + 1
            end
            done.send(nil)
          rescue exception
            done.send(exception)
          end
        end
        20.times { done.receive.try { |exception| raise exception } }
        database.read(&.scalar("SELECT value FROM counter")).should eq 20
      end
    end
    it "runs writes of several threads without SQLITE_BUSY" do
      with_database do |database|
        create_table(database)
        context = Fiber::ExecutionContext::Parallel.new("writers", 4)
        done = Channel(Exception?).new
        100.times do |index|
          context.spawn do
            database.write do |transaction|
              insert(transaction, index.to_s)
              database.write { |inner| insert(inner, "nested #{index}") }
            end
            database.read(&.scalar("SELECT count(*) FROM notes"))
            done.send(nil)
          rescue exception
            done.send(exception)
          end
        end
        100.times { done.receive.try { |exception| raise exception } }
        count(database).should eq 200
      end
    end
  end

  describe Radbas::SQLite::Transaction do
    it "runs the statements of its connection, with arguments one by one or as a list" do
      with_database do |database|
        create_table(database)
        database.write do |transaction|
          transaction.exec("INSERT INTO notes (text) VALUES (?), (?)", args: ["a", "b"]).should eq 2
          transaction.exec("INSERT INTO notes (text) VALUES (?)", "c").should eq 1
          transaction.last_insert_id.should eq 3
        end
        database.read do |transaction|
          args = [1] of Radbas::SQLite::Argument
          transaction.query_all("SELECT text FROM notes WHERE id > ?", args: args, as: String).should eq ["b", "c"]
          transaction.query_one("SELECT text FROM notes WHERE id = ?", args: [1], as: String).should eq "a"
          transaction.query_one?("SELECT text FROM notes WHERE id = ?", 4, as: String).should be_nil
          transaction.scalar("SELECT count(*) FROM notes WHERE id < ?", args: [3]).should eq 2
          texts = [] of String
          transaction.query("SELECT text FROM notes WHERE id = ?", args: [2]) { |row| texts << row.read(String) }
          texts.should eq ["b"]
          transaction.query_one("SELECT id, text FROM notes WHERE id = ?", 2) { |row| {row.read(Int64), row.read(String)} }
            .should eq({2, "b"})
          transaction.query_one?("SELECT text FROM notes WHERE id = ?", args: [4], &.read(String)).should be_nil
          transaction.query_all("SELECT text FROM notes ORDER BY id", &.read(String)).should eq ["a", "b", "c"]
        end
      end
    end

    it "returns no changes for a statement that changes no rows itself" do
      with_database do |database|
        create_table(database)
        database.write do |transaction|
          insert(transaction)
          transaction.exec("CREATE TABLE tags (name TEXT)").should eq 0
          transaction.exec("UPDATE notes SET text = 'x' WHERE id = 42").should eq 0
          transaction.exec("DELETE FROM notes").should eq 1
        end
      end
    end

    # its connection is back in the pool, and maybe in use by a fiber on another thread
    it "raises when used after its block" do
      with_database do |database|
        create_table(database)
        {database.read(&.itself), database.write(&.itself)}.each do |transaction|
          {
            -> { transaction.exec("SELECT 1") },
            -> { transaction.scalar("SELECT 1") },
            -> { transaction.query("SELECT 1") { } },
            -> { transaction.query_one("SELECT 1", as: Int64) },
            -> { transaction.query_all("SELECT 1", &.read(Int64)) },
            -> { transaction.exec_script("SELECT 1") },
            -> { transaction.last_insert_id },
          }.each do |call|
            error = expect_raises(Radbas::SQLite::MisuseError, "the transaction ended") { call.call }
            error.code.should eq 21 # SQLITE_MISUSE
          end
        end
        count(database).should eq 0
      end
    end

    it "raises when used from another fiber, which starts a transaction of its own instead" do
      with_database do |database|
        create_table(database)
        database.write do |transaction|
          result = Channel(Exception | Int64).new
          spawn do
            result.send(transaction.scalar("SELECT count(*) FROM notes").as(Int64))
          rescue exception
            result.send(exception)
          end
          result.receive.should be_a(Radbas::SQLite::MisuseError)
          insert(transaction)
        end
        count(database).should eq 1
      end
    end

    it "ends a savepoint with its block, while the transaction around it goes on" do
      with_database do |database|
        create_table(database)
        database.write do |outer|
          inner = database.write(&.itself)
          expect_raises(Radbas::SQLite::MisuseError, "the transaction ended") { insert(inner) }
          insert(outer)
        end
        count(database).should eq 1
      end
    end
  end

  describe "#read" do
    it "returns the value of the block in a read-only transaction" do
      with_database do |database|
        database.read do |transaction|
          transaction.writable?.should be_false
          database.current.should be transaction
          1
        end.should eq 1
        database.current.should be_nil
      end
    end

    it "refuses to write" do
      with_database do |database|
        create_table(database)
        expect_raises(Radbas::SQLite::Error, /readonly database/) { database.read { |transaction| insert(transaction) } }
      end
    end

    it "joins a transaction of the current fiber" do
      with_database do |database|
        create_table(database)
        database.write do |outer|
          insert(outer)
          database.read do |transaction|
            transaction.should be outer
            transaction.scalar("SELECT count(*) FROM notes").should eq 1
          end
        end
      end
    end

    it "keeps the connection when the block ends with return" do
      with_path do |path|
        database = Radbas::SQLite::Database.new(path, pool_size: 1)
        create_table(database)
        reader = database.read(&.connection)
        count_and_return(database).should eq 0
        database.read(&.connection).should be reader
        database.close
      end
      # a single connection, which a read left inside its transaction refused the next write
      database = Radbas::SQLite::Database.new(":memory:")
      create_table(database)
      count_and_return(database).should eq 0
      database.write { |transaction| insert(transaction) }
      count(database).should eq 1
      database.close
    end

    it "doesn't see a write that isn't committed" do
      with_database do |database|
        create_table(database)
        written = Channel(Nil).new
        counted = Channel(Nil).new
        spawn do
          database.write do |transaction|
            insert(transaction)
            written.send(nil)
            counted.receive
          end
        end
        written.receive
        count(database).should eq 0
        counted.send(nil)
      end
    end
  end

  describe "#optimize" do
    it "analyzes the tables" do
      with_database do |database|
        create_table(database)
        database.write { |transaction| 100.times { insert(transaction) } }
        database.write { |transaction| transaction.exec "CREATE INDEX notes_text ON notes (text)" }
        database.optimize
      end
    end

    # An analysis changes the schema version only when it creates SQLite's tables of statistics, here
    # already there: an open connection kept planning with the statistics it loaded first.
    it "has the read connections plan with the new statistics" do
      with_path do |path|
        database = Radbas::SQLite::Database.new(path, pool_size: 1, checkpoints: false)
        create_pairs(database)
        reader = database.read(&.connection)
        plan(database).should contain "SCAN pairs"

        insert_pairs(database)
        database.optimize
        plan(database).should contain "USING INDEX pairs_b"
        database.read(&.connection).should_not be reader
        database.close
      end
    end

    it "keeps the read connections while the statistics are current" do
      with_path do |path|
        database = Radbas::SQLite::Database.new(path, pool_size: 1, checkpoints: false)
        create_pairs(database)
        reader = database.read(&.connection)
        database.optimize
        database.read(&.connection).should be reader
        database.close
      end
    end

    it "raises inside a write" do
      with_database do |database|
        database.write do
          expect_raises(Radbas::SQLite::MisuseError, "optimize inside a transaction") { database.optimize }
        end
      end
    end

    # Its own transaction would have ended the read as the current one, and in memory, where a read
    # holds the write lock, it would have locked it twice.
    it "raises inside a read, which stays the current transaction" do
      with_database do |database|
        database.read do |transaction|
          expect_raises(Radbas::SQLite::MisuseError, "optimize inside a transaction") { database.optimize }
          database.current.should be transaction
        end
      end
      database = Radbas::SQLite::Database.new(":memory:")
      database.read do
        expect_raises(Radbas::SQLite::MisuseError, "optimize inside a transaction") { database.optimize }
      end
      database.close
    end
  end

  describe "statistics of the checkpoints" do
    it "has the read connections plan with the statistics that the checkpointer gathered" do
      with_path do |path|
        database = Radbas::SQLite::Database.new(path, pool_size: 1, optimize_interval: 0.seconds)
        create_pairs(database)
        plan(database).should contain "SCAN pairs"

        insert_pairs(database)
        deadline = Time.instant + 5.seconds
        until plan(database).includes?("USING INDEX pairs_b") || Time.instant > deadline
          sleep 10.milliseconds
        end
        plan(database).should contain "USING INDEX pairs_b"
        database.close
      end
    end
  end

  describe "#close" do
    it "checkpoints the WAL into the file and deletes it" do
      dir = File.tempname("radbas-sqlite")
      path = File.join(dir, "test.db")
      database = Radbas::SQLite::Database.new(path)
      create_table(database)
      database.write { |transaction| insert(transaction) }
      File.exists?("#{path}-wal").should be_true
      database.close
      File.exists?("#{path}-wal").should be_false

      reopened = Radbas::SQLite::Database.new(path)
      count(reopened).should eq 1
      reopened.close
    ensure
      FileUtils.rm_rf(dir) if dir
    end

    # A second close closed the connection of the checkpoints again, and a write after the close
    # passed SQLite a connection that it had freed.
    it "does nothing a second time, and has reads and writes raise afterwards" do
      [true, false].each do |memory|
        with_path do |path|
          database = Radbas::SQLite::Database.new(memory ? ":memory:" : path)
          database.close
          database.close
          {-> { database.read { } }, -> { database.write { } }, -> { database.optimize }}.each do |call|
            error = expect_raises(Radbas::SQLite::MisuseError, "the database is closed") { call.call }
            error.code.should eq 21 # SQLITE_MISUSE
          end
        end
      end
    end

    it "raises inside a transaction, whose connection it would wait for" do
      with_database do |database|
        database.read do
          expect_raises(Radbas::SQLite::MisuseError, "close inside a transaction") { database.close }
        end
      end
    end
  end

  context "with checkpoints" do
    it "copies the WAL into the file after a commit" do
      with_database do |database, path|
        create_table(database)
        database.write { |transaction| 100.times { insert(transaction) } }
        sleep Radbas::SQLite::Checkpointer::INTERVAL * 3
        _, wal, copied = database.read do |transaction|
          transaction.query_one("PRAGMA wal_checkpoint(PASSIVE)", as: {Int64, Int64, Int64})
        end
        copied.should eq wal
        File.exists?(path).should be_true
      end
    end
  end

  context "in memory" do
    it "shares one database between all calls" do
      database = Radbas::SQLite::Database.new(":memory:")
      create_table(database)
      database.write { |transaction| insert(transaction) }
      count(database).should eq 1
      database.close
    end
  end
end
