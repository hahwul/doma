require "./spec_helper"

# CLI invocation specs that pin the pipeline-friendly output forms. We
# spawn the actual binary so the assertions cover argv parsing, not just
# the command class internals.

private DOMA_BIN = File.expand_path("../bin/doma", __DIR__)

private def with_seeded_db(&)
  home = File.tempname("doma-pipe")
  FileUtils.mkdir_p(home)
  begin
    seed = ->(args : Array(String)) {
      sink = IO::Memory.new
      Process.run(DOMA_BIN, args, env: {"DOMA_HOME" => home}, output: sink, error: sink).success?.should be_true
    }
    seed.call(["add", "/tmp", "-t", "scratch"])
    seed.call(["add", Dir.current, "-t", "crystal,cli"])
    yield home
  ensure
    FileUtils.rm_rf(home)
  end
end

private def run_doma(home : String, args : Array(String)) : String
  buf = IO::Memory.new
  Process.run(DOMA_BIN, args, env: {"DOMA_HOME" => home}, output: buf, error: STDERR)
  buf.to_s
end

describe "pipeline-friendly output" do
  it "list --paths emits one path per line, terminated" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_seeded_db do |home|
      stdout = run_doma(home, ["list", "--paths"])
      lines = stdout.split('\n', remove_empty: true)
      lines.size.should eq(2)
      lines.each(&.should(start_with('/')))
    end
  end

  it "list -0 emits NUL-separated paths" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_seeded_db do |home|
      stdout = run_doma(home, ["list", "-0"])
      stdout.should_not contain('\n')
      parts = stdout.split('\0', remove_empty: true)
      parts.size.should eq(2)
    end
  end

  it "list -t crystal -0 filters and stays NUL-separated" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_seeded_db do |home|
      stdout = run_doma(home, ["list", "-t", "crystal", "-0"])
      parts = stdout.split('\0', remove_empty: true)
      parts.size.should eq(1)
    end
  end

  it "tags -0 emits NUL-separated names" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_seeded_db do |home|
      stdout = run_doma(home, ["tags", "-0"])
      stdout.should_not contain('\n')
      parts = stdout.split('\0', remove_empty: true)
      parts.sort!.should eq(["cli", "crystal", "scratch"])
    end
  end

  it "list --json is parseable JSON" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_seeded_db do |home|
      stdout = run_doma(home, ["list", "--json"])
      parsed = JSON.parse(stdout)
      parsed.as_a.size.should eq(2)
      parsed.as_a.each do |entry|
        entry["path"].as_s.should start_with('/')
        entry["tags"].as_a.should_not be_empty
      end
    end
  end
end

describe "literal path filters" do
  it "keeps grouped paths unique, ordered and NUL terminated, with untagged paths last" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_temp_db do |db|
      db.add("/p/a", [] of String, validate_path: false)
      db.add("/p/b", ["c", "b"], validate_path: false)
      db.add("/p/c", ["a", "b"], validate_path: false)
      db.add("/p/d", ["a"], validate_path: false)
      db.add("/p/a", ["a"], validate_path: false, expires_at: 1_i64)
      args = %w[list --by tag -0]
      expected = "/p/c\0/p/d\0/p/b\0/p/a\0"
      run_doma(Doma::Config.home, args).should eq(expected)
      run_doma(Doma::Config.home, args + ["-x", "other"]).should eq(expected)
      run_doma(Doma::Config.home, args + ["--include-expired"]).should eq("/p/a\0/p/c\0/p/d\0/p/b\0")
    end
  end

  it "intersects tags and excludes live matches without hiding untagged paths" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_temp_db do |db|
      home = Doma::Config.home
      db.add("/p/a", ["red", "blue"], validate_path: false)
      db.add("/p/a", ["skip"], validate_path: false, expires_at: 1_i64)
      db.add("/p/b", ["blue", "skip"], validate_path: false)
      db.add("/p/c", [] of String, validate_path: false)
      db.add("/p/d", ["blue", "red"], validate_path: false)
      db.bump_used_safe("/p/d")

      args = ["list", "-t", "red,blue,red", "-x", "skip,other", "--by", "recent", "-0"]
      run_doma(home, args).should eq("/p/d\0/p/a\0")
      run_doma(home, args + ["--include-expired"]).should eq("/p/d\0")
      run_doma(home, %w[list -x skip --paths]).should eq("/p/a\n/p/c\n/p/d\n")
      preview = ["-q", "run", "red", "-t", "blue", "-x", "skip", "--dry-run", "--", "false"]
      run_doma(home, preview).should eq("/p/a\n/p/d\n")

      pick = ["-q", "list", "--pick", "--first", "-t", "red,blue", "-x", "skip", "--by", "path"]
      run_doma(home, pick).should eq("/p/a\n")
      db.find_entry("/p/a").try(&.last_used_at).should_not eq(0)
      run_doma(home, pick + ["--include-expired"]).should eq("/p/d\n")

      # A selector over the portable SQLite bind limit uses the reader.
      many = Array.new(Doma::Sql::MAX_BINDS) { |i| "other#{i}" }
      run_doma(home, ["list", "-t", "blue", "-x", many.join(','), "--paths"]).should eq("/p/a\n/p/b\n/p/d\n")
    end
  end
