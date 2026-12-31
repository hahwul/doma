require "option_parser"
require "json"
require "colorize"
require "../../db/database"
require "../../services/run_capture"
require "../../tui/text"
require "../../utils/errors"
require "../../utils/logger"
require "../../utils/parallel"
require "../../utils/suggester"
require "../../utils/tag_glob"
require "./sweep_args"

module Doma::CLI
  # Runs a shell command in every directory matching the given tag.
  #
  #   doma run <tag> -- <cmd> [args...]
  class RunCommand
    # One directory's outcome. Under `--json` the child's streams are
    # captured separately so every byte can be attributed to the
    # directory that produced it; in streaming mode the child writes
    # straight through to the terminal and both fields stay empty.
    private record RunResult,
      exit_code : Int32,
      stdout : String | RunCapture,
      stderr : String | RunCapture

    # Exit code of a directory the sweep never started because of Ctrl-C.
    # Internal only: never announced, never a JSON row.
    private NOT_RUN = -1

    @interrupted = false
    @branch : String?
    # Target paths that haven't passed yet — what becomes @failed. Kept on
    # the instance so even a forced second Ctrl-C can record it.
    @not_passed = Set(String).new

    def run(args : Array(String))
      # The runtime ignores SIGPIPE, and an ignored signal survives exec:
      # every child would see it ignored, so `cat big | head -1` inside a
      # sweep prints "Broken pipe". Restore the default. doma's own write
      # to a closed stdout then dies by SIGPIPE, the same 141 the runner
      # reports for EPIPE.
      Signal::PIPE.reset
      stop_on_fail = false
      parallel = false
      no_header = false
      dry_run = false
      json_mode = false
      jobs : Int32? = nil
      flag_tags = [] of String
      @branch = nil
      any_tags = Set(String).new
      excludes = [] of String
      positional_tags = [] of String
      cmd_args = [] of String

      parser = OptionParser.new do |p|
        p.banner = "Usage: doma run (<tag> | -t TAG | --any-tag TAGS)... [-x TAG]... [--branch NAME] [--fail-fast] [--parallel [--jobs N]] [--no-header] [--dry-run] [--json] -- <cmd> [args...]"
        p.on("-t TAG", "--tag=TAG", "Tag selector (repeatable or comma-separated; AND with the positional tag)") do |t|
          flag_tags.concat(Doma::Validator.split_tag_flag!(t))
        end
        SweepArgs.any_tag_option(p, any_tags)
        p.on("--branch NAME", "Only Git worktrees currently on this exact branch") do |name|
          @branch = SweepArgs.branch!(name, @branch)
        end
        p.on("-x TAG", "--exclude=TAG", "Skip directories carrying TAG (repeatable or comma-separated, glob ok)") do |t|
          excludes.concat(SweepArgs.exclusions!(t))
        end
        p.on("--fail-fast", "Stop on first failure") { stop_on_fail = true }
        p.on("--parallel", "Run commands in parallel (best-effort, output interleaves)") { parallel = true }
        p.on("--jobs N", "Max concurrent invocations under --parallel (default: CPU count)") do |n|
          jobs = SweepArgs.jobs!(n)
        end
        p.on("--no-header", "Suppress per-directory ▶/✓ markers (failures still surface as ✗)") { no_header = true }
        p.on("-n", "--dry-run", "Print the target directories and command without running anything") { dry_run = true }
        p.on("--json", "Capture per-directory output as JSON (one row per directory)") { json_mode = true }
        p.on("-h", "--help", "Show help") do
          puts p
          STDOUT.puts ""
          STDOUT.puts "Runs <cmd> in every directory tagged with <tag>. Pass one"
          STDOUT.puts "tag positionally (`run work -- cmd`) and AND more with -t"
          STDOUT.puts "(`run work -t api -- cmd`); -x drops directories carrying"
          STDOUT.puts "a tag (`run work -x archived -- cmd`). Use --any-tag api,web"
          STDOUT.puts "for either literal tag. Globs work on positional tags, -t and -x."
          STDOUT.puts ""
          STDOUT.puts "--json captures each child's stdout/stderr instead of"
          STDOUT.puts "streaming them, and emits one row per directory:"
          STDOUT.puts "  [{\"path\":…,\"exit_code\":0,\"stdout\":…,\"stderr\":…,\"dry_run\":false}]"
          STDOUT.puts "Rows keep the input directory order even under --parallel,"
          STDOUT.puts "which is the only way to tell whose output is whose."
          exit 0
        end
        p.unknown_args do |before, after|
          positional_tags.concat(before)
          cmd_args.concat(after)
        end
      end
      # Capture before parse: a bare `--` is consumed by the parser, so
      # we can't tell afterwards whether the user supplied a separator.
      had_separator = args.includes?("--")
      # Also before parse (it consumes args): was a bare word typed before
      # the first -t? It's the tag in `run work -t api cmd`, but part of
      # the command in `run -t api cmd`.
      tag_first = positional_before_tag_flag?(args)
      parser.parse(args)
      branch = @branch
      if jobs && !parallel
        raise Doma::ValidationError.new("--jobs requires --parallel")
      end
      # Global -q already implies --no-header — both want a quieter run.
      # So does --json: the rows carry every exit code, so a parallel ✓/✗
      # stream on stderr would just be a second, less precise report of
      # what stdout already says.
      no_header ||= Doma::Logger.quiet? || json_mode

      # Check the missing-command case first: if the user typed
      # `run -t shared echo hi` (no separator), `echo`/`hi` land in
      # positional_tags and would trip the "both forms" rule below
      # with a misleading message. Surfacing the real mistake (no `--`)
      # is what the user actually needs.
      if cmd_args.empty?
        # If they did write `--` but nothing followed, the original
        # message is exactly right. Otherwise they never used a separator
        # at all — don't tell them to look "after '--'" for one that isn't
        # there; teach the syntax and reconstruct their likely intent.
        raise Doma::ValidationError.new("command is required after '--'") if had_separator
        raise Doma::ValidationError.new(
          "no command to run — commands go after a '--' separator",
          hint: missing_separator_hint(tag_first, flag_tags, excludes, any_tags, positional_tags, branch)
        )
      end

      tags = SweepArgs.tags!("run", flag_tags, positional_tags)
      # Exclusions alone would sweep everything else — too broad to fire
      # by accident, so an include tag stays mandatory.
      raise Doma::ValidationError.new("tag is required") if tags.empty? && any_tags.empty?

      targets = Doma::Database.open(preview: dry_run) do |db|
        # A preview needs paths and the exact count, but no environment
        # variables. A single glob also has a path projection.
        if dry_run && !branch && tags.none?(&.starts_with?('@')) && excludes.none?(&.starts_with?('@'))
          (tags + excludes).each { |pattern| Doma::TagGlob.validate!(pattern) }
          return preview_json(db, tags, excludes, any_tags) if json_mode
          paths = [] of String
          quiet = Doma::Logger.quiet?
          matched = false
          each_preview_path(db, tags, excludes, any_tags) do |path|
            matched = true
            quiet ? puts(path) : paths << path
          end
          no_targets!(db, tags, excludes, any_tags) unless matched
          return if quiet
          return preview(paths, tags, excludes, any_tags, cmd_args, json_mode)
        end
        matches = SweepArgs.select(db, tags, excludes, Doma::Database::SortBy::Path, jobs, branch: branch, any_tags: any_tags)
        if matches.empty? && branch
          raise Doma::NotFoundError.new("no matching directories on branch '#{branch}'", hint: SweepArgs.miss_hint(tags, db))
        end
        no_targets!(db, tags, excludes, any_tags) if matches.empty?
        matches
      end
      return preview(targets, tags, excludes, any_tags, cmd_args, json_mode) if dry_run

      cmd = cmd_args.first
      cmd_rest = cmd_args[1..]
      color = Doma::Logger.color_enabled?(STDERR) # every `color`-gated line goes to stderr

      # Ctrl-C reaches the children on its own (same process group). doma
      # stays up just long enough to stop starting new ones, print the
      # tally, and leave the rest in @failed for `doma run @failed` to
      # resume — even when the child handles the signal itself and lives
      # on: a Ctrl-C always ends the sweep. A second one quits outright.
      @not_passed = Set(String).new(targets.size)
      targets.each { |target| @not_passed << target.path }
      # Not `Process.on_terminate`: that also catches TERM and HUP, which
      # should keep killing doma outright.
      # ameba:disable Lint/SignalTrap
      Signal::INT.trap do
        if @interrupted
          Doma::LastRun.save(@not_passed)
          die_interrupted
        end
        @interrupted = true
      end

      # Hoisted above the mode split so the JSON path warns too — the
      # flag is just as inert there.
      Doma::Logger.warn "--fail-fast is ignored in --parallel mode" if parallel && stop_on_fail

      if json_mode
        failures = run_json(targets, cmd, cmd_rest, parallel, jobs, stop_on_fail)
        die_interrupted if @interrupted
        exit(failures == 0 ? 0 : 1)
      end

      # Each ✗ lands mid-stream; the tally re-lists them at the end so a
      # long sweep's failures don't scroll away.
      failed = [] of {String, Int32}
      visited = 0

      if parallel
        # Bounded fan-out (see Doma::Parallel): without a cap, one fiber
        # per directory is fine for a `pwd` sweep but a foot-gun for
        # `git fetch` / `npm install` — 200 simultaneous network jobs
        # would saturate the user's box. Process.run yields while each
        # child runs, so the capped pool still overlaps real subprocess
        # time. `each_completed` streams a ✓/✗ marker the moment each
        # directory returns and yields on this fiber, so the `failures`
        # tally needs no cross-fiber synchronization.
        # Copy the closured `jobs` into a plain local so Crystal can
        # narrow Int32? → Int32 (a captured var can't be narrowed in place).
        j = jobs
        requested_jobs = j || Doma::Parallel.default_jobs
        Doma::Parallel.each_completed(
          targets, requested_jobs,
          ->(entry : Entry) { run_one(cmd, cmd_rest, entry, attach_stdin: false).exit_code }
        ) do |entry, code|
          next if code == NOT_RUN
          announce(entry.path, code, color, no_header)
          visited += 1
          code == 0 ? @not_passed.delete(entry.path) : (failed << {entry.path, code})
        end
      else
        targets.each do |entry|
          break if @interrupted
          unless no_header
            header = "▶ #{Doma::TUI::Text.sanitize(entry.path)}"
            STDERR.puts(color ? header.colorize(:cyan).bold.to_s : header)
          end
          code = run_one(cmd, cmd_rest, entry, attach_stdin: true).exit_code
          # Ctrl-C landed between the header and the spawn: it never ran.
          break if code == NOT_RUN
          announce(entry.path, code, color, no_header)
          visited += 1
          @not_passed.delete(entry.path) if code == 0
          unless code == 0
            failed << {entry.path, code}
            break if stop_on_fail
          end
        end
      end

      # What `--fail-fast` or Ctrl-C never reached hasn't passed either, so
      # a retry of @failed covers it too.
      Doma::LastRun.save(@not_passed)
      # --no-header keeps it only when something failed or was cut short;
      # -q drops it.
      if targets.size > 1 && !Doma::Logger.quiet? && (!no_header || !failed.empty? || @interrupted)
        summarize(targets.size, visited, failed, color)
      end
      if @interrupted
        Doma::Logger.warn "interrupted — what didn't pass is in @failed (`doma run @failed -- …` resumes)"
        die_interrupted
      end
      exit(failed.empty? ? 0 : 1)
    end

    private def no_targets!(db : Doma::Database, tags : Array(String), excludes : Array(String), any_tags : Set(String)) : NoReturn
      raise Doma::NotFoundError.new(
        "no directories tagged #{SweepArgs.phrase(tags, excludes, any_tags)}",
        hint: SweepArgs.miss_hint(tags, db)
      )
    end

    private def each_preview_path(db : Doma::Database, tags : Array(String), excludes : Array(String), any_tags : Set(String), &)
      if SweepArgs.project_paths?(tags, excludes, any_tags)
        db.each_path(tags, excludes, Doma::Database::SortBy::Path, false, any_tags: any_tags) { |path| yield path }
      else
        db.each_directory(tags, any_tags: any_tags) do |entry|
          yield entry.path if Doma::TagGlob.satisfy?(entry.tags, tags, excludes, any_tags)
        end
      end
    end

    # Delay the opening bracket until a match exists. A miss must still
    # leave stdout empty and report the normal selector error.
    private def preview_json(db : Doma::Database, tags : Array(String), excludes : Array(String), any_tags : Set(String))
      JSON.build(STDOUT) do |json|
        started = false
        each_preview_path(db, tags, excludes, any_tags) do |path|
          json.start_array unless started
          started = true
          {path: path, dry_run: true}.to_json(json)
        end
        no_targets!(db, tags, excludes, any_tags) unless started
        json.end_array
      end
      puts
    end

    private def preview(paths : Array(String) | Array(Entry), tags : Array(String), excludes : Array(String), any_tags : Set(String), cmd_args : Array(String), json_mode : Bool)
      if json_mode
        # Preview rows carry no exit code — nothing ran. `dry_run` is
        # always present (in both modes) so a consumer can tell a
        # preview from a result without inspecting which keys exist.
        JSON.build(STDOUT) do |json|
          json.array { paths.each { |path| {path: path.is_a?(String) ? path : path.path, dry_run: true}.to_json(json) } }
        end
        puts
        return
      end
      # Summary on STDERR so STDOUT stays pure paths (pipeable like
      # `list --paths`); mirrors where `run` prints its ▶/✓ chrome.
      # Suppressed under -q, which asks for just the machine-readable set.
      unless Doma::Logger.quiet?
        noun = paths.size == 1 ? "directory" : "directories"
        scope = SweepArgs.phrase(tags, excludes, any_tags)
        if branch = @branch
          scope += " on branch '#{branch}'"
        end
        STDERR.puts Doma::TUI::Text.sanitize("[dry-run] would run `#{Process.quote(cmd_args)}` in #{paths.size} #{noun} tagged #{scope}")
      end
      paths.each { |path| puts(path.is_a?(String) ? path : path.path) }
    end

    # End the way an interrupted program should: by the signal itself, so a
    # shell loop around `doma run` stops too instead of moving on to its
    # next iteration (a plain `exit 130` reads as "handled it, carry on").
    # Dying by signal skips the usual exit flush, hence the explicit one.
    private def die_interrupted : NoReturn
      STDOUT.flush
      STDERR.flush
      Signal::INT.reset
      Process.signal(Signal::INT, Process.pid)
      exit 130
    end

    # `3 ok · 1 failed · 2 skipped`, then each failure again. Skipped is
    # what `--fail-fast` or Ctrl-C never reached.
    private def summarize(total : Int32, ran : Int32, failed : Array({String, Int32}), color : Bool)
      parts = ["#{ran - failed.size} ok"]
      parts << "#{failed.size} failed" unless failed.empty?
      parts << "#{total - ran} skipped" if ran < total
      STDERR.puts
      STDERR.puts parts.join(" · ")
      failed.each do |path, code|
        msg = "  ✗ #{Doma::TUI::Text.sanitize(path)} (exit #{code})"
        STDERR.puts(color ? msg.colorize(:red).to_s : msg)
      end
    end

    # True when a positional comes before the first -t/--tag or --any-tag.
    # Skips option values so `run -t git git pull` (value == command) and
    # `run --jobs 4 t -t t2 cmd` (value looks positional) read right.
    private def positional_before_tag_flag?(args : Array(String)) : Bool
      skip = false
      args.each do |a|
        break if a == "--"
        if skip
          skip = false
          next
        end
        case a
        when "-t", "--tag", "--any-tag"              then return false
        when "-x", "--exclude", "--jobs", "--branch" then skip = true
        else
          return false if a.starts_with?("-t") || a.starts_with?("--tag=") || a.starts_with?("--any-tag=")
          return true unless a.starts_with?('-')
        end
      end
      false
    end

    # Builds a "did you mean" line for the no-`--` mistake by
    # reconstructing the user's likely intent. The first positional is the
    # tag when it precedes the first positive selector (`run work -t
    # api cmd`); otherwise every positional is the command (`run -t api
    # cmd`). Every filter is carried over so the suggestion never
    # widens the target set. Falls back to the generic form when there
    # isn't enough to reconstruct.
    private def missing_separator_hint(tag_first : Bool, flag_tags : Array(String), excludes : Array(String), any_tags : Set(String), positional_tags : Array(String), branch : String?) : String
      tag = nil
      cmd = positional_tags
      if positional_tags.size >= 2 && tag_first
        tag = positional_tags.first
        cmd = positional_tags[1..]
      end
      return "usage: doma run <tag> -- <cmd>" if cmd.empty? || (tag.nil? && flag_tags.empty? && any_tags.empty?)
      parts = tag ? [tag] : [] of String
      flag_tags.each { |t| parts << "-t" << t }
      parts << "--any-tag" << any_tags.join(',') unless any_tags.empty?
      excludes.each { |t| parts << "-x" << t }
      parts << "--branch" << branch if branch
      "did you mean: doma run #{Process.quote(parts)} -- #{Process.quote(cmd)}"
    end

    # `--json` sweep: capture each directory's streams and emit one row
    # per directory in INPUT order, so a consumer can attribute every
    # byte to the directory that produced it. That attribution is the
    # whole point of the mode — the streaming path merges N children onto
    # one terminal, and under `--parallel` there is no way left to tell
    # whose line is whose.
    private def run_json(targets : Array(Entry), cmd : String, cmd_rest : Array(String), parallel : Bool, jobs : Int32?, stop_on_fail : Bool) : Int32
      spool = RunSpool.new
      results = if parallel
                  # Workers write independent slots in input order.
                  j = jobs || Doma::Parallel.default_jobs
                  slots = Array(RunResult).new(targets.size, RunResult.new(NOT_RUN, "", ""))
                  Doma::Parallel.each_index(targets.size, j) do |i|
                    entry = targets[i]
                    slots[i] = run_one(cmd, cmd_rest, entry, attach_stdin: false, spool: spool).tap do |r|
                      # Pruned the moment it passes, so a forced second
                      # Ctrl-C mid-sweep doesn't record it in @failed.
                      @not_passed.delete(entry.path) if r.exit_code == 0
                    end
                  end
                  slots
                else
                  collected = Array(RunResult).new(stop_on_fail ? 0 : targets.size)
                  targets.each do |entry|
                    break if @interrupted
                    # stdin stays closed even sequentially: a captured run
                    # is consumed by a machine, so letting a child inherit
                    # the terminal would let it block on input nobody is
                    # watching for.
                    result = run_one(cmd, cmd_rest, entry, attach_stdin: false, spool: spool)
                    break if result.exit_code == NOT_RUN
                    collected << result
                    @not_passed.delete(entry.path) if result.exit_code == 0
                    break if stop_on_fail && result.exit_code != 0
                  end
                  collected
                end

      # A closed consumer can terminate us on the very first write.
      Doma::LastRun.save(@not_passed)

      # `--fail-fast` truncates `results` to a prefix of `targets`, so
      # zipping by index stays correct — the array just ends early, and
      # the missing directories are the ones that never ran.
      failures = 0
      JSON.build(STDOUT) do |json|
        json.array do
          results.each_with_index do |result, i|
            failures += 1 unless result.exit_code.zero?
            next if result.exit_code == NOT_RUN
            {path: targets[i].path, exit_code: result.exit_code, stdout: result.stdout,
             stderr: result.stderr, dry_run: false}.to_json(json)
          end
        end
      end
      puts
      failures
    ensure
      spool.try &.close
    end

    # Runs a single instance, translating spawn/exec failures (missing
    # binary, unreadable chdir, etc.) into a sentinel exit code so the
    # parallel reaper never blocks waiting for a fiber that crashed.
    #
    # A spool is supplied only for JSON sweeps.
    private def run_one(cmd : String, args : Array(String), entry : Entry, *, attach_stdin : Bool, spool : RunSpool? = nil) : RunResult
      path = entry.path
      return RunResult.new(NOT_RUN, "", "") if @interrupted
      # A missing `chdir:` target and a missing *command* both surface as
      # File::NotFoundError, and the runtime's message names the command
      # ("Error executing process: 'true': No such file or directory") —
      # so a deleted tagged directory looks like the user mistyped a
      # binary that plainly exists. Check the directory first and say what
      # actually went wrong, pointing at the cleanup command for dead paths.
      unless Dir.exists?(path)
        return fail_result(path, "directory no longer exists (run `doma prune --gone` to drop dead paths)", 127, !spool.nil?)
      end
      # Same confusion for a dir that exists but can't be entered: the
      # chdir's EACCES would read as the command lacking permission.
      unless File::Info.executable?(path)
        return fail_result(path, "cannot enter directory: permission denied", 126, !spool.nil?)
      end
      # Earlier jobs can switch a queued worktree to another branch.
      # Recheck just before launch, even with parallel workers.
      if branch = @branch
        unless Doma::GitStatus.on_branch?(path, branch)
          return fail_result(path, "could not confirm branch '#{branch}' before execution", 126, !spool.nil?)
        end
        return RunResult.new(NOT_RUN, "", "") if @interrupted
      end
      input = attach_stdin ? STDIN : Process::Redirect::Close
      # Lets the child see which entry it runs for without `{path}`
      # templating or `sh -c` quoting.
      env = {
        "DOMA_PATH" => path,
        "DOMA_NAME" => entry.basename,
        "DOMA_ID"   => entry.short_id,
        "DOMA_TAGS" => entry.tags.join(","),
      }
      unless spool
        status = Process.run(cmd, args: args, chdir: path, env: env, output: STDOUT, error: STDERR, input: input)
        return RunResult.new(exit_code_of(status), "", "")
      end
      out_io = RunCapture.new(spool)
      err_io = RunCapture.new(spool)
      status = Process.run(cmd, args: args, chdir: path, env: env, output: out_io, error: err_io, input: input)
      begin
        RunResult.new(exit_code_of(status), out_io.finish, err_io.finish)
      rescue ex : IO::Error
        fail_result(path, "cannot capture output: #{ex.message}", 126, true)
      end
    rescue ex : File::NotFoundError
      fail_result(entry.path, ex.message || "command not found", 127, !spool.nil?)
    rescue ex
      # Catch-all, not just the expected spawn failures: under
      # --parallel an unrescued exception kills the worker fiber and the
      # reaper's `results.receive` then blocks forever. A weird failure
      # must degrade to a failed directory, never a hang.
      fail_result(entry.path, ex.message || ex.class.name, 126, !spool.nil?)
    end

    # `Process::Status#exit_code` raises for a signal-killed child; report
    # the shell's 128+N instead so the failure (and captured output)
    # survives rather than turning into a fake 126.
    private def exit_code_of(status : Process::Status) : Int32
      status.exit_code? || 128 + (status.exit_signal?.try(&.value) || 0)
    end

    # A failure with no child streams to report — doma itself is the one
    # explaining what went wrong. In capture mode the reason becomes the
    # row's `stderr` so the JSON consumer learns why the directory
    # failed; otherwise it goes to the terminal in the same ✗ form
    # `announce` uses.
    private def fail_result(path : String, reason : String, code : Int32, capture : Bool) : RunResult
      return RunResult.new(code, "", reason) if capture
      STDERR.puts "✗ #{Doma::TUI::Text.sanitize(path)}: #{Doma::TUI::Text.sanitize(reason)}"
      RunResult.new(code, "", "")
    end

    private def announce(path : String, code : Int32, color : Bool, no_header : Bool)
      if code == 0
        # In --no-header mode, success is silent so single-line commands
        # like `pwd` aren't drowned out by 2:1 chrome. Failures still
        # surface so a partial sweep can't slip past the user.
        return if no_header
        msg = "✓ #{Doma::TUI::Text.sanitize(path)} (exit 0)"
        STDERR.puts(color ? msg.colorize(:green).to_s : msg)
      else
        msg = "✗ #{Doma::TUI::Text.sanitize(path)} (exit #{code})"
        STDERR.puts(color ? msg.colorize(:red).to_s : msg)
      end
    end
  end
end
