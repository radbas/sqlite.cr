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
    expect_raises(ArgumentError) { Radbas::SQLite::Database.new(":memory:", 0) }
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
          expect_raises(ArgumentError, "write inside a read") { database.write { } }
        end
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
