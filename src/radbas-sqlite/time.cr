module Radbas::SQLite
  # The stored form of times: RFC 3339 in UTC with milliseconds, e.g. `2026-12-01T09:30:00.000Z`.
  # Every time has the same length, so string order is time order: a `TEXT` column of times can
  # be compared, sorted and indexed as it is. SQLite writes the same form with
  # `strftime('%Y-%m-%dT%H:%M:%fZ')`.
  #
  # Changing it, even its precision, breaks the order of times that are stored already.
  TIME_FORMAT = "%Y-%m-%dT%H:%M:%S.%LZ"

  # *time* in its stored form, see `TIME_FORMAT`.
  def self.format_time(time : Time) : String
    time.to_utc.to_s(TIME_FORMAT)
  end

  # Reads a time in its stored form. Raises `Time::Format::Error` if *value* has another form.
  def self.parse_time(value : String) : Time
    Time.parse_utc(value, TIME_FORMAT)
  end

  # *time* in the precision of `TIME_FORMAT`, so that comparing it agrees with comparing its
  # stored form.
  def self.truncate_time(time : Time) : Time
    Time.unix_ms(time.to_unix_ms)
  end
end
