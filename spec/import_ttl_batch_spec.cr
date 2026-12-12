require "./spec_helper"

describe Doma::Importer do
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
