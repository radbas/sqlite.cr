module Radbas::SQLite
  # Runs every statement of *script* on *connection*, e.g. a migration read from a file.
  # `DB::Connection#exec` runs only the first one. Raises `SQLite3::Exception` at the first
  # statement that fails; the statements before it stay, unless a transaction around it rolls back.
  def self.exec_script(connection : DB::Connection, script : String) : Nil
    handle = connection.as(::SQLite3::Connection).to_unsafe
    code = LibSQLite3.exec(handle, script, nil, nil, nil)
    return if code == 0
    raise ::SQLite3::Exception.new(handle)
  end
end
