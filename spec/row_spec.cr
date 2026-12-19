require "./spec_helper"

# Reads the single row of the query *sql* with the block.
private def row(sql : String, *args, &)
  connection = Radbas::SQLite::Connection.new(":memory:")
  result = nil
  connection.query(sql, *args) { |row| result = yield row }
  result
ensure
  connection.try &.close
end

describe Radbas::SQLite::Row do
  it "reads each type that it binds" do
    time = Time.utc(2026, 12, 1, 9, 30, 0, nanosecond: 123_000_000)
    values = row("SELECT ?, ?, ?, ?, ?, ?, ?", 42, 1.5, true, "text", Bytes[1, 2, 3], time, nil) do |row|
      {row.read(Int32, 0), row.read(Float64, 1), row.read(Bool, 2), row.read(String, 3),
       row.read(Bytes, 4), row.read(Time, 5), row.read(String?, 6)}
    end
    values.should eq({42, 1.5, true, "text", Bytes[1, 2, 3], time, nil})
  end

  it "stores times as text that sorts" do
    row("SELECT ?", Time.utc(2026, 12, 1, 9, 30), &.read(String)).should eq "2026-12-01T09:30:00.000Z"
  end

  it "reads text with NUL bytes, and empty blobs" do
    row("SELECT ?, ?", "a\0b", Bytes.empty) { |row| {row.read(String), row.read(Bytes, 1)} }.should eq({"a\0b", Bytes.empty})
  end

  it "reads columns by name and as a tuple" do
    row("SELECT 1 AS id, 'a' AS text") do |row|
      {row.read(String, "text"), row.read({Int64, String}), row.column_count, row.column_name(1)}
    end.should eq({"a", {1, "a"}, 2, "text"})
  end

  it "reads the next column without an index" do
    row("SELECT 1, 'a', 2.5, NULL") do |row|
      {row.read(Int64), row.read(String), row.read(Float64), row.read(String?)}
    end.should eq({1, "a", 2.5, nil})
  end

  it "starts each row at the first column" do
    connection = Radbas::SQLite::Connection.new(":memory:")
    rows = [] of {Int64, String}
    connection.query("SELECT 1, 'a' UNION ALL SELECT 2, 'b'") { |row| rows << {row.read(Int64), row.read(String)} }
    rows.should eq [{1, "a"}, {2, "b"}]
    connection.query_all("SELECT 1, 'a' UNION ALL SELECT 2, 'b'", as: {Int64, String}).should eq rows
  ensure
    connection.try &.close
  end

  # SQLite would read the row the query moved on to, or a statement that was reset or freed
  it "raises when read after its query moved on" do
    connection = Radbas::SQLite::Connection.new(":memory:")
    rows = [] of Radbas::SQLite::Row
    connection.query("SELECT 1 UNION ALL SELECT 2") { |row| rows << row }
    # a cached statement, reset afterwards, and a temporary one inside it, finalized afterwards
    connection.query("SELECT 'outer'") do
      connection.query("SELECT 'outer'") { |row| rows << row }
      expect_raises(Radbas::SQLite::MisuseError, "a row read outside of its block") { rows.last.read(String) }
    end
    rows.each do |row|
      {
        -> { row.read(Int64) },
        -> { row.read(Int64, 0) },
        -> { row.value },
        -> { row.column_count },
        -> { row.column_name(0) },
        -> { row.column_index("1") },
      }.each do |call|
        error = expect_raises(Radbas::SQLite::MisuseError, "a row read outside of its block") { call.call }
        error.code.should eq 21 # SQLITE_MISUSE
      end
    end
  ensure
    connection.try &.close
  end

  it "shares the next column with copies of the row" do
    row("SELECT 1, 2, 3") do |row|
      first = (->(copy : Radbas::SQLite::Row) { copy.read(Int64) }).call(row)
      {first, row.read(Int64), row.read(Int64)}
    end.should eq({1, 2, 3})
  end

  it "keeps the next column on reads by index or name" do
    row("SELECT 1 AS a, 2 AS b, 3 AS c") do |row|
      {row.read(Int64, 2), row.read(Int64, "c"), row.read(Int64), row.read(Int64)}
    end.should eq({3, 3, 1, 2})
  end

  it "reads a tuple from the next column" do
    row("SELECT 1, 'a', 'b'") { |row| {row.read(Int64), row.read({String, String})} }.should eq({1, {"a", "b"}})
  end

  it "reads values in their stored type, next or by index" do
    row("SELECT 1, 'a', NULL") { |row| {row.value(1), row.value, row.value, row.value} }.should eq({"a", 1, "a", nil})
  end

  it "stays at a column whose read raises" do
    row("SELECT 'a', 2") do |row|
      expect_raises(Radbas::SQLite::ColumnTypeError) { row.read(Int64) }
      {row.read(String), row.read(Int64)}
    end.should eq({"a", 2})
  end

  it "finds columns by name in a wide row" do
    columns = (0...40).map { |index| "#{index} AS c#{index}" }.join(", ")
    row("SELECT #{columns}") { |row| {row.column_index("c39"), row.read(Int64, "c0"), row.read(Int64, "c39")} }
      .should eq({39, 0, 39})
    expect_raises(KeyError, /no column "c4"/) { row("SELECT 1 AS c40", &.read(Int64, "c4")) }
  end

  it "reads integers as floats, but not text as integers" do
    row("SELECT 2", &.read(Float64)).should eq 2.0
    error = expect_raises(Radbas::SQLite::ColumnTypeError) { row("SELECT '42' AS answer", &.read(Int64)) }
    error.message.should eq "column 0 (answer) holds TEXT, read as Int64: SELECT '42' AS answer"
  end

  it "raises for NULL unless the type is nilable" do
    expect_raises(Radbas::SQLite::ColumnTypeError, /holds NULL, read as Int64/) { row("SELECT NULL", &.read(Int64)) }
    row("SELECT NULL", &.read(Int64?)).should be_nil
  end

  it "raises for integers that don't fit" do
    expect_raises(OverflowError) { row("SELECT 300", &.read(UInt8)) }
    expect_raises(OverflowError) { row("SELECT ?", UInt64::MAX, &.read(Int64)) }
  end

  it "raises for columns it doesn't have" do
    expect_raises(IndexError, /no column 1/) { row("SELECT 1", &.read(Int64, 1)) }
    expect_raises(KeyError, /no column "missing"/) { row("SELECT 1", &.read(Int64, "missing")) }
  end
end
