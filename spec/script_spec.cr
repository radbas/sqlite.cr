require "./spec_helper"

describe Radbas::SQLite do
  describe ".exec_script" do
    it "runs every statement" do
      with_database do |database|
        database.write do |transaction|
          Radbas::SQLite.exec_script(transaction.connection, <<-SQL)
            CREATE TABLE a (x INTEGER);
            CREATE TABLE b (y INTEGER);
            INSERT INTO a VALUES (1), (2);
            SQL
          transaction.connection.scalar("SELECT count(*) FROM a").should eq 2
          transaction.connection.scalar("SELECT count(*) FROM sqlite_master WHERE name = 'b'").should eq 1
        end
      end
    end

    it "raises at the first statement that fails" do
      with_database do |database|
        database.read do |transaction|
          expect_raises(SQLite3::Exception, /no such table/) do
            Radbas::SQLite.exec_script(transaction.connection, "SELECT 1; SELECT * FROM missing;")
          end
        end
      end
    end
  end
end
