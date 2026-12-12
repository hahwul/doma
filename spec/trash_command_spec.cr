require "./spec_helper"
require "json"

# Coverage for the soft-delete recovery path: `rm <path>` writes a
# snapshot, `doma trash list/restore/empty` reads it back. Each spec
# uses an isolated DOMA_HOME so the JSONL store can't bleed between
# cases.

private DOMA_BIN = File.expand_path("../bin/doma", __DIR__)

private def run(args : Array(String), env : Hash(String, String) = {} of String => String) : NamedTuple(out: String, err: String, status: Process::Status)
  stdout_buf = IO::Memory.new
  stderr_buf = IO::Memory.new
  status = Process.run(DOMA_BIN, args, env: env, output: stdout_buf, error: stderr_buf)
  {out: stdout_buf.to_s, err: stderr_buf.to_s, status: status}
end

private def with_home(&)
  home = File.tempname("doma-trash-spec")
  FileUtils.mkdir_p(home)
  begin
    yield home
  ensure
    FileUtils.rm_rf(home)
  end
end

describe "doma rm soft-delete" do
  it "keeps argument order when trashing a batch and restores the last argument first" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      env = {"DOMA_HOME" => home}
      paths = %w[a b c].map { |name| File.join(File.realpath(home), name) }
      paths.each { |path| Dir.mkdir(path) }
      run(["add", *paths, "-t", "team"], env)[:status].success?.should be_true
      run(["rm", *paths.reverse], env)[:status].success?.should be_true
      records = JSON.parse(run(["trash", "list", "--json"], env)[:out]).as_a
      records.map(&.["path"].as_s).should eq(paths)
      run(["trash", "restore"], env)[:status].success?.should be_true
      run(["list", "-t", "team", "--paths"], env)[:out].chomp.should eq(paths.first)
    end
  end

  it "keeps partial success and reports duplicate arguments as misses" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      env = {"DOMA_HOME" => home}
      run(["add", home, "-t", "team"], env)[:status].success?.should be_true
      run(["rm", home, home], env)[:status].exit_code.should eq(3)
      JSON.parse(run(["trash", "list", "--json"], env)[:out]).as_a.size.should eq(1)
    end
  end

  it "[bare rm] writes the entry to the trash and removes from db" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      run(["add", "/tmp", "-t", "scratch"], {"DOMA_HOME" => home})
      r = run(["rm", "/tmp"], {"DOMA_HOME" => home})
      r[:status].exit_code.should eq(0)
      r[:out].should contain("trashed")
      r[:out].should contain("doma trash restore")
      File.exists?(File.join(home, "trash.jsonl")).should be_true

      list = run(["list"], {"DOMA_HOME" => home})
      list[:out].should_not contain("/tmp")
    end
  end

  it "[--hard] bypasses the trash" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      run(["add", "/tmp", "-t", "scratch"], {"DOMA_HOME" => home})
      r = run(["rm", "/tmp", "--hard", "--yes"], {"DOMA_HOME" => home})
      r[:status].exit_code.should eq(0)
      r[:out].should contain("permanent")
      File.exists?(File.join(home, "trash.jsonl")).should be_false
    end
  end

  it "[--hard, no --yes] refuses non-interactively instead of silently deleting" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      run(["add", "/tmp", "-t", "scratch"], {"DOMA_HOME" => home})
      r = run(["rm", "/tmp", "--hard"], {"DOMA_HOME" => home})
      r[:status].exit_code.should eq(1)
      r[:err].should contain("--hard requires --yes")

      list = run(["list"], {"DOMA_HOME" => home})
      list[:out].should contain(REAL_TMP)
    end
  end

  it "[rm -t TAG] does not touch the trash (it's a tag op, not a delete)" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      run(["add", "/tmp", "-t", "a", "-t", "b"], {"DOMA_HOME" => home})
      r = run(["rm", "/tmp", "-t", "a"], {"DOMA_HOME" => home})
      r[:status].exit_code.should eq(0)
      File.exists?(File.join(home, "trash.jsonl")).should be_false
    end
  end
