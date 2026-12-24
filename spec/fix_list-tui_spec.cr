require "./spec_helper"

# Regressions for the list/TUI bug group. CLI cases shell out to bin/doma
# with every DOMA_* path pinned under a temp home.

private FIX_LT_BIN = File.expand_path("../bin/doma", __DIR__)

private def lt_run(args : Array(String), home : String, *, chdir : String? = nil)
  out_io = IO::Memory.new
  err_io = IO::Memory.new
  env = {
    "DOMA_HOME"    => home,
    "DOMA_DB"      => File.join(home, "doma.db"),
    "DOMA_CONFIG"  => File.join(home, "config.yml"),
    "DOMA_NO_TUI"  => "1",
    "DOMA_CD_FILE" => nil,
    "NO_COLOR"     => "1",
  }
  status = Process.run(FIX_LT_BIN, args, env: env, chdir: chdir, output: out_io, error: err_io)
  {out: out_io.to_s, err: err_io.to_s, status: status}
end

private def with_lt_home(&)
  home = File.tempname("doma-fix-lt")
  FileUtils.mkdir_p(home)
  begin
    yield File.realpath(home)
  ensure
    FileUtils.rm_rf(home)
  end
end

describe "list/tui fixes" do
  describe "Database#search (#6)" do
    it "matches an NFD-stored path from an NFC query, and folds non-ASCII case" do
      with_temp_db do |db|
        nfd = "/x/#{"프로젝트".unicode_normalize(:nfd)}"
        db.add(nfd, [] of String, validate_path: false)
        db.add("/x/école", [] of String, validate_path: false)
        db.search("프로젝트").map(&.path).should eq([nfd])
        db.search("ÉCOLE").map(&.path).should eq(["/x/école"])
        db.search("100%").should be_empty
      end
    end
  end

  describe "Suggester.tag_hint_for (#85/#98)" do
    it "suggests ** when only deeper children exist" do
      Doma::Suggester.tag_hint_for("team", ["team/proj/api"])
        .should eq("did you mean 'team/**'? (matches team/proj/api)")
    end

    it "keeps * and samples only one-level children when some exist" do
      Doma::Suggester.tag_hint_for("work", ["work/a/deep", "work/b"])
        .should eq("did you mean 'work/*'? (matches work/b)")
    end
  end

  describe "doma list" do
    it "distinguishes ambiguous, filtered-out and missing picks without stamping usage" do
      pending! "binary not built" unless File.exists?(FIX_LT_BIN)
      with_temp_db do |db|
        home = Doma::Config.home
        db.add("/p/a", %w[work a], validate_path: false)
        db.add("/p/b", %w[work b], validate_path: false)
        args = %w[-q list -t work --pick --query]
        ambiguous = lt_run(args + ["#work"], home)
        ambiguous[:status].exit_code.should eq(4)
        ambiguous[:err].should contain("matches 2 directories")
        miss = lt_run(args + ["unknown"], home)
        miss[:status].exit_code.should eq(3)
        miss[:err].should contain("no directories match 'unknown'")
        db.directories.map(&.last_used_at).should eq([0, 0])
        lt_run(args + ["#b"], home)[:out].should eq("/p/b\n")
      end
    end

    it "uses the last --by value for JSON output and picking" do
      pending! "binary not built" unless File.exists?(FIX_LT_BIN)
      with_lt_home do |home|
        lt_run(["add", home, "-t", "work"], home)[:status].success?.should be_true

        flat = lt_run(["list", "--by", "path", "--json"], home)
        repeated = lt_run(["list", "--by", "tag", "--by", "path", "--json"], home)
        flat[:status].success?.should be_true
        repeated[:status].success?.should be_true
        JSON.parse(flat[:out]).as_a.map(&.["path"].as_s).should eq([home])
        JSON.parse(repeated[:out]).should eq(JSON.parse(flat[:out]))

        recent = lt_run(["list", "--by", "recent", "--pick", "--first"], home)
        repeated_pick = lt_run(["list", "--by", "tag", "--by", "recent", "--pick", "--first"], home)
        recent[:status].success?.should be_true
        repeated_pick[:status].success?.should be_true
        recent[:out].lines.should eq([home])
        repeated_pick[:out].should eq(recent[:out])
      end
    end

    it "validates filters before emitting a partial JSON array" do
      pending! "binary not built" unless File.exists?(FIX_LT_BIN)
      with_lt_home do |home|
        r = lt_run(["list", "--json", "-x", "*" * (Doma::TagGlob::MAX_PATTERN_LEN + 1)], home)
        r[:status].exit_code.should eq(2)
        r[:out].should be_empty
      end
    end

    it "combines normalized search, strict globs, exclusions, recency and expiry" do
      pending! "binary not built" unless File.exists?(FIX_LT_BIN)
      with_lt_home do |home|
        stem = File.join(home, "프로젝트".unicode_normalize(:nfd))
        Doma::Database.open(File.join(home, "doma.db")) do |db|
          db.add("#{stem}-a", ["team/a", "dev"], validate_path: false)
          db.add("#{stem}-b", ["team/b", "dev"], validate_path: false)
          db.add("#{stem}-deep", ["team/a/sub", "dev"], validate_path: false)
          db.add("#{stem}-skip", ["team/a", "dev", "skip"], validate_path: false)
          db.add("#{stem}-old", ["team/a", "dev"], validate_path: false, expires_at: 1_i64)
          db.add("#{stem}-other", ["dev"], validate_path: false)
          db.add(File.join(home, "other"), ["team/a", "dev"], validate_path: false)
          db.bump_used!("#{stem}-b")
        end

        args = ["list", "프로젝트", "-t", "team/*", "-t", "dev", "-x", "skip", "--by", "recent"]
        paths = lt_run(args + ["--paths"], home)
        paths[:status].success?.should be_true
        paths[:out].lines.should eq(["#{stem}-b", "#{stem}-a"])
        lt_run(args, home)[:err].should contain("2 tags hidden by TTL")
        audit = lt_run(args + ["--include-expired", "--json"], home)
        rows = JSON.parse(audit[:out]).as_a
        rows.map(&.["path"].as_s).should eq(["#{stem}-b", "#{stem}-a", "#{stem}-old"])
        rows.last["expirations"]["dev"].as_i.should eq(1)
      end
    end

    it "scopes the TTL footer to the filter, and shows it when an expired tag empties the result (#8)" do
      pending! "binary not built" unless File.exists?(FIX_LT_BIN)
      with_lt_home do |home|
        kr = File.join(home, "kr").tap { |d| Dir.mkdir(d) }
        old = File.join(home, "old").tap { |d| Dir.mkdir(d) }
        Doma::Database.open(File.join(home, "doma.db")) do |db|
          db.add(kr, ["kr"])
          db.add(old, ["old"], expires_at: Time.utc.to_unix - 100)
        end
        lt_run(["list", "-t", "kr"], home)[:err].should_not contain("hidden by TTL")
        r = lt_run(["list", "-t", "old"], home)
        r[:err].should contain("no directories tagged 'old'")
        r[:err].should contain("1 tag hidden by TTL")
        lt_run(["list"], home)[:err].should contain("1 tag hidden by TTL")
      end
    end

    it "drops both footers under -q (#11)" do
      pending! "binary not built" unless File.exists?(FIX_LT_BIN)
      with_lt_home do |home|
        gone = File.join(home, "gone").tap { |d| Dir.mkdir(d) }
        Doma::Database.open(File.join(home, "doma.db")) do |db|
          db.add(gone, ["g"], expires_at: Time.utc.to_unix + 3600)
          db.add(gone, ["e"], expires_at: Time.utc.to_unix - 100)
        end
        Dir.delete(gone)
        lt_run(["list"], home)[:err].should contain("path is missing")
        r = lt_run(["-q", "list"], home)
        r[:err].should_not contain("hidden by TTL")
        r[:err].should_not contain("missing")
      end
    end

    it "names -x when -x gets an empty value (#37)" do
      pending! "binary not built" unless File.exists?(FIX_LT_BIN)
      with_lt_home do |home|
        lt_run(["list", "-x", ""], home)[:err].should contain("-x got an empty value")
      end
    end

    it "does not crash on a path it cannot stat (#43)" do
      pending! "binary not built" unless File.exists?(FIX_LT_BIN)
      with_lt_home do |home|
        inner = File.join(home, "locked", "inner").tap { |d| FileUtils.mkdir_p(d) }
        lt_run(["add", inner, "-t", "lk"], home)
        File.chmod(File.join(home, "locked"), 0o000)
        begin
          [["list"], ["list", "--check"], ["list", "-t", "lk", "--json", "--check"]].each do |args|
            r = lt_run(args, home)
            r[:err].should_not contain("internal error")
            r[:status].success?.should be_true
          end
        ensure
          File.chmod(File.join(home, "locked"), 0o755)
        end
      end
    end

    it "does not tell the user to add a path that is already registered (#86)" do
      pending! "binary not built" unless File.exists?(FIX_LT_BIN)
      with_lt_home do |home|
        Dir.mkdir(File.join(home, "alpha"))
        lt_run(["add", "alpha", "-t", "x"], home, chdir: home)
        r = lt_run(["list", "-t", "./alpha", "--pick"], home, chdir: home)
        r[:status].exit_code.should eq(3)
        r[:err].should contain("already registered")
        r[:err].should contain("#x")
        r[:err].should_not contain("doma add ./alpha\n")
      end
    end

    it "leaves expired tags out of the already-registered hint (#86)" do
      pending! "binary not built" unless File.exists?(FIX_LT_BIN)
      with_lt_home do |home|
        beta = File.join(home, "beta").tap { |d| Dir.mkdir(d) }
        Doma::Database.open(File.join(home, "doma.db")) do |db|
          db.add(beta, ["old"], expires_at: Time.utc.to_unix - 100)
        end
        r = lt_run(["list", "-t", "./beta", "--pick"], home, chdir: home)
        r[:err].should contain("already registered; it has no tags")
        r[:err].should_not contain("#old")
        Doma::Database.open(File.join(home, "doma.db")) { |db| db.add(beta, ["live"]) }
        r = lt_run(["list", "-t", "./beta", "--pick"], home, chdir: home)
        r[:err].should contain("pick it by tag: #live")
        r[:err].should_not contain("#old")
      end
    end
  end
end

describe "Grouped listing output" do
  it "shares escaped JSON rows and keeps expired-only paths in the last group" do
    pending! "binary not built" unless File.exists?(FIX_LT_BIN)
    with_temp_db do |db|
      home = Doma::Config.home
      path = "/group/한글\n\"quoted\""
      db.add(path, %w[z a], validate_path: false)
      db.add("/group/old", ["old"], expires_at: 1_i64, validate_path: false)
      db.add("/group/b", %w[b z], validate_path: false)
      result = lt_run(%w[list --by tag --json --check], home)
      result[:status].success?.should be_true
      groups = JSON.parse(result[:out]).as_h
      groups.keys.should eq(["a", "b", "z", ""])
      groups["a"][0].should eq(groups["z"][1])
      groups["a"][0]["path"].as_s.should eq(path)
      groups[""][0]["path"].as_s.should eq("/group/old")
      ordered = lt_run(%w[list --by tag -t z -0], home)
      ordered[:out].should eq("#{path}\0/group/b\0")
    end
  end
end
