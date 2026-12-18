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
end
