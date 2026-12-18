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
