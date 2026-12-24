require "./spec_helper"

describe "Directory snapshots" do
  it "keeps tags and deadlines together when a writer changes a later row" do
    with_temp_db do |db|
      now = Time.utc.to_unix
      db.add("/x/a", ["first"], validate_path: false)
      db.add("/x/b", ["stale"], expires_at: now, validate_path: false)
      db.add("/x/c", ["live"], expires_at: now + 3600, validate_path: false)
      seen = [] of Doma::Entry
      Doma::Database.open(File.join(Doma::Config.home, "doma.db")) do |writer|
        db.each_listing do |entry|
          writer.add("/x/c", ["live"], validate_path: false) if entry.path == "/x/a"
          seen << entry.active_at(now)
        end
      end
      seen.map(&.tags).should eq([["first"], [] of String, ["live"]])
      seen[1].expirations.should be_nil
      seen.last.expirations.should eq({"live" => now + 3600})
      db.find_entry("/x/c").try(&.expirations).should be_nil
    end
  end

  it "skips moved, replaced and remounted candidates in both prune modes" do
    with_temp_db do |db|
      paths = %w[moved replaced remounted].map { |p| File.join(Doma::Config.home, p) }
      paths.each { |path| db.add(path, ["original"], validate_path: false) }
      stale = db.dead_paths
      db.move_path(paths[0], "#{paths[0]}-new", validate_path: false)
      db.remove_path(paths[1])
      db.add(paths[1], ["new"], validate_path: false)
      Dir.mkdir(paths[2])

      Doma::Trash.remove!(db, stale, missing_only: true).should be_empty
      db.remove_selected!(stale, missing_only: true) { fail "no rows eligible" }.should be_empty
      db.directories.size.should eq(3)
      Doma::Trash.entries.should be_empty
    end
  end

  it "truncates only the appended batch after a late failure and supports retry" do
    with_temp_db do |db|
      future = Time.utc.to_unix + 3600
      db.transaction do |cnn|
        1001.times do |i|
          db.add_tx(cnn, "/batch/#{i}", ["timed"], expires_at: future, validate_path: false)
        end
      end
      candidates = db.dead_paths
      # A re-tag between discovery and deletion belongs in the snapshot.
      db.add("/batch/0", ["stale"], expires_at: 1_i64, validate_path: false)
      prior = Doma::Trash.snapshot(db, "/batch/0") || fail "missing entry"
      File.write(Doma::Trash.file_path, prior.to_json)
      db.db.exec(<<-SQL)
        CREATE TRIGGER block_tail BEFORE DELETE ON directories
        WHEN OLD.basename = '1000'
        BEGIN
          SELECT RAISE(IGNORE);
        END
        SQL
      expect_raises(Doma::ConflictError) { Doma::Trash.remove!(db, candidates) }
      File.read(Doma::Trash.file_path).should eq(prior.to_json)
      db.directories.size.should eq(1001)
      db.db.exec("DROP TRIGGER block_tail")
      Doma::Trash.remove!(db, candidates).size.should eq(1001)
      db.directories.should be_empty
      trash = Doma::Trash.entries
      trash.size.should eq(1002)
      trash.find!(&.path.==("/batch/0")).expirations.should eq({"stale" => 1_i64, "timed" => future})
      trash.find!(&.path.==("/batch/1000")).expirations.should eq({"timed" => future})
    end
  end
end

describe "Compact removal targets" do
  it "skips moved, replaced and recreated paths during permanent prune" do
    with_temp_db do |db|
      paths = %w[moved replaced recreated gone].map { |name| File.join(Doma::Config.home, name) }
      paths.each { |path| db.add(path, ["work"], validate_path: false) }
      db.dead_path_count.should eq(4)
      stale = db.missing_targets
      db.move_path(paths[0], "#{paths[0]}-new", validate_path: false)
      db.remove_path(paths[1])
      db.add(paths[1], ["new"], validate_path: false)
      Dir.mkdir(paths[2])
      removed = db.remove_permanently!(stale, missing_only: true)
      removed.map(&.path).should eq([Doma::Validator.canonicalize(paths[3])])
      db.dead_path_count.should eq(2)
      db.directories.size.should eq(3)
      db.tag_names.should eq(["new", "work"])
    end
  end

  it "preserves argument order across batches and rolls back an incomplete delete" do
    with_temp_db do |db|
      paths = Array.new(1001) { |i| "/compact/#{i}" }
      db.transaction do |cnn|
        paths.each { |path| db.add_tx(cnn, path, ["work"], validate_path: false) }
      end
      db.removal_targets(paths + ["/compact/miss"]).should be_nil
      targets = db.removal_targets(paths.reverse) || fail "missing targets"
      targets.map(&.path).should eq(paths.reverse)
      db.db.exec(<<-SQL)
        CREATE TRIGGER block_last BEFORE DELETE ON directories WHEN OLD.basename = '0'
        BEGIN SELECT RAISE(IGNORE); END
        SQL
      expect_raises(Doma::ConflictError) { db.remove_permanently!(targets, missing_only: false) }
      db.totals.should eq({1001_i64, 1_i64})
    end
  end
end