end

describe "doma trash" do
  it "[list, empty] reports 'trash is empty' when nothing has been deleted" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      r = run(["trash", "list"], {"DOMA_HOME" => home})
      r[:status].exit_code.should eq(0)
      r[:out].should contain("trash is empty")
    end
  end

  it "[list] shows trashed entries with id/age/path/tags" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      run(["add", "/tmp", "-t", "scratch", "-t", "demo"], {"DOMA_HOME" => home})
      run(["rm", "/tmp"], {"DOMA_HOME" => home})
      r = run(["trash", "list"], {"DOMA_HOME" => home})
      r[:status].exit_code.should eq(0)
      r[:out].should contain(REAL_TMP)
      r[:out].should contain("scratch")
      r[:out].should contain("demo")
    end
  end

  it "[list --json] emits a parseable JSON array with short_id, path, and tags" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      run(["add", "/tmp", "-t", "scratch", "-t", "demo"], {"DOMA_HOME" => home})
      run(["rm", "/tmp"], {"DOMA_HOME" => home})
      r = run(["trash", "list", "--json"], {"DOMA_HOME" => home})
      r[:status].exit_code.should eq(0)
      json = JSON.parse(r[:out])
      json.as_a.size.should eq(1)
      entry = json.as_a.first.as_h
      entry["short_id"].as_s.should_not be_empty
      entry["path"].as_s.should contain("tmp")
      entry["tags"].as_a.map(&.as_s).sort!.should eq(["demo", "scratch"])
      entry.has_key?("deleted_at").should be_true
      entry.has_key?("expirations").should be_true
    end
  end

  it "[list --json] on empty trash emits an empty JSON array" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      r = run(["trash", "list", "--json"], {"DOMA_HOME" => home})
      r[:status].exit_code.should eq(0)
      JSON.parse(r[:out]).as_a.size.should eq(0)
    end
  end

  it "[restore] re-inserts path with original tags" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      run(["add", "/tmp", "-t", "scratch", "-t", "demo"], {"DOMA_HOME" => home})
      run(["rm", "/tmp"], {"DOMA_HOME" => home})

      # Pull the short_id out of trash list (column 1).
      list = run(["trash", "list"], {"DOMA_HOME" => home})
      data_line = list[:out].lines.find!(&.includes?(REAL_TMP))
      sid = data_line.split.first

      r = run(["trash", "restore", sid], {"DOMA_HOME" => home})
      r[:status].exit_code.should eq(0)
      r[:out].should contain("restored")

      tags = run(["tags", "--names"], {"DOMA_HOME" => home})
      lines = tags[:out].split('\n', remove_empty: true).sort!
      lines.should eq(["demo", "scratch"])
    end
  end

  it "[restore, no id] undoes the most recent deletion" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      first = File.tempname("doma-undo-1")
      second = File.tempname("doma-undo-2")
      FileUtils.mkdir_p(first)
      FileUtils.mkdir_p(second)
      begin
        run(["add", first, "-t", "older"], {"DOMA_HOME" => home})
        run(["add", second, "-t", "newer"], {"DOMA_HOME" => home})
        run(["rm", first], {"DOMA_HOME" => home})
        run(["rm", second], {"DOMA_HOME" => home}) # newest deletion

        r = run(["trash", "restore"], {"DOMA_HOME" => home})
        r[:status].exit_code.should eq(0)
        r[:out].should contain("restored")

        # Only the newest (`second`) comes back; `first` stays in trash.
        run(["list", "-t", "newer", "--paths"], {"DOMA_HOME" => home})[:out].strip.should_not be_empty
        run(["list", "-t", "older", "--paths"], {"DOMA_HOME" => home})[:out].strip.should be_empty
      ensure
        FileUtils.rm_rf(first)
        FileUtils.rm_rf(second)
      end
    end
  end

  it "[restore, no id, empty trash] errors cleanly" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      r = run(["trash", "restore"], {"DOMA_HOME" => home})
      r[:status].exit_code.should_not eq(0)
      r[:err].should contain("trash is empty")
    end
  end

  it "[restore prefix] resolves a unique short_id prefix" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      run(["add", "/tmp", "-t", "x"], {"DOMA_HOME" => home})
      run(["rm", "/tmp"], {"DOMA_HOME" => home})

      list = run(["trash", "list"], {"DOMA_HOME" => home})
      data_line = list[:out].lines.find!(&.includes?(REAL_TMP))
      sid = data_line.split.first
      prefix = sid[0..2]

      r = run(["trash", "restore", prefix], {"DOMA_HOME" => home})
      r[:status].exit_code.should eq(0)
    end
  end

  it "[restore] refuses when path is already registered" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      run(["add", "/tmp", "-t", "old"], {"DOMA_HOME" => home})
      run(["rm", "/tmp"], {"DOMA_HOME" => home})
      run(["add", "/tmp", "-t", "fresh"], {"DOMA_HOME" => home})

      list = run(["trash", "list"], {"DOMA_HOME" => home})
      data_line = list[:out].lines.find!(&.includes?(REAL_TMP))
      sid = data_line.split.first

      r = run(["trash", "restore", sid], {"DOMA_HOME" => home})
      r[:status].exit_code.should eq(4)
      r[:err].should contain("already registered")
      r[:err].should contain("--merge")
    end
  end

  it "[restore --merge] folds tags into the existing row" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      run(["add", "/tmp", "-t", "old"], {"DOMA_HOME" => home})
      run(["rm", "/tmp"], {"DOMA_HOME" => home})
      run(["add", "/tmp", "-t", "fresh"], {"DOMA_HOME" => home})

      list = run(["trash", "list"], {"DOMA_HOME" => home})
      data_line = list[:out].lines.find!(&.includes?(REAL_TMP))
      sid = data_line.split.first

      r = run(["trash", "restore", sid, "--merge"], {"DOMA_HOME" => home})
      r[:status].exit_code.should eq(0)

      tags = run(["tags", "--names"], {"DOMA_HOME" => home})
      lines = tags[:out].split('\n', remove_empty: true).sort!
      lines.should eq(["fresh", "old"])
    end
  end

  it "[restore unknown] errors when no entry matches the prefix" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      r = run(["trash", "restore", "deadbee"], {"DOMA_HOME" => home})
      r[:status].exit_code.should eq(3)
      r[:err].should contain("no trash entry")
    end
  end

  it "[empty] purges the whole trash" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      run(["add", "/tmp", "-t", "x"], {"DOMA_HOME" => home})
      run(["rm", "/tmp"], {"DOMA_HOME" => home})
      r = run(["trash", "empty", "--yes"], {"DOMA_HOME" => home})
      r[:status].exit_code.should eq(0)
      r[:out].should contain("purged 1")
      run(["trash", "list"], {"DOMA_HOME" => home})[:out].should contain("trash is empty")
    end
  end

  it "[empty, no --yes] refuses non-interactively instead of silently purging" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      run(["add", "/tmp", "-t", "x"], {"DOMA_HOME" => home})
      run(["rm", "/tmp"], {"DOMA_HOME" => home})
      r = run(["trash", "empty"], {"DOMA_HOME" => home})
      r[:status].exit_code.should eq(1)
      r[:err].should contain("trash empty requires --yes")
      run(["trash", "list"], {"DOMA_HOME" => home})[:out].should contain(REAL_TMP)
    end
  end

  it "[empty --older 1d] keeps fresh entries when threshold is in the future" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      run(["add", "/tmp", "-t", "x"], {"DOMA_HOME" => home})
      run(["rm", "/tmp"], {"DOMA_HOME" => home})
      r = run(["trash", "empty", "--older", "1d"], {"DOMA_HOME" => home})
      r[:status].exit_code.should eq(0)
      r[:out].should contain("nothing to purge")
      run(["trash", "list"], {"DOMA_HOME" => home})[:out].should contain(REAL_TMP)
    end
  end

  it "[unknown action] errors with did-you-mean" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_home do |home|
      r = run(["trash", "rstore", "abc"], {"DOMA_HOME" => home})
      r[:status].exit_code.should eq(1)
      r[:err].should contain("unknown trash action")
      r[:err].should contain("Did you mean 'restore'")
    end
  end
