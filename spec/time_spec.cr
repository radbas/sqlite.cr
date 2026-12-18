require "./spec_helper"

describe Radbas::SQLite do
  describe ".format_time" do
    it "writes UTC with milliseconds" do
      time = Time.local(2026, 12, 1, 10, 30, 0, nanosecond: 123_456_789, location: Time::Location.fixed(3600))
      Radbas::SQLite.format_time(time).should eq "2026-12-01T09:30:00.123Z"
    end

    it "keeps the order of times in the order of strings" do
      times = [
        Time.utc(2026, 1, 1),
        Time.utc(2026, 1, 1, 0, 0, 0, nanosecond: 1_000_000),
        Time.utc(2025, 12, 31, 23, 59, 59),
        Time.utc(2100, 6, 1),
      ]
      strings = times.map { |time| Radbas::SQLite.format_time(time) }
      strings.sort.should eq times.sort.map { |time| Radbas::SQLite.format_time(time) }
    end

    it "agrees with SQLite's strftime" do
      with_database do |database|
        database.read do |transaction|
          stored = transaction.connection.scalar("SELECT strftime('%Y-%m-%dT%H:%M:%fZ', '2026-12-01 09:30:00.123')").as(String)
          stored.should eq Radbas::SQLite.format_time(Time.utc(2026, 12, 1, 9, 30, 0, nanosecond: 123_000_000))
        end
      end
    end
  end

  describe ".parse_time" do
    it "reads what format_time writes" do
      time = Time.utc(2026, 12, 1, 9, 30, 0, nanosecond: 123_000_000)
      Radbas::SQLite.parse_time(Radbas::SQLite.format_time(time)).should eq time
    end

    it "raises for another form" do
      expect_raises(Time::Format::Error) { Radbas::SQLite.parse_time("2026-12-01 09:30") }
    end
  end

  describe ".truncate_time" do
    it "drops what the stored form doesn't hold" do
      time = Time.utc(2026, 12, 1, 9, 30, 0, nanosecond: 123_456_789)
      Radbas::SQLite.truncate_time(time).should eq Time.utc(2026, 12, 1, 9, 30, 0, nanosecond: 123_000_000)
    end
  end
end