end

describe "streamed selectors" do
  it "deduplicates a glob after checking depth and expiry in both sort orders" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_temp_db do |db|
      home = Doma::Config.home
      db.add("/p/a", %w[work/one work/two keep], validate_path: false)
      db.add("/p/b", %w[work/deep/only], validate_path: false)
      db.add("/p/c", %w[work/old], validate_path: false, expires_at: 1_i64)
      db.add("/p/d", %w[work/last], validate_path: false)
      db.bump_used!("/p/d")
      args = %w[list -t work/* -0]
      run_doma(home, args).should eq("/p/a\0/p/d\0")
      run_doma(home, args + %w[--by recent --include-expired]).should eq("/p/d\0/p/a\0/p/c\0")
      run_doma(home, %w[-q list -t work/* --pick --first]).should eq("/p/d\n")
      run_doma(home, %w[-q run work/* --dry-run -- true]).should eq("/p/a\n/p/d\n")
      rows = JSON.parse(run_doma(home, %w[run work/* -x ke* --dry-run --json -- true]))
      rows.as_a.map(&.["path"].as_s).should eq(["/p/d"])
    end
  end

  it "keeps failed selectors ordered across the SQLite bind budget" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_temp_db do |db|
      home = Doma::Config.home
      %w[a b c].each { |name| db.add("/p/#{name}", ["work"], validate_path: false) }
      db.add("/p/c", ["expired"], validate_path: false, expires_at: 1_i64)
      db.bump_used!("/p/c")
      args = %w[list -t @failed -t work --by recent --paths]
      {0, Doma::Sql::MAX_BINDS - 3, Doma::Sql::MAX_BINDS + 1}.each do |size|
        Doma::LastRun.save(%w[/p/c /p/a /p/c] + Array.new(size) { |i| "/gone/#{i}" })
        run_doma(home, args).should eq("/p/c\n/p/a\n")
        run_doma(home, %w[list -x @failed --paths]).should eq("/p/b\n")
        run_doma(home, %w[-q run @failed -t work --dry-run -- true]).should eq("/p/a\n/p/c\n")
        run_doma(home, %w[list -t @failed -x @failed --json]).should eq("[]\n")
      end
      Doma::LastRun.save([] of String)
      run_doma(home, %w[list -t @failed --json]).should eq("[]\n")
    end
  end

  it "counts nested groups once and retains lexical leaf order" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_temp_db do |db|
      db.add("/p/a", %w[work work/b work/a work/sub/z], validate_path: false)
      db.add("/p/b", %w[work/sub/z], validate_path: false)
      run_doma(Doma::Config.home, %w[tags --tree --all]).should eq(
        "work/\t4\n  ├─ sub/\t2\n  │  └─ z\t2\n  ├─ a\t1\n  └─ b\t1\n\nwork\t1\n"
      )
    end
  end
end

describe "--any-tag" do
  it "applies OR before grouping or picking and respects expiry and the bind limit" do
    pending! "binary not built" unless File.exists?(DOMA_BIN)
    with_temp_db do |db|
      home = Doma::Config.home
      db.add("/p/a", %w[work], validate_path: false)
      db.add("/p/a", %w[rust], validate_path: false, expires_at: 1_i64)
      db.add("/p/b", %w[work web], validate_path: false)
      db.add("/p/c", %w[work web rust], validate_path: false)
      db.add("/p/d", %w[work rust archived], validate_path: false)
      db.add("/p/e", %w[rust], validate_path: false)
      db.bump_used!("/p/c")
      args = ["-t", "work", "--any-tag", "rust,web,rust", "-x", "archived"]
      run_doma(home, %w[list --paths] + args).should eq("/p/b\n/p/c\n")
      run_doma(home, %w[list --paths --include-expired] + args).should eq("/p/a\n/p/b\n/p/c\n")
      run_doma(home, %w[list --by recent -0] + args).should eq("/p/c\0/p/b\0")
      run_doma(home, %w[list --by tag -0] + args).should eq("/p/c\0/p/b\0")
      run_doma(home, %w[-q list --pick --first --by path] + args).should eq("/p/b\n")
      run_doma(home, %w[-q run] + args + %w[--dry-run -- true]).should eq("/p/b\n/p/c\n")
      run_doma(home, ["-q", "run", "wo*", "--any-tag", "web,rust", "-x", "arch*", "--dry-run", "--", "true"]).should eq("/p/b\n/p/c\n")
      Doma::LastRun.save(%w[/p/a /p/c])
      result = JSON.parse(run_doma(home, %w[list -t @failed --json] + args))
      result.as_a.map(&.["path"].as_s).should eq(["/p/c"])

      many = Array.new(Doma::Sql::MAX_BINDS) { |i| "other#{i}" } << "web"
      run_doma(home, %w[list --paths --any-tag] + [many.join(',')]).should eq("/p/b\n/p/c\n")
    end
  end
end
