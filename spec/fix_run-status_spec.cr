require "./spec_helper"
require "json"

# Regression coverage for the run/status bug group.

private FIX_RS_BIN = File.expand_path("../bin/doma", __DIR__)

private def rs_env(home : String) : Hash(String, String)
  {
    "DOMA_HOME"   => home,
    "DOMA_DB"     => File.join(home, "doma.db"),
    "DOMA_CONFIG" => File.join(home, "config.yml"),
    "DOMA_NO_TUI" => "1",
  }
end

private def rs(args : Array(String), home : String)
  out_io = IO::Memory.new
  err_io = IO::Memory.new
  status = Process.run(FIX_RS_BIN, args, env: rs_env(home), output: out_io, error: err_io)
  {out: out_io.to_s, err: err_io.to_s, status: status}
end

private def rs_git(dir : String, *args : String)
  Process.run("git", ["-c", "user.email=a@b", "-c", "user.name=a"] + args.to_a, chdir: dir).success?.should be_true
end

private def rs_repo(path : String) : String
  FileUtils.mkdir_p(path)
  rs_git(path, "init", "-q")
  rs_git(path, "commit", "-q", "--allow-empty", "-m", "x")
  path
end

private def with_rs_home(&)
  home = File.realpath(File.tempname("doma-fix-rs").tap { |d| FileUtils.mkdir_p(d) })
  begin
    yield home
  ensure
    Process.run("chmod", ["-R", "u+rwx", home])
    FileUtils.rm_rf(home)
  end
end

