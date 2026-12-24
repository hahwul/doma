require "./spec_helper"

describe Doma::Importer do
  it "merges repeated paths without shortening live or permanent associations" do
    with_temp_db do |db|
      path = File.join(Doma::Config.home, "project")
      input = File.join(Doma::Config.home, "duplicate.json")
      future = 4102444800_i64
      tags = %w[already-forever now-forever longer shorter]
      first = {"now-forever" => future, "longer" => future, "shorter" => future}
      second = {"already-forever" => future, "longer" => future + 1, "shorter" => 1_i64}
      File.write(input, {version: 2, entries: [
        {path: path, tags: tags, expirations: first},
        {path: path, tags: tags, expirations: second},
      ]}.to_json)
      result = Doma::Importer.from_file(db, input)
      {result.added, result.updated}.should eq({1, 1})
      entry = db.find_entry(path) || fail "missing merged directory"
      entry.tags.should eq(tags.sort)
      entry.expirations.should eq({"longer" => future + 1, "shorter" => future})
    end
  end

  it "registers a path once across tag batches with distinct deadlines" do
    with_temp_db do |db|
      db.db.exec(<<-SQL)
        CREATE TRIGGER reject_repeated_upsert BEFORE UPDATE ON directories
        BEGIN
          SELECT RAISE(ABORT, 'second upsert');
        END
        SQL
      tags = Array.new(1001) { |i| "work-#{i}" }
      deadlines = tags.map_with_index { |tag, i| {tag, 4102444800_i64 + i} }.to_h
      path = File.join(Doma::Config.home, "absent")
      input = File.join(Doma::Config.home, "input.json")
      File.write(input, {version: 2, entries: [{path: path, tags: tags, expirations: deadlines}]}.to_json)
      Doma::Importer.from_file(db, input).added.should eq(1)
      db.find_entry(path).try(&.expirations).should eq(deadlines)
    end
  end
end

describe Doma::Importer do
  it "preserves mixed tag deadlines and the first remote for a repeated destination" do
    with_temp_db do |db|
      root = Doma::Config.home
      path = File.join(root, "absent", "한글")
      input = File.join(root, "snapshot")
      tags = ["  ", "fast", "slow, fast", "team//cli/"]
      deadlines = {"fast" => 4102444800_i64, "slow, fast" => 4102444801_i64}
      File.write(input, " \n" + {version: 2, entries: [
        {path: path, tags: tags, expirations: deadlines, remote: "/first"},
        {path: path, remote: "/second"},
      ]}.to_json)
      result = Doma::Importer.from_file(db, input)
      result.clonable.should eq([{Doma::Validator.canonicalize(path), "/first"}])
      entry = db.directories.first
      entry.tags.should eq(["fast", "slow", "team/cli"])
      db.find_entry(entry.path).try(&.expirations).should eq({"fast" => 4102444801_i64, "slow" => 4102444801_i64})
    end
  end
end
