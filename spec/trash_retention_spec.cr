require "./spec_helper"

describe "Trash retention" do
  it "keeps new snapshots readable after an unterminated record" do
    with_temp_db do |db|
      now = Time.utc.to_unix
      previous = Doma::Trash::Entry.new(now, "0000001", "/previous", "previous", 0_i64, [] of String, {} of String => Int64)
      db.add("/next", ["keep"], validate_path: false)
      snapshot = Doma::Trash.snapshot(db, "/next") || raise "expected a trash snapshot"

      {
        previous.to_json => [snapshot, previous],
        "{\"path\":"     => [snapshot],
      }.each do |tail, expected|
        File.write(Doma::Trash.file_path, tail)
        Doma::Trash.add!(snapshot)
        Doma::Trash.entries.should eq(expected)
      end
    end
  end

  it "prunes expired records when a new entry is trashed" do
    with_temp_db do |_|
      now = Time.utc.to_unix
      expired = Doma::Trash::Entry.new(now - Doma::Trash::DEFAULT_RETENTION_SECONDS - 60, "0000001", "/expired", "expired", 0_i64, [] of String, {} of String => Int64)
      recent = Doma::Trash::Entry.new(now - 60, "0000002", "/recent", "recent", 0_i64, [] of String, {} of String => Int64)
      newest = Doma::Trash::Entry.new(now, "0000003", "/newest", "newest", 0_i64, [] of String, {} of String => Int64)
      File.write(Doma::Trash.file_path, "#{expired.to_json}\n#{recent.to_json}\n")

      Doma::Trash.add!(newest)

      File.read_lines(Doma::Trash.file_path).map { |line| Doma::Trash::Entry.from_json(line).path }
        .should eq([recent.path, newest.path])
    end
  end
end

private def snapshot_at(id : String, time : Int64)
  Doma::Trash::Entry.new(time, id, "/same", "same", 0_i64, ["work"], {} of String => Int64)
end

describe "Trash scans" do
  it "resolves out-of-order records and ties without pruning on lookup" do
    with_temp_db do |_|
      now = Time.utc.to_unix
      expired = snapshot_at("abc0000", now - Doma::Trash::DEFAULT_RETENTION_SECONDS - 60)
      first = snapshot_at("abc0001", now)
      last = snapshot_at("abc0002", now)
      older = snapshot_at("abc0003", now - 60)
      data = [first.to_json, "", "{", last.to_json, older.to_json, expired.to_json].join("\n")
      File.write(Doma::Trash.file_path, data)

      Doma::Trash.find_by_path("/same").should eq(last)
      Doma::Trash.find_by_short_id("abc0000").should be_nil
      Doma::Trash.find_by_short_id("abc0001").should eq(first)
      expect_raises(Doma::ValidationError, /matches: abc0002, abc0001, abc0003\)/) do
        Doma::Trash.find_by_short_id("abc")
      end
      File.read(Doma::Trash.file_path).should eq(data)
      Doma::Trash.entries.should eq([last, first, older])
    end
  end

  it "uses the same recoverable window for prompted and automatic purges" do
    with_temp_db do |_|
      now = Time.utc.to_unix
      expired = snapshot_at("a", now - Doma::Trash::DEFAULT_RETENTION_SECONDS - 60)
      older = snapshot_at("b", now - 7200)
      recent = snapshot_at("c", now)
      # Preserve fields written by a newer version when copying survivors.
      line = recent.to_json.sub("{", %({"extra":1,))
      data = [expired.to_json, older.to_json, line, older.to_json].join("\n")
      File.write(Doma::Trash.file_path, data)

      Doma::Trash.purge_recoverable!(Doma::Trash::DEFAULT_RETENTION_SECONDS).should eq(0)
      File.read(Doma::Trash.file_path).should eq(data)
      Doma::Trash.purge_targets(3600_i64).should eq([older, older])
      Doma::Trash.purge_recoverable!(3600_i64).should eq(2)
      File.read_lines(Doma::Trash.file_path).should eq([expired.to_json, line])
      Doma::Trash.purge_recoverable!(nil).should eq(1)
      File.read_lines(Doma::Trash.file_path).should eq([expired.to_json])
    end
  end
end

describe "Streaming trash restore" do
  it "selects the last newest record and prunes expired entries" do
    with_temp_db do |_|
      now = Time.utc.to_unix
      expired = snapshot_at("abc0000", now - Doma::Trash::DEFAULT_RETENTION_SECONDS - 10)
      first = snapshot_at("abc0001", now)
      last = snapshot_at("abc0002", now)
      older = snapshot_at("abc0003", now - 10)
      Doma::Trash.add!([first, last, expired, older], prune: false)
      Doma::Trash.newest.should eq(last)
      File.read_lines(Doma::Trash.file_path).size.should eq(3)
    end
  end

  it "copies survivors verbatim around the last matching duplicate" do
    with_temp_db do |db|
      now = Time.utc.to_unix
      target = snapshot_at("abc0001", now)
      other = snapshot_at("abc0002", now).to_json.sub("{", %({"extra":"한글",))
      before = "#{target.to_json}\r\n\n{broken\n#{other}\r\n"
      File.write(Doma::Trash.file_path, "#{before}#{target.to_json}\r\n#{other}")
      Doma::Trash.restore!(db, target).should be_false
      File.read(Doma::Trash.file_path).should eq(before + other)
      db.directories.map(&.path).should eq(["/same"])
    end
  end

  it "removes an unterminated final record after a multi-buffer prefix" do
    with_temp_db do |db|
      now = Time.utc.to_unix
      target = snapshot_at("abc0001", now)
      before = "#{snapshot_at("abc0002", now).to_json}\n" * 1000
      File.write(Doma::Trash.file_path, before + target.to_json)
      Doma::Trash.restore!(db, target).should be_false
      File.read(Doma::Trash.file_path).should eq(before)
    end
  end
end
