require "spec"
require "file_utils"
require "../src/radbas-sqlite"

Log.setup(:none)

# A new file database in a directory of its own, closed and deleted after the block.
def with_database(&)
  dir = File.tempname("radbas-sqlite")
  path = File.join(dir, "test.db")
  database = Radbas::SQLite::Database.new(path)
  begin
    yield database, path
  ensure
    database.close
    FileUtils.rm_rf(dir)
  end
end

# The prepared statements of *connection*, and how many of them are active: stepped, and neither
# done nor reset.
def statements(connection : Radbas::SQLite::Connection) : {Int32, Int32}
  total = active = 0
  statement = Radbas::SQLite::LibSQLite.next_stmt(connection, Pointer(Void).null.as(Radbas::SQLite::LibSQLite::Stmt))
  until statement.null?
    total += 1
    active += 1 unless Radbas::SQLite::LibSQLite.stmt_busy(statement) == 0
    statement = Radbas::SQLite::LibSQLite.next_stmt(connection, statement)
  end
  {total, active}
end

lib Radbas::SQLite::LibSQLite
  SQLITE_STMTSTATUS_REPREPARE = 5

  fun stmt_status = sqlite3_stmt_status(stmt : Stmt, op : Int32, reset : Int32) : Int32
end

# How many times the statements of *connection* were prepared again, e.g. after they expired.
def reprepares(connection : Radbas::SQLite::Connection) : Int32
  total = 0
  statement = Radbas::SQLite::LibSQLite.next_stmt(connection, Pointer(Void).null.as(Radbas::SQLite::LibSQLite::Stmt))
  until statement.null?
    total += Radbas::SQLite::LibSQLite.stmt_status(statement, Radbas::SQLite::LibSQLite::SQLITE_STMTSTATUS_REPREPARE, 0)
    statement = Radbas::SQLite::LibSQLite.next_stmt(connection, statement)
  end
  total
end

# A new file in a directory of its own, deleted with the directory after the block.
def with_path(&)
  dir = File.tempname("radbas-sqlite")
  Dir.mkdir_p(dir)
  yield File.join(dir, "test.db")
ensure
  FileUtils.rm_rf(dir) if dir
end
