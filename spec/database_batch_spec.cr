require "./spec_helper"

describe "Batched SQLite operations" do
  it "pins in batches with one expiry and rolls back if the last registration moved" do
    with_temp_db do |db|
      db.transaction do |cnn|
        510.times { |i| db.add_tx(cnn, "/pin/#{i}", ["work"], validate_path: false) }
      end
      entries = db.directories("work")
      deadline = db.pin("review", entries, 3600_i64)
      db.directories("review").size.should eq(entries.size)
      db.tag_expirations_bulk(entries.map(&.id)).values.uniq!.should eq([{"review" => deadline}])

      db.move_path(entries.last.path, "/pin/moved", validate_path: false)
      expect_raises(Doma::ConflictError) { db.pin("stale", entries, 60_i64) }
      db.tag_exists?("stale").should be_false
    end
  end

  it "refuses a new registration at the same path and a tag created after selection" do
    with_temp_db do |db|
      db.add("/pin/a", ["work"], validate_path: false)
      entries = db.directories("work")
      db.remove_path("/pin/a")
      id = db.add("/pin/a", ["later"], validate_path: false)
      expect_raises(Doma::ConflictError) { db.pin("stale", entries, 60_i64) }
      expect_raises(Doma::ConflictError) { db.pin("later", db.directories, 60_i64) }
      db.tag_expirations(id).should be_empty
      db.tag_names.should eq(["later"])
    end
  end

  it "counts each id once and returns the requested TTLs on both sides of a batch boundary" do
    with_temp_db do |db|
      past = Time.utc.to_unix - 60
      future = past + 3600
      first = db.add("/batch/a", ["old"], validate_path: false, expires_at: past)
      last = db.add("/batch/b", ["old"], validate_path: false, expires_at: past)
      db.add("/batch/b", ["live"], validate_path: false, expires_at: future)
      db.add("/batch/c", ["outside"], validate_path: false, expires_at: past)
      ids = [first] + Array.new(1000) { |i| -(i + 1).to_i64 } + [last, first]

      db.expired_tag_count.should eq(3)
      db.expired_tag_count([] of Int64).should eq(0)
      db.expired_tag_count(ids).should eq(2)
      db.tag_expirations_bulk(ids).should eq({last => {"live" => future}})
      db.tag_expirations_bulk(ids, include_past: true).should eq({
        first => {"old" => past},
        last  => {"live" => future, "old" => past},
      })

      db.remove_ids!(ids).should eq(2)
      db.tag_names.should eq(["outside"])
    end
  end

  it "rolls back earlier deletes if the last batch fails" do
    with_temp_db do |db|
      first = db.add("/batch/a", ["a"], validate_path: false)
      last = db.add("/batch/b", ["b"], validate_path: false)
      db.db.exec(<<-SQL)
        CREATE TRIGGER block_delete BEFORE DELETE ON directories
        WHEN OLD.basename = 'b'
        BEGIN
          SELECT RAISE(ABORT, 'blocked batch');
        END
        SQL
      ids = [first] + Array.new(1000) { |i| -(i + 1).to_i64 } + [last]
      expect_raises(SQLite3::Exception, /blocked batch/) { db.remove_ids!(ids) }
      db.directories.map(&.id).should eq([first, last])
      db.tag_names.should eq(["a", "b"])
      # Retry the same statements after removing the cause. This also
      # resets the driver's cached statement before SQLite finalizes it.
      db.db.exec("DROP TRIGGER block_delete")
      db.remove_ids!(ids).should eq(2)
    end
  end

  it "never uses a stale insert ID when a trigger ignores registration" do
    with_temp_db do |db|
      db.add("/batch/first", ["original"], validate_path: false)
      db.db.exec("CREATE TRIGGER skip_insert BEFORE INSERT ON directories BEGIN SELECT RAISE(IGNORE); END")
      expect_raises(Doma::ConflictError) { db.add("/batch/second", ["extra"], validate_path: false) }
      db.directories.map(&.tags).should eq([["original"]])
    end
  end

  it "skips unchanged associations but still resets a deadline to permanent" do
    with_temp_db do |db|
      path = "/batch/existing"
      deadline = Time.utc.to_unix + 3600
      id = db.add(path, ["work"], validate_path: false, expires_at: deadline)
      db.db.exec("CREATE TABLE writes (id INTEGER)")
      db.db.exec(<<-SQL)
        CREATE TRIGGER record_update AFTER UPDATE ON directory_tags
        BEGIN
          INSERT INTO writes VALUES (NEW.directory_id);
        END
        SQL
      db.add(path, ["work"], validate_path: false, expires_at: deadline).should eq(id)
      db.db.scalar("SELECT COUNT(*) FROM writes").should eq(0)
      db.add(path, ["work"], validate_path: false)
      db.db.scalar("SELECT COUNT(*) FROM writes").should eq(1)
      db.tag_expirations(id).should be_empty
    end
  end

  it "preserves live TTLs on restore and refreshes them on add across batches" do
    with_temp_db do |db|
      path = File.join(Doma::Config.home, "many")
      tags = Array.new(1001) { |i| "tag-#{i}" }
      future = Time.utc.to_unix + 3600
      id = db.add(path, tags, validate_path: false, expires_at: future)
      snapshot = Doma::Trash.snapshot(db, path) || fail "expected a trash snapshot"
      Doma::Trash.add!(snapshot)
      db.remove_tags(path, tags).removed?.should be_true
      db.tag_names.should be_empty
      db.add(path, [tags.last], validate_path: false)
      Doma::Trash.restore!(db, snapshot, merge: true).should be_true
      db.tag_expirations(id).should eq(tags[0...-1].to_h { |t| {t, future} })
      db.add(path, tags, validate_path: false)
      db.tag_expirations(id).should be_empty
      db.find_entry(path).try(&.tags).should eq(tags.sort)
    end
  end
