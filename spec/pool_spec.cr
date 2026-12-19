require "./spec_helper"

describe Radbas::SQLite::Pool do
  it "hands out each connection to one fiber at a time" do
    pool = Radbas::SQLite::Pool.new(2) { Radbas::SQLite::Connection.new(":memory:") }
    inside = Atomic(Int32).new(0)
    most = Atomic(Int32).new(0)
    done = Channel(Nil).new
    10.times do
      spawn do
        pool.using do
          most.max(inside.add(1) + 1)
          sleep 1.millisecond
          inside.sub(1)
        end
        done.send(nil)
      end
    end
    10.times { done.receive }
    most.get.should eq 2
    pool.close
  end

  it "replaces a connection that comes back inside a transaction" do
    pool = Radbas::SQLite::Pool.new(1) { Radbas::SQLite::Connection.new(":memory:") }
    first = pool.using do |connection|
      connection.exec "BEGIN"
      connection
    end
    pool.using do |connection|
      connection.should_not be first
      connection.idle?.should be_true
    end
    pool.close
  end

  it "closes the connections it opened if one fails to open" do
    opened = [] of Radbas::SQLite::Connection
    expect_raises(Exception, "third") do
      Radbas::SQLite::Pool.new(3) do
        raise "third" if opened.size == 2
        Radbas::SQLite::Connection.new(":memory:").tap { |connection| opened << connection }
      end
    end
    opened.all?(&.closed?).should be_true
  end

  # It closed a connection whose replacement failed, so that the pool had one less, and with none
  # left, every use waited forever.
  it "keeps a connection whose replacement fails, and replaces it at its next use" do
    failing = false
    pool = Radbas::SQLite::Pool.new(1) do
      raise "can't open" if failing
      Radbas::SQLite::Connection.new(":memory:")
    end
    failing = true
    first = pool.using do |connection|
      connection.exec "BEGIN"
      connection
    end
    first.closed?.should be_false
    failing = false
    pool.using do |connection|
      connection.should_not be first
      connection.idle?.should be_true
    end
    first.closed?.should be_true
    pool.close
  end

  it "does nothing when closed a second time, and raises when used afterwards" do
    pool = Radbas::SQLite::Pool.new(1) { Radbas::SQLite::Connection.new(":memory:") }
    pool.close
    pool.close
    expect_raises(Radbas::SQLite::MisuseError, "the pool is closed") { pool.using { } }
  end

  it "opens each connection anew after #renew, before it is next handed out" do
    opened = 0
    pool = Radbas::SQLite::Pool.new(2) do
      opened += 1
      Radbas::SQLite::Connection.new(":memory:")
    end
    first = pool.using(&.itself)
    pool.renew
    2.times { pool.using(&.itself).should_not be first }
    opened.should eq 4
    2.times { pool.using { } }
    opened.should eq 4
    pool.close
  end
end