end

# Unit-level coverage for `Trash.restore!`'s TTL handling. Exercises the
# SQL conflict resolution directly (the binary path can only set future
# TTLs, which can't surface the stale-deadline clobber). `DOMA_HOME` is
# pointed at a temp dir so the trash lock/file stay isolated.
private def with_trash_env(&)
  prev_home = ENV["DOMA_HOME"]?
  home = File.tempname("doma-trash-unit")
  FileUtils.mkdir_p(home)
  ENV["DOMA_HOME"] = home
  dir = File.tempname("doma-trash-unit-dir")
  FileUtils.mkdir_p(dir)
  begin
    with_temp_db do |db|
      yield db, Doma::Validator.canonicalize(dir)
    end
  ensure
    prev_home ? (ENV["DOMA_HOME"] = prev_home) : ENV.delete("DOMA_HOME")
    FileUtils.rm_rf(home)
    FileUtils.rm_rf(dir)
  end
end

private def trash_entry(path : String, tags : Array(String), expirations : Hash(String, Int64))
  now = Time.utc.to_unix
  Doma::Trash::Entry.new(
    deleted_at: now,
    short_id: "uni1234",
    path: path,
    basename: File.basename(path),
    last_used_at: now,
    tags: tags,
    expirations: expirations,
  )