end

describe "Listing and maintenance queries" do
  it "preserves active tags and untagged rows at the retry bind limit" do
    with_temp_db do |db|
      db.add("/cutoff/a", ["old"], validate_path: false, expires_at: 10_i64)
      db.add("/cutoff/a", ["live"], validate_path: false, expires_at: 11_i64)
      db.add("/cutoff/b", ["old"], validate_path: false, expires_at: 10_i64)
      db.add("/cutoff/c", [] of String, validate_path: false)
      paths = Set{"/cutoff/a", "/cutoff/b", "/cutoff/c"}
      (Doma::Sql::MAX_BINDS - 4).times { |i| paths << "/missing/#{i}" }
      rows = [] of Doma::Entry
      db.each_listing(paths: paths, active_at: 10_i64) { |row| rows << row }
      rows.map(&.tags).should eq([["live"], [] of String, [] of String])
      rows.first.expirations.should eq({"live" => 11_i64})
      retry_rows = [] of Doma::Entry
      db.each_listing("old", paths: paths, active_at: 10_i64) { |row| retry_rows << row }
      retry_rows.should eq(rows.first(2))
    end
  end

  it "reports requested removals in multiple batches and keeps shared bindings" do
    with_temp_db do |db|
      tags = Array.new(999) { |i| "batch-#{i}" }
      db.add("/bindings/a", [tags.first, tags.last, "other"], validate_path: false)
      db.add("/bindings/b", [tags.first], validate_path: false)
      report = Set(String).new
      db.remove_tags_at("/bindings/a", tags, report: report).removed?.should be_true
      report.should eq(Set{tags.first, tags.last})
      db.tag_names.should eq([tags.first, "other"])
    end
  end

  it "prunes quietly without dropping live tags or their directories" do
    with_temp_db do |db|
      db.add("/prune/a", ["old", "shared"], validate_path: false, expires_at: 1_i64)
      db.add("/prune/b", ["shared"], validate_path: false)
      db.prune_expired_silently!
      db.expired_tag_count.should eq(0)
      db.tag_names.should eq(["shared"])
      db.directories.map(&.tags).should eq([[] of String, ["shared"]])
    end
  end
