require "yaml"
require "./spec_helper"

describe Radbas::SQLite do
  it "has the version of shard.yml" do
    shard = YAML.parse(File.read("#{__DIR__}/../shard.yml"))
    Radbas::SQLite::VERSION.should eq shard["version"].as_s
  end
end
