module Radbas::SQLite
  # :nodoc:
  #
  # The functions of the C library that this shard calls, and no more. It can't be linked into
  # the same program as crystal-sqlite3's `LibSQLite3`: Crystal refuses a C function declared twice
  # with other types.
  @[Link("sqlite3")]
  lib LibSQLite
    type DB = Void*
    type Stmt = Void*

    OK     =   0
    MISUSE =  21
    ROW    = 100
    DONE   = 101

    OPEN_READWRITE = 0x00000002
    OPEN_CREATE    = 0x00000004
    # the connection takes no mutex of its own: only one fiber at a time uses it
    OPEN_NOMUTEX = 0x00008000
    # errors carry the extended result code, e.g. SQLITE_BUSY_SNAPSHOT instead of SQLITE_BUSY
    OPEN_EXRESCODE = 0x02000000

    # the statement is kept for a long time, see `Connection`'s cache
    PREPARE_PERSISTENT = 0x01_u32

    CONFIG_MEMSTATUS = 9

    INTEGER = 1
    FLOAT   = 2
    TEXT    = 3
    BLOB    = 4
    NULL    = 5

    fun config = sqlite3_config(op : Int32, ...) : Int32
    fun libversion = sqlite3_libversion : UInt8*
    fun libversion_number = sqlite3_libversion_number : Int32
    fun threadsafe = sqlite3_threadsafe : Int32

    fun open_v2 = sqlite3_open_v2(filename : UInt8*, db : DB*, flags : Int32, vfs : UInt8*) : Int32
    fun close_v2 = sqlite3_close_v2(db : DB) : Int32
    fun exec = sqlite3_exec(db : DB, sql : UInt8*, callback : Void*, argument : Void*, error : UInt8**) : Int32
    fun errmsg = sqlite3_errmsg(db : DB) : UInt8*
    fun errstr = sqlite3_errstr(code : Int32) : UInt8*
    fun extended_errcode = sqlite3_extended_errcode(db : DB) : Int32
    fun changes64 = sqlite3_changes64(db : DB) : Int64
    fun total_changes64 = sqlite3_total_changes64(db : DB) : Int64
    fun last_insert_rowid = sqlite3_last_insert_rowid(db : DB) : Int64
    fun get_autocommit = sqlite3_get_autocommit(db : DB) : Int32
    fun next_stmt = sqlite3_next_stmt(db : DB, stmt : Stmt) : Stmt

    fun prepare_v3 = sqlite3_prepare_v3(db : DB, sql : UInt8*, bytes : Int32, flags : UInt32, stmt : Stmt*, tail : UInt8**) : Int32
    fun step = sqlite3_step(stmt : Stmt) : Int32
    fun reset = sqlite3_reset(stmt : Stmt) : Int32
    fun finalize = sqlite3_finalize(stmt : Stmt) : Int32
    fun stmt_busy = sqlite3_stmt_busy(stmt : Stmt) : Int32
    fun db_handle = sqlite3_db_handle(stmt : Stmt) : DB

    fun bind_parameter_count = sqlite3_bind_parameter_count(stmt : Stmt) : Int32
    fun bind_null = sqlite3_bind_null(stmt : Stmt, index : Int32) : Int32
    fun bind_int64 = sqlite3_bind_int64(stmt : Stmt, index : Int32, value : Int64) : Int32
    fun bind_double = sqlite3_bind_double(stmt : Stmt, index : Int32, value : Float64) : Int32
    fun bind_text = sqlite3_bind_text(stmt : Stmt, index : Int32, value : UInt8*, bytes : Int32, destructor : Void*) : Int32
    fun bind_blob = sqlite3_bind_blob(stmt : Stmt, index : Int32, value : UInt8*, bytes : Int32, destructor : Void*) : Int32
    fun bind_zeroblob = sqlite3_bind_zeroblob(stmt : Stmt, index : Int32, bytes : Int32) : Int32

    fun column_count = sqlite3_column_count(stmt : Stmt) : Int32
    fun column_name = sqlite3_column_name(stmt : Stmt, index : Int32) : UInt8*
    fun column_type = sqlite3_column_type(stmt : Stmt, index : Int32) : Int32
    fun column_int64 = sqlite3_column_int64(stmt : Stmt, index : Int32) : Int64
    fun column_double = sqlite3_column_double(stmt : Stmt, index : Int32) : Float64
    fun column_text = sqlite3_column_text(stmt : Stmt, index : Int32) : UInt8*
    fun column_blob = sqlite3_column_blob(stmt : Stmt, index : Int32) : UInt8*
    fun column_bytes = sqlite3_column_bytes(stmt : Stmt, index : Int32) : Int32
  end
end
