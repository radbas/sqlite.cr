module Radbas::SQLite
  # An error that SQLite returned, with its result code and the SQL it ran.
  class Error < Exception
    # the extended result code, e.g. 2067 for SQLITE_CONSTRAINT_UNIQUE, see
    # https://www.sqlite.org/rescode.html
    getter extended_code : Int32
    # the SQL that failed, `nil` for a failure outside of a statement, e.g. opening a file
    getter sql : String?

    def initialize(message : String, @extended_code : Int32, @sql : String? = nil)
      super(sql ? "#{message} (#{sql})" : message)
    end

    # The error of a call on *db* that returned *code*, as the subclass for its primary code.
    def self.from(db : LibSQLite::DB, code : Int32, sql : String? = nil) : Error
      # without a handle, e.g. when opening failed for lack of memory, SQLite has no message
      message = db.null? ? String.new(LibSQLite.errstr(code)) : String.new(LibSQLite.errmsg(db))
      case code & 0xff
      when 5, 6 then BusyError.new(message, code, sql)
      when 19   then ConstraintError.new(message, code, sql)
      when 21   then MisuseError.new(message, code, sql)
      else           Error.new(message, code, sql)
      end
    end

    # the primary result code, e.g. 19 for SQLITE_CONSTRAINT
    def code : Int32
      @extended_code & 0xff
    end
  end

  # SQLITE_BUSY or SQLITE_LOCKED: another connection holds a lock that this one waited for in vain.
  class BusyError < Error
  end

  # SQLITE_CONSTRAINT: a write broke a constraint, e.g. a unique index or a foreign key.
  class ConstraintError < Error
  end

  # SQLITE_MISUSE: a use that the API forbids, a mistake in the program rather than in the data.
  # E.g. a database used after `Database#close`, a `#write` inside a `#read`, or a `Transaction`
  # or `Row` used outside of the block it was yielded to.
  class MisuseError < Error
    def initialize(message : String, extended_code : Int32 = LibSQLite::MISUSE, sql : String? = nil)
      super(message, extended_code, sql)
    end
  end

  # A query that must return a row returned none.
  class NoRowsError < Exception
  end

  # A column holds a value of another type than the one read, e.g. `TEXT` read as `Int64`.
  class ColumnTypeError < Exception
  end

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
