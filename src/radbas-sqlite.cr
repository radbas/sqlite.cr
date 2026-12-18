require "db"
require "sqlite3"
require "log"

# SQLite for production use: `Database` opens it tuned for many readers and one writer, runs
# transactions that don't fail with `SQLITE_BUSY`, nests them as savepoints and checkpoints the
# WAL away from the commits. `Migrator` keeps a schema up to date in `PRAGMA user_version`.
#
# Needs SQLite 3.45 or later. It uses the crystal-db types that crystal-sqlite3 comes with
# (`DB::Database`, `DB::Connection`).
module Radbas::SQLite
  VERSION = "0.1.0"

  Log = ::Log.for("radbas.sqlite")
end

require "./radbas-sqlite/*"
