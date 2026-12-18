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
