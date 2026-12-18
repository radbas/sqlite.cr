module Radbas::SQLite
  # The database has another schema version than the `Migrator` migrates to.
  class VersionError < Exception
    # the version of the database, its `PRAGMA user_version`
    getter current : Int64
    # the version the migrator migrates to
    getter latest : Int64

    def initialize(message : String, @current : Int64, @latest : Int64)
      super(message)
    end
  end

  # The database lacks migrations: it needs `Migrator#run`.
  class OutdatedVersionError < VersionError
  end

  # A newer program migrated the database: this one doesn't know its schema.
  class NewerVersionError < VersionError
  end
end