end

describe "Doma::Trash.restore! TTL handling" do
  it "[--merge] does not clobber a live tag's TTL with a stale snapshot deadline" do
    with_trash_env do |db, path|
      # Live row: `keep` is permanent (no expiry).
      db.add(path, ["keep"])
      id = db.directories.first.id

      # Snapshot carries a long-lapsed deadline for the same tag.
      stale = Time.utc.to_unix - 3600
      snapshot = trash_entry(path, ["keep"], {"keep" => stale})
      Doma::Trash.add!(snapshot)
      Doma::Trash.restore!(db, snapshot, merge: true)

      # DO NOTHING keeps the live binding: `keep` stays permanent, so it
      # has no expiry. The pre-fix DO UPDATE would have stamped it with
      # `stale`, silently expiring a tag the user made permanent.
      db.tag_expirations(id, include_past: true).has_key?("keep").should be_false
    end
  end

  it "[--merge] still folds in a brand-new tag with its snapshot TTL" do
    with_trash_env do |db, path|
      db.add(path, ["keep"])
      id = db.directories.first.id

      future = Time.utc.to_unix + 86_400
      snapshot = trash_entry(path, ["temp"], {"temp" => future})
      Doma::Trash.add!(snapshot)
      Doma::Trash.restore!(db, snapshot, merge: true)

      db.tag_expirations(id, include_past: true)["temp"]?.should eq(future)
    end
  end

  it "[fresh restore] re-applies the snapshot's TTL on a not-yet-registered path" do
    with_trash_env do |db, path|
      future = Time.utc.to_unix + 86_400
      snapshot = trash_entry(path, ["temp"], {"temp" => future})
      Doma::Trash.add!(snapshot)
      Doma::Trash.restore!(db, snapshot)

      id = db.directories.first.id
      db.tag_expirations(id, include_past: true)["temp"]?.should eq(future)
    end
  end
end