end

describe "Literal path projections" do
  it "keeps tag intersections, OR groups, exclusions and expirations independent" do
    with_temp_db do |db|
      db.add("/proj/a", %w[z b c], validate_path: false)
      db.add("/proj/b", %w[z b c skip], validate_path: false)
      db.add("/proj/c", %w[z c], validate_path: false)
      db.add("/proj/c", ["b"], validate_path: false, expires_at: 1_i64)
      db.add("/proj/d", ["z"], validate_path: false)
      db.add("/proj/e", [] of String, validate_path: false)
      db.add("/proj/f", ["a"], validate_path: false)

      [false, true].each do |expired|
        [%w[z b z], %w[c b z], %w[b z], %w[b]].each do |tags|
          expected = expired ? %w[/proj/a /proj/c] : %w[/proj/a]
          paths = [] of String
          db.each_path(tags, ["skip"], Doma::Database::SortBy::Path, expired, any_tags: Set{"c", "missing"}) { |path| paths << path }
          paths.should eq(expected)
          paths.clear
          db.each_grouped_path(expired, tags, ["skip"], any_tags: Set{"c", "missing"}) { |path| paths << path }
          paths.should eq(expected)
        end
      end
      groups = [] of String
      db.each_grouped_path(false) { |path| groups << path }
      groups.should eq(%w[/proj/f /proj/a /proj/b /proj/c /proj/d /proj/e])
    end
  end
end

describe "Entry candidate filtering" do
  it "keeps the full ordered tag snapshot and deadlines when narrowing by literals" do
    with_temp_db do |db|
      db.add("/scope/a", %w[z y], validate_path: false, expires_at: 30_i64)
      db.add("/scope/a", %w[b a], validate_path: false, expires_at: 20_i64)
      db.add("/scope/b", %w[z b], validate_path: false)
      db.add("/scope/c", %w[a b], validate_path: false)
      entries = [] of Doma::Entry
      db.each_listing(%w[z z b], any_tags: Set{"a", "y"}, active_at: 10_i64) do |entry|
        entries << entry if Doma::TagGlob.satisfy?(entry.tags, %w[z z b], [] of String, Set{"a", "y"})
      end
      entries.map(&.path).should eq(["/scope/a"])
      entries.first.tags.should eq(%w[a b y z])
      entries.first.expirations.try(&.to_a).should eq([{"a", 20_i64}, {"b", 20_i64}, {"y", 30_i64}, {"z", 30_i64}])
    end
  end

  it "checks oversized OR groups and scoped retries against the final tags" do
    with_temp_db do |db|
      db.add("/scope/a", %w[work api], validate_path: false)
      db.add("/scope/b", %w[work], validate_path: false)
      alternatives = Array.new(Doma::Sql::MAX_BINDS) { |i| "other#{i}" }.to_set
      alternatives << "api"
      entries = Doma::CLI::SweepArgs.select(db, ["work"], Array(String).new, Doma::Database::SortBy::Path, any_tags: alternatives)
      entries.map(&.path).should eq(["/scope/a"])
      Doma::LastRun.save(%w[/scope/a /scope/b])
      entries = Doma::CLI::SweepArgs.select(db, %w[@failed w* api], Array(String).new, Doma::Database::SortBy::Path)
      entries.map(&.path).should eq(["/scope/a"])
    end
  end
end

