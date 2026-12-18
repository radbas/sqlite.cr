# Creates and updates a schema, tracked in `PRAGMA user_version`.
#
# Each migration is an SQL script, e.g. embedded at compile time. Migrations are only ever
# appended: the position of a script is its version, so the first one takes a database to version 1.
# A script holds the DDL as it was written, independent of the code that uses the tables today.
#
# ```
# MIGRATIONS = Radbas::SQLite::Migrator.new([
#   {{ read_file("#{__DIR__}/migrations/001_initial.sql") }},
#   {{ read_file("#{__DIR__}/migrations/002_tags.sql") }},
# ])
#
# database.write { |transaction| MIGRATIONS.run(transaction.connection) }
# ```
#
# Run it in a write transaction, so that a migration that fails leaves the database as it was.
class Radbas::SQLite::Migrator
  getter scripts : Array(String)

  def initialize(@scripts : Array(String))
  end

  # The version that the scripts migrate to.
  def latest : Int64
    @scripts.size.to_i64
  end

  # The version of the database of *connection*.
  def version(connection : DB::Connection) : Int64
    connection.scalar("PRAGMA user_version").as(Int64)
  end

  # Runs the scripts that the database of *connection* lacks, then sets its version. Raises a
  # `NewerVersionError` if a newer program migrated it.
  def run(connection : DB::Connection) : Nil
    current = version(connection)
    raise newer(current) if current > latest
    return if current == latest
    @scripts.each_with_index do |script, index|
      SQLite.exec_script(connection, script) if index >= current
    end
    connection.exec "PRAGMA user_version = #{latest}"
  end

  # Raises an `OutdatedVersionError` if the database of *connection* lacks migrations, and a
  # `NewerVersionError` if a newer program migrated it.
  def check(connection : DB::Connection) : Nil
    current = version(connection)
    raise newer(current) if current > latest
    return if current == latest
    raise OutdatedVersionError.new("the database has version #{current}, older than #{latest}: migrate it", current, latest)
  end

  private def newer(current : Int64) : NewerVersionError
    NewerVersionError.new("the database has version #{current}, newer than #{latest}", current, latest)
  end
end