describe "run/status fixes" do
  it "status survives an unstat-able tracked path (13)" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      ok = rs_repo(File.join(home, "ok"))
      inner = File.join(home, "locked", "inner")
      FileUtils.mkdir_p(inner)
      rs(["add", ok, inner, "-t", "lk"], home)
      File.chmod(File.join(home, "locked"), 0o000)
      r = rs(["status", "lk"], home)
      r[:status].exit_code.should eq(0)
      r[:err].should_not contain("internal error")
      r[:out].should contain("✔ clean")
    end
  end

  it "run children get the default SIGPIPE (15)" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      rs(["add", home, "-t", "t"], home)
      r = rs(["run", "t", "--no-header", "--", "sh", "-c", "yes | head -1"], home)
      r[:status].exit_code.should eq(0)
      r[:err].should_not contain("Broken pipe")
    end
  end

  it "keeps stdout empty on a missed JSON preview" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      r = rs(["run", "missing", "--dry-run", "--json", "--", "true"], home)
      r[:status].exit_code.should eq(3)
      r[:out].should be_empty
    end
  end

  it "run targets in path order, like list --paths (16)" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      dirs = %w[a b c].map { |n| File.join(home, n).tap { |d| Dir.mkdir(d) } }
      rs(["add"] + dirs + ["-t", "w"], home)
      rs(["list", "-t", "w", "--pick", "c"], home)
      listed = rs(["list", "-t", "w", "--paths"], home)[:out]
      rs(["-q", "run", "w", "--dry-run", "--", "true"], home)[:out].should eq(listed)
      rows = JSON.parse(rs(["run", "w", "--json", "--", "true"], home)[:out]).as_a
      rows.map(&.["path"].as_s).should eq(listed.lines)
    end
  end

  it "run --json stays valid UTF-8 for non-UTF-8 child output (17)" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      rs(["add", home, "-t", "t"], home)
      r = rs(["run", "t", "--json", "--", "printf", "\\377x"], home)
      r[:out].valid_encoding?.should be_true
      JSON.parse(r[:out])[0]["stdout"].as_s.should end_with("x")
    end
  end

  it "status aligns rows with wide characters (18)" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      a = rs_repo(File.join(home, "한글"))
      b = rs_repo(File.join(home, "zz"))
      rs(["add", a, b, "-t", "st"], home)
      rows = rs(["status", "st"], home)[:out].lines.select(&.includes?("✔"))
      rows.size.should eq(2)
      cols = rows.map { |l| Doma::TUI::Text.display_width(l[0...l.index!("✔")]) }
      cols.uniq.size.should eq(1)
    end
  end

  it "missing-'--' hint keeps every selector (47)" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      rs(["run", "t", "-t", "t2", "echo", "hi"], home)[:err].should contain("did you mean: doma run t -t t2 -- echo hi")
      rs(["run", "-t", "a", "-t", "b", "echo", "hi"], home)[:err].should contain("did you mean: doma run -t a -t b -- echo hi")
      rs(["run", "t", "-x", "old", "echo", "hi"], home)[:err].should contain("did you mean: doma run t -x old -- echo hi")
      rs(["run", "-t", "git", "git", "pull"], home)[:err].should contain("did you mean: doma run -t git -- git pull")
      rs(["run", "-x", "old", "t", "-t", "t2", "echo", "hi"], home)[:err].should contain("did you mean: doma run t -t t2 -x old -- echo hi")
      rs(["run", "--parallel", "--jobs", "4", "t", "-t", "t2", "echo", "hi"], home)[:err].should contain("did you mean: doma run t -t t2 -- echo hi")
    end
  end

  it "status probe leaves .git/index alone (50)" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      repo = File.join(home, "r")
      FileUtils.mkdir_p(repo)
      rs_git(repo, "init", "-q")
      File.write(File.join(repo, "g"), "x")
      rs_git(repo, "add", "g")
      rs_git(repo, "commit", "-q", "-m", "x")
      rs(["add", repo, "-t", "t"], home)
      index = File.join(repo, ".git", "index")
      old = Time.utc - 1.hour
      File.touch(index, old)
      File.touch(File.join(repo, "g")) # stale stat info → git would refresh
      rs(["status", "t"], home)[:status].exit_code.should eq(0)
      File.info(index).modification_time.to_unix.should eq(old.to_unix)
    end
  end

  it "status reports a git spawn failure instead of 'not a git repo' (73)" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      rs(["add", home, "-t", "g"], home)[:status].success?.should be_true
      # Pass the PATH lookup and fail during spawn with EACCES: the
      # executable script points to a non-executable interpreter.
      git = File.join(home, "git")
      File.write(git, "#!/dev/null\n")
      File.chmod(git, 0o755)
      out_io = IO::Memory.new
      err_io = IO::Memory.new
      status = Process.run(FIX_RS_BIN, ["status", "g"],
        env: rs_env(home).merge({"PATH" => home}), output: out_io, error: err_io)
      out_io.to_s.should_not contain("not a git repo")
      status.success?.should be_false
      err_io.to_s.should contain("could not run git")
    end
  end

  it "run on an unenterable dir blames the dir, not the command (51)" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      locked = File.join(home, "locked")
      Dir.mkdir(locked)
      rs(["add", locked, "-t", "lk"], home)
      File.chmod(locked, 0o000)
      r = rs(["run", "lk", "--", "true"], home)
      r[:err].should contain("cannot enter directory")
      r[:err].should_not contain("'true'")
    end
  end

  it "--dry-run preview shell-quotes the command (52)" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      rs(["add", home, "-t", "t"], home)
      r = rs(["run", "t", "--dry-run", "--", "sh", "-c", %(rm -rf "x y")], home)
      r[:err].should contain(%(would run `sh -c 'rm -rf "x y"'`))
    end
  end

  it "a second Ctrl-C under --json keeps passed dirs out of @failed (88)" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      a = File.join(home, "a").tap { |d| Dir.mkdir(d) }
      b = File.join(home, "b").tap { |d| Dir.mkdir(d) }
      rs(["add", a, b, "-t", "ww"], home)
      process = Process.new(FIX_RS_BIN, ["run", "ww", "--json", "--", "sh", "-c", %([ "$DOMA_NAME" = a ] || sleep 3)],
        env: rs_env(home), output: Process::Redirect::Close, error: Process::Redirect::Close)
      sleep 1.second
      process.signal(Signal::INT)
      sleep 300.milliseconds
      process.signal(Signal::INT)
      process.wait
      rs(["list", "-t", "@failed", "--paths"], home)[:out].lines.should eq([b])
    end
  end
end