describe "Tag projection and deadline ordering" do
  it "keeps paths unique and deadlines ordered in filtered listings and exports" do
    with_temp_db do |db|
      future = Time.utc.to_unix + 3600
      path = "/catalog/a"
      id = db.add(path, ["z", "a", "f"], validate_path: false, expires_at: future)
      db.add(path, ["b"], validate_path: false)
      db.add(path, ["old"], validate_path: false, expires_at: future - 7200)
      db.directories("f").map(&.tags).should eq([%w[a b f z]])
      db.directories("old").should be_empty
      db.tag_expirations(id).keys.should eq(%w[a f z])
      db.tag_expirations(id, include_past: true).keys.should eq(%w[a f old z])
      snapshot = Doma::Exporter.build(db, filter: Doma::Exporter::Filter.new(["f"], [] of String))
      snapshot.entries.map(&.tags).should eq([%w[a b f z]])
      snapshot.entries.first.expirations.try(&.keys).should eq(%w[a f z])
      db.find_entry(path).try(&.expirations).try(&.keys).should eq(%w[a f old z])
    end
  end
end

describe "Recent listing projection" do
  it "pairs signed deadlines and sorted punctuation tags without losing expired or empty paths" do
    with_temp_db do |db|
      db.add("/compact/a", ["work:core", "C++"], validate_path: false, expires_at: -1_i64)
      db.add("/compact/a", ["z"], validate_path: false, expires_at: Int64::MAX)
      db.add("/compact/b", [] of String, validate_path: false)
      db.add("/compact/c", ["gone"], validate_path: false, expires_at: 1_i64)
      [nil, 2_i64].each do |cutoff|
        rows = [] of Doma::Entry
        db.each_listing(sort: Doma::Database::SortBy::Recent, active_at: cutoff, paths: Set{"/compact/a", "/compact/b", "/compact/c"}) { |row| rows << row }
        rows.map(&.path).should eq(%w[/compact/a /compact/b /compact/c])
        rows.first.tags.should eq(cutoff ? ["z"] : %w[C++ work:core z])
        rows.first.expirations.try(&.["z"]).should eq(Int64::MAX)
        rows.last.tags.should eq(cutoff ? [] of String : ["gone"])
      end
    end
  end
end

describe "Picker aggregates" do
  it "counts live matches once and preserves the path tie break" do
    with_temp_db do |db|
      db.first_and_count(Doma::Database::SortBy::Recent).should eq({nil, 0_i64})
      %w[z b c].each { |name| db.add("/picker/#{name}", %w[x y], validate_path: false) }
      db.add("/picker/a", %w[x], validate_path: false, expires_at: 1_i64)
      db.first_path_and_count(%w[x], [] of String, false, Set(String).new).should eq({"/picker/b", 3_i64})
      db.first_path_and_count(%w[x], %w[y], true, Set(String).new).should eq({"/picker/a", 1_i64})
      db.first_and_count(Doma::Database::SortBy::Recent).should eq({"/picker/a", 4_i64})
      db.bump_used!("/picker/z")
      db.first_and_count(Doma::Database::SortBy::Recent).should eq({"/picker/z", 4_i64})
    end
  end
end

describe "Removal identity conflicts" do
  it "rejects stale duplicate identities even across the SQL bind boundary" do
    with_temp_db do |db|
      db.add("/identity", %w[a], validate_path: false)
      id = db.removal_target("/identity") || raise "missing test registration"
      candidates = Array.new(Doma::Sql::MAX_BINDS, id)
      candidates << id.copy_with(path: "/moved")
      db.remove_selected!(candidates, missing_only: false) { raise "unexpected deletion" }.should be_empty
      db.path_registered?("/identity").should be_true
    end
  end
end

describe "Projected pins" do
  it "respects repeated literals, expired exclusions and stale identities" do
    with_temp_db do |db|
      db.add("/pin/a", %w[dev js], validate_path: false)
      db.add("/pin/a", %w[old], validate_path: false, expires_at: 1_i64)
      db.add("/pin/b", %w[dev js old], validate_path: false)
      db.add("/pin/c", %w[dev js], validate_path: false)
      matches = db.pin_targets(%w[dev js dev], %w[old])
      matches.map(&.path).should eq(%w[/pin/a /pin/c])
      db.move_path("/pin/c", "/pin/other", validate_path: false)
      expect_raises(Doma::ConflictError) { db.pin("snapshot", matches, 60_i64) }
      db.tag_exists?("snapshot").should be_false
    end
  end
end
