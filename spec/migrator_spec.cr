require "./spec_helper"

private MIGRATIONS = [
  "CREATE TABLE notes (id INTEGER PRIMARY KEY, text TEXT NOT NULL);\nINSERT INTO notes (text) VALUES ('first');",
  "ALTER TABLE notes ADD COLUMN tag TEXT;\nCREATE INDEX notes_tag ON notes (tag);",
]

private def run(database, migrator) : Nil
  database.write { |transaction| migrator.run(transaction) }
end

describe Radbas::SQLite::Migrator do
  it "runs every script of a new database, each with all its statements" do
    with_database do |database|
      migrator = Radbas::SQLite::Migrator.new(MIGRATIONS)
      run(database, migrator)
      database.read do |transaction|
        migrator.version(transaction).should eq 2
        transaction.scalar("SELECT count(*) FROM notes").should eq 1
        transaction.scalar("SELECT count(*) FROM sqlite_master WHERE name = 'notes_tag'").should eq 1
      end
    end
  end

  it "runs only the scripts a database lacks" do
    with_database do |database|
      run(database, Radbas::SQLite::Migrator.new(MIGRATIONS[0, 1]))
      migrator = Radbas::SQLite::Migrator.new(MIGRATIONS)
      run(database, migrator)
      run(database, migrator)
      database.read do |transaction|
        transaction.scalar("SELECT count(*) FROM notes").should eq 1
        migrator.version(transaction).should eq 2
      end
    end
  end

  it "leaves the database as it was when a script fails" do
    with_database do |database|
      migrator = Radbas::SQLite::Migrator.new(MIGRATIONS + ["CREATE TABLE broken (;"])
      expect_raises(Radbas::SQLite::Error) { run(database, migrator) }
      database.read do |transaction|
        migrator.version(transaction).should eq 0
        transaction.scalar("SELECT count(*) FROM sqlite_master WHERE name = 'notes'").should eq 0
      end
    end
  end

  it "refuses a database that a newer program migrated" do
    with_database do |database|
      run(database, Radbas::SQLite::Migrator.new(MIGRATIONS))
      older = Radbas::SQLite::Migrator.new(MIGRATIONS[0, 1])
      error = expect_raises(Radbas::SQLite::NewerVersionError) { run(database, older) }
      error.current.should eq 2
      error.latest.should eq 1
      database.read do |transaction|
        expect_raises(Radbas::SQLite::NewerVersionError) { older.check(transaction) }
      end
    end
  end

  it "refuses to run in a read" do
    with_database do |database|
      migrator = Radbas::SQLite::Migrator.new(MIGRATIONS)
      database.read do |transaction|
        expect_raises(Radbas::SQLite::MisuseError, "migrations in a read") { migrator.run(transaction) }
      end
    end
  end

  describe "#check" do
    it "raises for a database that lacks migrations" do
      with_database do |database|
        migrator = Radbas::SQLite::Migrator.new(MIGRATIONS)
        database.read do |transaction|
          error = expect_raises(Radbas::SQLite::OutdatedVersionError) { migrator.check(transaction) }
          error.current.should eq 0
          error.latest.should eq 2
        end
        run(database, migrator)
        database.read { |transaction| migrator.check(transaction) }
      end
    end
  end
end
