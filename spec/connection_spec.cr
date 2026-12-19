require "./spec_helper"

private record Note, id : Int64, text : String

private def note(row : Radbas::SQLite::Row) : Note
  Note.new(row.read(Int64), row.read(String))
end

private def with_connection(&)
  connection = Radbas::SQLite::Connection.new(":memory:")
  connection.exec "CREATE TABLE notes (id INTEGER PRIMARY KEY, text TEXT NOT NULL UNIQUE)"
  yield connection
ensure
  connection.try &.close
end

describe Radbas::SQLite::Connection do
  it "raises the error of a file it can't open" do
    error = expect_raises(Radbas::SQLite::Error, /unable to open/) do
      Radbas::SQLite::Connection.new("/nonexistent/directory/test.db")
    end
    error.code.should eq 14 # SQLITE_CANTOPEN
  end

  describe "#close" do
    # SQLite frees the connection: a call with it afterwards would read freed memory.
    it "does nothing a second time, and has the calls raise afterwards" do
      connection = Radbas::SQLite::Connection.new(":memory:")
      connection.scalar("SELECT 1")
      connection.close
      connection.close
      connection.closed?.should be_true
      connection.idle?.should be_true
      {
        -> { connection.exec("SELECT 1") },
        -> { connection.scalar("SELECT 1") },
        -> { connection.exec_script("SELECT 1") },
        -> { connection.last_insert_id },
      }.each do |call|
        error = expect_raises(Radbas::SQLite::MisuseError, "the connection is closed") { call.call }
        error.code.should eq 21 # SQLITE_MISUSE
      end
    end
  end

  describe "#exec" do
    it "returns the number of changed rows, and the rowid of an insert" do
      with_connection do |connection|
        connection.exec("INSERT INTO notes (text) VALUES (?), (?)", "a", "b").should eq 2
        connection.last_insert_id.should eq 2
        connection.exec("UPDATE notes SET text = text || '!'").should eq 2
      end
    end

    it "raises for a number of arguments other than the parameters" do
      with_connection do |connection|
        expect_raises(ArgumentError, "1 parameters, got 0 arguments") do
          connection.exec "INSERT INTO notes (text) VALUES (?)"
        end
        expect_raises(ArgumentError, "1 parameters, got 2 arguments") do
          connection.exec "INSERT INTO notes (text) VALUES (?)", "a", "b"
        end
      end
    end

    it "refuses more than one statement" do
      with_connection do |connection|
        expect_raises(ArgumentError, /more than one statement/) do
          connection.exec "INSERT INTO notes (text) VALUES ('a'); DELETE FROM notes"
        end
        connection.exec("INSERT INTO notes (text) VALUES ('a');  \n").should eq 1
        connection.exec("INSERT INTO notes (text) VALUES ('b'); -- a note\n/* and another */").should eq 1
        expect_raises(ArgumentError, /more than one statement/) do
          connection.exec "INSERT INTO notes (text) VALUES ('a'); -- a note\nDELETE FROM notes"
        end
      end
    end

    it "raises an error with the extended code and the SQL" do
      with_connection do |connection|
        connection.exec "INSERT INTO notes (text) VALUES ('a')"
        error = expect_raises(Radbas::SQLite::ConstraintError, /UNIQUE constraint failed: notes.text/) do
          connection.exec "INSERT INTO notes (text) VALUES (?)", "a"
        end
        error.code.should eq 19            # SQLITE_CONSTRAINT
        error.extended_code.should eq 2067 # SQLITE_CONSTRAINT_UNIQUE
        error.sql.should eq "INSERT INTO notes (text) VALUES (?)"
      end
    end

    it "resets a statement whose step failed" do
      with_connection do |connection|
        connection.exec "INSERT INTO notes (text) VALUES ('a')"
        expect_raises(Radbas::SQLite::ConstraintError) { connection.exec "INSERT INTO notes (text) VALUES ('a')" }
        statements(connection)[1].should eq 0
        connection.exec "BEGIN"
        connection.exec "INSERT INTO notes (text) VALUES ('b')"
        connection.exec "COMMIT"
        connection.idle?.should be_true
      end
    end

    # crystal-sqlite3 #115: a write refused with SQLITE_BUSY left its statement active, which kept a
    # read snapshot open, so the connection never saw later commits and couldn't commit
    it "sees the commits of others after a write that found the database locked" do
      with_path do |path|
        connection = Radbas::SQLite::Connection.new(path)
        other = Radbas::SQLite::Connection.new(path)
        begin
          connection.exec_script "PRAGMA journal_mode=wal; PRAGMA busy_timeout=0; CREATE TABLE t (v TEXT); INSERT INTO t VALUES ('first');"
          other.exec "BEGIN IMMEDIATE"
          expect_raises(Radbas::SQLite::BusyError, /database is locked/) do
            connection.exec "UPDATE t SET v = ?", "refused"
          end
          other.exec "UPDATE t SET v = 'second'"
          other.exec "COMMIT"

          statements(connection)[1].should eq 0
          connection.query_one("SELECT v FROM t", as: String).should eq "second"
          connection.exec "BEGIN IMMEDIATE"
          connection.exec "UPDATE t SET v = ?", "third"
          connection.exec "COMMIT"
          other.query_one("SELECT v FROM t", as: String).should eq "third"
        ensure
          connection.close
          other.close
        end
      end
    end
  end

  describe "#exec_script" do
    it "runs every statement" do
      with_connection do |connection|
        connection.exec_script <<-SQL
          CREATE TABLE a (x INTEGER);
          CREATE TABLE b (y INTEGER);
          INSERT INTO a VALUES (1), (2);
          SQL
        connection.query_one("SELECT count(*) FROM a", as: Int64).should eq 2
        connection.query_one("SELECT count(*) FROM sqlite_master WHERE name = 'b'", as: Int64).should eq 1
      end
    end

    it "raises at the first statement that fails" do
      with_connection do |connection|
        expect_raises(Radbas::SQLite::Error, /no such table: missing/) do
          connection.exec_script "INSERT INTO notes (text) VALUES ('a'); SELECT * FROM missing; INSERT INTO notes (text) VALUES ('b');"
        end
        connection.query_all("SELECT text FROM notes", as: String).should eq ["a"]
      end
    end
  end

  describe "#query" do
    it "yields every row" do
      with_connection do |connection|
        connection.exec "INSERT INTO notes (text) VALUES ('a'), ('b')"
        texts = [] of String
        connection.query("SELECT text FROM notes WHERE id >= ? ORDER BY id", 1) { |row| texts << row.read(String) }
        texts.should eq %w[a b]
      end
    end

    # crystal-sqlite3 #70: the inner query reset the statement of the outer one
    it "runs the same query inside its rows" do
      with_connection do |connection|
        connection.exec "INSERT INTO notes (text) VALUES ('a'), ('b'), ('c')"
        before = statements(connection)[0]
        pairs = [] of {String, Int64}
        connection.query("SELECT text FROM notes ORDER BY id") do |row|
          count = 0_i64
          connection.query("SELECT text FROM notes ORDER BY id") { count += 1 }
          pairs << {row.read(String), count}
        end
        pairs.should eq [{"a", 3}, {"b", 3}, {"c", 3}]
        # the inner ones finalized, the outer one cached
        statements(connection).should eq({before + 1, 0})
      end
    end

    # the query went on with a statement that close had freed
    it "refuses to close the connection inside its rows" do
      with_connection do |connection|
        connection.exec "INSERT INTO notes (text) VALUES ('a'), ('b')"
        texts = [] of String
        connection.query("SELECT text FROM notes ORDER BY id") do |row|
          expect_raises(Radbas::SQLite::MisuseError, "close inside a query") { connection.close }
          texts << row.read(String)
        end
        texts.should eq %w[a b]
        connection.close
        connection.closed?.should be_true
      end
    end

    it "resets the statement when the block raises" do
      with_connection do |connection|
        connection.exec "INSERT INTO notes (text) VALUES ('a'), ('b')"
        expect_raises(Exception, "stop") do
          connection.query("SELECT text FROM notes") { raise "stop" }
        end
        statements(connection)[1].should eq 0
        connection.idle?.should be_true
      end
    end
  end

  describe "#query_one" do
    it "reads the first row" do
      with_connection do |connection|
        connection.exec "INSERT INTO notes (text) VALUES ('a')"
        connection.query_one("SELECT id, text FROM notes", as: {Int64, String}).should eq({1, "a"})
      end
    end

    it "raises for no rows" do
      with_connection do |connection|
        expect_raises(Radbas::SQLite::NoRowsError) { connection.query_one("SELECT text FROM notes", as: String) }
        connection.query_one?("SELECT text FROM notes", as: String).should be_nil
      end
    end
  end

  describe "mapping rows with a block" do
    it "maps the first row, or every row" do
      with_connection do |connection|
        connection.exec "INSERT INTO notes (text) VALUES ('a'), ('b')"
        sql = "SELECT id, text FROM notes ORDER BY id"
        connection.query_one(sql) { |row| Note.new(row.read(Int64), row.read(String)) }.should eq Note.new(1, "a")
        connection.query_one?("#{sql} DESC", &->note(Radbas::SQLite::Row)).should eq Note.new(2, "b")
        connection.query_all(sql, &->note(Radbas::SQLite::Row)).should eq [Note.new(1, "a"), Note.new(2, "b")]
        connection.query_all("SELECT id, text FROM notes WHERE id > ?", args: [1], &->note(Radbas::SQLite::Row))
          .should eq [Note.new(2, "b")]
        statements(connection)[1].should eq 0
      end
    end

    it "raises for no rows, or returns nil or none" do
      with_connection do |connection|
        sql = "SELECT id, text FROM notes"
        expect_raises(Radbas::SQLite::NoRowsError) { connection.query_one(sql, &->note(Radbas::SQLite::Row)) }
        connection.query_one?(sql, &->note(Radbas::SQLite::Row)).should be_nil
        connection.query_all(sql, &->note(Radbas::SQLite::Row)).should be_empty
      end
    end

    it "resets the statement when the block raises" do
      with_connection do |connection|
        connection.exec "INSERT INTO notes (text) VALUES ('a')"
        expect_raises(Exception, "mapping failed") do
          connection.query_all("SELECT id, text FROM notes") { |_row| raise "mapping failed" }
        end
        statements(connection)[1].should eq 0
      end
    end
  end

  describe "#scalar" do
    it "returns the first column as SQLite stores it" do
      with_connection do |connection|
        connection.scalar("SELECT 1").should eq 1_i64
        connection.scalar("SELECT 1.5").should eq 1.5
        connection.scalar("SELECT 'a'").should eq "a"
        connection.scalar("SELECT x'0102'").should eq Bytes[1, 2]
        connection.scalar("SELECT NULL").should be_nil
      end
    end
  end

  describe "args" do
    it "binds a list built at runtime" do
      with_connection do |connection|
        inserted = [] of Radbas::SQLite::Argument
        inserted.push("a", "b")
        connection.exec("INSERT INTO notes (text) VALUES (?), (?)", args: inserted).should eq 2
        connection.query_all("SELECT text FROM notes WHERE id > ? ORDER BY id", args: [0], as: String).should eq ["a", "b"]
        connection.query_one("SELECT id FROM notes WHERE text = ?", args: ["b"], as: Int64).should eq 2
        connection.query_one?("SELECT id FROM notes WHERE text = ?", args: ["c"], as: Int64).should be_nil
        connection.scalar("SELECT count(*) FROM notes", args: [] of Radbas::SQLite::Argument).should eq 2
        texts = [] of String
        connection.query("SELECT text FROM notes WHERE id IN (?, ?)", args: {1, 2}) { |row| texts << row.read(String) }
        texts.should eq ["a", "b"]
      end
    end

    it "binds each type of argument" do
      with_connection do |connection|
        time = Time.utc(2026, 12, 1, 9, 30)
        args = [nil, true, 1, 2_i64, 1.5, "a", Bytes[1], time] of Radbas::SQLite::Argument
        values = connection.query_one("SELECT ?, ?, ?, ?, ?, ?, ?, ?", args: args,
          as: {String?, Bool, Int32, Int64, Float64, String, Bytes, Time})
        values.should eq({nil, true, 1, 2_i64, 1.5, "a", Bytes[1], time})
      end
    end

    it "raises for a number of arguments other than the parameters" do
      with_connection do |connection|
        expect_raises(ArgumentError, "1 parameters, got 2 arguments") do
          connection.exec "INSERT INTO notes (text) VALUES (?)", args: ["a", "b"]
        end
      end
    end

    it "refuses arguments given both ways" do
      with_connection do |connection|
        expect_raises(ArgumentError, /pass one or the other/) do
          connection.exec "INSERT INTO notes (text) VALUES (?)", "a", args: ["b"]
        end
        connection.scalar("SELECT count(*) FROM notes").should eq 0
      end
    end
  end

  describe "the statement cache" do
    it "keeps at most its size of statements" do
      connection = Radbas::SQLite::Connection.new(":memory:", cache_size: 10)
      100.times { |index| connection.scalar("SELECT #{index}").should eq index }
      statements(connection).should eq({10, 0})
      connection.close
    end

    # `sqlite3_clear_bindings` expires a statement whose plan depends on a parameter, here the
    # `LIMIT`, and the next run prepared it again. Another value of that parameter still does.
    it "doesn't prepare a statement again for a run with the same values" do
      connection = Radbas::SQLite::Connection.new(":memory:")
      connection.exec_script("CREATE TABLE notes (id INTEGER PRIMARY KEY, text TEXT);")
      page = -> { connection.query_all("SELECT id FROM notes ORDER BY id LIMIT ?", 50, as: Int64) }
      page.call
      before = reprepares(connection)
      4.times { page.call }
      reprepares(connection).should eq before
      connection.close
    end
  end
end