describe "Git selector probes" do
  it "skips untracked walks for branch and upstream selectors only" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      repo = rs_repo(File.join(home, "repo"))
      rs_git(repo, "branch", "-M", "main")
      Dir.mkdir(File.join(repo, "nested"))
      File.write(File.join(repo, "nested", "new.txt"), "dirty")
      rs(["add", repo, "-t", "x"], home)[:status].success?.should be_true
      [
        { %w[list --branch main --json], "no" },
        { %w[run x -x @behind --dry-run --json -- true], "no" },
        { %w[list --branch main -x @dirty --json], "normal" },
        { %w[status --branch main --json], "all" },
      ].each_with_index do |(args, untracked), i|
        trace = File.join(home, "trace-#{i}")
        output = IO::Memory.new
        env = rs_env(home).merge({"GIT_TRACE2_EVENT" => trace})
        Process.run(FIX_RS_BIN, args, env: env, output: output).success?.should be_true
        expected = args.includes?("@dirty") ? [] of String : [repo]
        JSON.parse(output.to_s).as_a.map(&.["path"].as_s).should eq(expected)
        events = File.read(trace)
        events.should contain("--untracked-files=#{untracked}")
        events.includes?("--no-ahead-behind").should eq(args.first == "list")
      end
    end
  end

  it "uses one status per path across include, exclude and report predicates" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      repo = rs_repo(File.join(home, "repo"))
      rs_git(repo, "branch", "-M", "feature/cart")
      File.write(File.join(repo, "new.txt"), "dirty")
      rs(["add", repo, "-t", "x"], home)[:status].success?.should be_true
      [
        ["list", "-t", "@dirty", "-x", "@behind", "-x", "@ahead", "--json"],
        ["run", "@dirty", "-x", "@behind", "--dry-run", "--json", "--", "true"],
        ["status", "@dirty", "-x", "@behind", "--json"],
      ].each_with_index do |args, i|
        args.insert(1, "--branch=feature/cart")
        trace = File.join(home, "trace-#{i}")
        output = IO::Memory.new
        env = rs_env(home).merge({"GIT_TRACE2_EVENT" => trace})
        Process.run(FIX_RS_BIN, args, env: env, output: output).success?.should be_true
        JSON.parse(output.to_s).as_a.map(&.["path"].as_s).should eq([repo])
        probes = File.read_lines(trace).count do |line|
          event = JSON.parse(line)
          event["event"] == "start" && event["argv"].as_a.any? { |arg| arg == "--porcelain=v2" }
        end
        probes.should eq(1)
      end
    end
  end
end

describe "current branch selection" do
  it "rejects repository overrides that redirect branch probes" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      %w[GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR].each do |key|
        env = rs_env(home).merge({key => home})
        result = Process.run(FIX_RS_BIN, %w[run work --branch main -- true], env: env)
        result.exit_code.should eq(2)
      end
    end
  end

  it "uses the same exact branch across paths, picks, status, previews and execution" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      clean = rs_repo(File.join(home, "clean"))
      dirty = rs_repo(File.join(home, "dirty"))
      other = rs_repo(File.join(home, "other"))
      detached = rs_repo(File.join(home, "detached"))
      gone = File.join(home, "gone").tap { |dir| Dir.mkdir(dir) }
      [clean, dirty].each { |repo| rs_git(repo, "branch", "-M", "main") }
      rs_git(other, "branch", "-M", "main-old")
      rs_git(detached, "checkout", "-q", "--detach")
      File.write(File.join(dirty, "pending"), "draft")
      rs(["add", clean, dirty, other, detached, gone, home, "-t", "work"], home)[:status].success?.should be_true
      Dir.delete(gone)

      rs(%w[list --branch main --paths], home)[:out].lines.should eq([clean, dirty])
      scope = %w[-t work --branch main -x @dirty]
      rs(["list", "--pick", "--first"] + scope, home)[:out].chomp.should eq(clean)
      rs(["list", "--by", "tag", "-0"] + scope, home)[:out].should eq("#{clean}\0")
      [
        ["list", "--json"] + scope,
        ["status", "--json"] + scope,
        ["run", "--dry-run", "--json"] + scope + ["--", "true"],
        ["run", "--parallel", "--json"] + scope + ["--", "true"],
      ].each do |args|
        result = rs(args, home)
        result[:status].success?.should be_true
        JSON.parse(result[:out]).as_a.map(&.["path"].as_s).should eq([clean])
      end

      rs(["add", other, dirty, "-t", "api"], home)[:status].success?.should be_true
      rs(["add", clean, "-t", "web"], home)[:status].success?.should be_true
      combined = ["--branch", "main", "--any-tag", "api,web", "-x", "@dirty"]
      rs(["list", "--paths"] + combined, home)[:out].lines.should eq([clean])
      rs(["run", "--dry-run"] + combined + %w[-- true], home)[:out].lines.should eq([clean])
      result = rs(["status", "--json"] + combined, home)
      JSON.parse(result[:out]).as_a.map(&.["path"].as_s).should eq([clean])

      rs(%w[status --branch Main --json], home)[:out].strip.should eq("[]")
      rs(%w[run work --branch Main -- true], home)[:status].exit_code.should eq(3)
      rs(%w[run --branch main -- true], home)[:status].exit_code.should eq(2)
      rs(%w[run --branch main -t work echo hi], home)[:err].should contain("--branch main -- echo hi")
      rs(%w[list --branch main --branch other], home)[:status].exit_code.should eq(2)
      rs(["status", "--branch", ""], home)[:status].exit_code.should eq(2)
    end
  end
