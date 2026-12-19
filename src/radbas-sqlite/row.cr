module Radbas::SQLite
  # The value of a column of any type, as SQLite stores it.
  alias Value = Int64 | Float64 | String | Bytes?

  # The current row of a query, valid only inside the block it is yielded to: once the query
  # steps to the next row or ends, every method raises `MisuseError`.
  #
  # `#read` without an index reads the next column, starting at the first, so a mapper lists its
  # reads in the order of the `SELECT`. A read by index or by name reads that column and leaves the
  # next one as it is; a tuple reads as many next columns as it has types.
  #
  # ```
  # transaction.query("SELECT id, name, total FROM orders") do |row|
  #   row.read(Int64)             # the next column, here the first
  #   row.read(String)            # the next column, here the second
  #   row.read(String, 1)         # a column by its index
  #   row.read(Float64?, "total") # a column by its name, nil for NULL
  # end
  # transaction.query_all("SELECT id, name FROM orders", as: {Int64, String}) # the columns as tuples
  # ```
  #
  # Reads are strict about the type SQLite stores: a `TEXT` value read as `Int64` raises a
  # `ColumnTypeError` instead of converting it, as does `NULL` read as a type that isn't nilable.
  # Only `Float64` and `Float32` read `INTEGER` values too. An integer that doesn't fit the type
  # read raises `OverflowError`. `Time` reads text of `SQLite::TIME_FORMAT`. A read that raises
  # doesn't move on to the next column.
  struct Row
    @generation : UInt64

    # :nodoc:
    def initialize(@statement : Statement)
      @generation = @statement.generation
    end

    def column_count : Int32
      # every other method checks the row here, also through `#check_index`
      check_current
      LibSQLite.column_count(@statement)
    end

    def column_name(index : Int32) : String
      String.new(LibSQLite.column_name(@statement, check_index(index)))
    end

    # The index of the column named *name*. Raises `KeyError` if there is none.
    def column_index(name : String) : Int32
      column_count.times do |index|
        # compared where SQLite keeps it, without a string per column
        column = LibSQLite.column_name(@statement, index)
        return index if !column.null? && Slice.new(column, LibC.strlen(column)) == name.to_slice
      end
      raise KeyError.new("no column #{name.inspect}: #{@statement.sql}")
    end

    # The value of the next column as *type*.
    def read(type : T.class) : T forall T
      value = read(type, @statement.column)
      @statement.column += 1
      value
    end

    # The value of the column at *index* as *type*.
    def read(type : T.class, index : Int32) : T forall T
      if LibSQLite.column_type(@statement, check_index(index)) == LibSQLite::NULL
        {% if T.nilable? %}
          return nil
        {% else %}
          raise type_error(index, T)
        {% end %}
      end
      {% begin %}
        {% types = T.union_types.reject(&.nilable?) %}
        {% raise "Row#read reads a single type or a nilable one, not #{T}" unless types.size == 1 %}
        decode(index, {{ types[0] }})
      {% end %}
    end

    # The value of the column named *name* as *type*.
    def read(type : T.class, name : String) : T forall T
      read(type, column_index(name))
    end

    # The values of the next columns, as a tuple of *types*.
    def read(types : Tuple(*T)) forall T
      {% begin %}
        { {% for type in T %} read({{ type.instance }}), {% end %} }
      {% end %}
    end

    # The value of the next column, of the type SQLite stores; `nil` for NULL.
    def value : Value
      value = value(@statement.column)
      @statement.column += 1
      value
    end

    # The value of the column at *index*, of the type SQLite stores; `nil` for NULL.
    def value(index : Int32) : Value
      case LibSQLite.column_type(@statement, check_index(index))
      when LibSQLite::INTEGER then decode(index, Int64)
      when LibSQLite::FLOAT   then decode(index, Float64)
      when LibSQLite::TEXT    then decode(index, String)
      when LibSQLite::BLOB    then decode(index, Bytes)
      end
    end

    private def decode(index : Int32, type : Int64.class) : Int64
      expect(index, type, LibSQLite::INTEGER)
      LibSQLite.column_int64(@statement, index)
    end

    {% for type in [Int8, Int16, Int32, UInt8, UInt16, UInt32, UInt64] %}
      private def decode(index : Int32, type : {{ type }}.class) : {{ type }}
        {{ type }}.new(decode(index, Int64))
      end
    {% end %}

    private def decode(index : Int32, type : Float64.class) : Float64
      column_type = LibSQLite.column_type(@statement, index)
      unless column_type == LibSQLite::FLOAT || column_type == LibSQLite::INTEGER
        raise type_error(index, type)
      end
      LibSQLite.column_double(@statement, index)
    end

    private def decode(index : Int32, type : Float32.class) : Float32
      decode(index, Float64).to_f32
    end

    private def decode(index : Int32, type : Bool.class) : Bool
      decode(index, Int64) != 0
    end

    # with the length SQLite gives, not up to the first NUL
    private def decode(index : Int32, type : String.class) : String
      expect(index, type, LibSQLite::TEXT)
      text = LibSQLite.column_text(@statement, index)
      String.new(text, LibSQLite.column_bytes(@statement, index))
    end

    private def decode(index : Int32, type : Bytes.class) : Bytes
      expect(index, type, LibSQLite::BLOB)
      blob = LibSQLite.column_blob(@statement, index)
      size = LibSQLite.column_bytes(@statement, index)
      # an empty blob has no pointer
      return Bytes.empty if size == 0
      Bytes.new(size).tap(&.copy_from(blob, size))
    end

    private def decode(index : Int32, type : Time.class) : Time
      SQLite.parse_time(decode(index, String))
    end

    private def decode(index : Int32, type : T.class) : NoReturn forall T
      {% raise "Row#read can't read #{T}: read Int, Float, Bool, String, Bytes or Time" %}
    end

    private def expect(index : Int32, type : Class, column_type : Int32) : Nil
      raise type_error(index, type) unless LibSQLite.column_type(@statement, index) == column_type
    end

    private def type_error(index : Int32, type : Class) : ColumnTypeError
      stored = {"INTEGER", "FLOAT", "TEXT", "BLOB", "NULL"}[LibSQLite.column_type(@statement, index) - 1]
      ColumnTypeError.new("column #{index} (#{column_name(index)}) holds #{stored}, read as #{type}: #{@statement.sql}")
    end

    # SQLite reads another row, or freed memory, once the statement stepped on, ended or was
    # finalized
    private def check_current : Nil
      return if @generation == @statement.generation
      raise MisuseError.new("a row read outside of its block, after its query moved on: #{@statement.sql}")
    end

    private def check_index(index : Int32) : Int32
      return index if 0 <= index < column_count
      raise IndexError.new("no column #{index}, the row has #{column_count}: #{@statement.sql}")
    end
  end
end