end

describe "selector safeguards" do
  it "never consumes a preview option or an invalid glob as an exclusion" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      rs(["add", home, "-t", "work"], home)[:status].success?.should be_true
      marker = File.join(home, "ran")
      ["--dry-run", "-n", "--help", "--branch=main", "work[0-9]*", "bad tag"].each do |bad|
        args = ["-x", bad, "--json"]
        result = rs(%w[run --any-tag work] + args + ["--", "touch", marker], home)
        File.exists?(marker).should be_false
        result[:status].exit_code.should eq(2)
        rs(%w[pin review -t work] + args, home)[:status].exit_code.should eq(2)
        rs(%w[list -t review --json], home)[:out].strip.should eq("[]")
        rs(%w[list -t work] + args, home)[:status].exit_code.should eq(2)
        rs(%w[status work] + args, home)[:status].exit_code.should eq(2)
      end
      rs(%w[run work --branch --dry-run -- true], home)[:status].exit_code.should eq(2)
      rs(%w[run work --json -- echo -x --dry-run], home)[:out].should contain("-x --dry-run")
    end
  end

  it "keeps a queued command from running on a different branch" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      a = rs_repo(File.join(home, "a"))
      b = rs_repo(File.join(home, "b"))
      [a, b].each { |dir| rs_git(dir, "branch", "-M", "main") }
      rs(["add", a, b, "-t", "work"], home)[:status].success?.should be_true
      scope = %w[run work --branch main]
      rs(scope + %w[--dry-run -- true], home)[:err].should contain("branch 'main'")
      cmd = %q(if [ "$DOMA_NAME" = a ]; then git -C ../b checkout -q -B other; else touch ran; fi)
      [([] of String), %w[--parallel --jobs 1]].each do |flags|
        result = rs(scope + flags + ["--json", "--", "sh", "-c", cmd], home)
        File.exists?(File.join(b, "ran")).should be_false
        result[:status].exit_code.should eq(1)
        rows = JSON.parse(result[:out]).as_a
        rows.map(&.["exit_code"].as_i).should eq([0, 126])
        rows.last["stderr"].as_s.should contain("branch")
        rs(%w[list -t @failed --paths], home)[:out].lines.should eq([b])
        rs_git(b, "checkout", "-q", "main")
      end
    end
  end

  it "distinguishes a branch named (detached) from a detached HEAD" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      named = rs_repo(File.join(home, "named"))
      detached = rs_repo(File.join(home, "detached"))
      rs_git(named, "branch", "-M", "(detached)")
      rs_git(detached, "checkout", "-q", "--detach")
      rs(["add", named, detached, "-t", "work"], home)[:status].success?.should be_true
      [%w[list -t work], %w[status work], %w[run work]].each do |cmd|
        args = cmd + ["--branch", "(detached)", "--json"]
        args.concat(%w[-- true]) if cmd.first == "run"
        rows = JSON.parse(rs(args, home)[:out]).as_a
        rows.map(&.["path"].as_s).should eq([named])
      end
    end
  end

  it "leaves a pre-created empty database untouched during run and pin previews" do
    pending! "binary not built" unless File.exists?(FIX_RS_BIN)
    with_rs_home do |home|
      db = File.join(home, "doma.db")
      File.write(db, "")
      rs(%w[pin temp -t work --dry-run], home)[:status].exit_code.should eq(3)
      rs(%w[run --any-tag work --dry-run -- true], home)[:status].exit_code.should eq(3)
      File.size(db).should eq(0)
    end
  end
end
