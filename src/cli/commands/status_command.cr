require "option_parser"
require "json"
require "colorize"
require "../../db/database"
require "../../services/git_status"
require "../../tui/text"
require "../../utils/errors"
require "../../utils/logger"
require "../../utils/parallel"
require "../../utils/suggester"
require "../../utils/time_formatter"
require "./sweep_args"

module Doma::CLI
  # Git status across a set of tagged directories — the read-only twin of
  # `run`. Where `run` executes a command in every tagged repo, `status`
  # reports each repo's working-tree state (branch, ahead/behind, dirty
  # count) in one glance.
  #
  #   doma status                 → every tracked directory
  #   doma status work            → directories tagged `work`
  #   doma status 'work/*'        → glob over tags (shell semantics)
  #   doma status -t work --dirty → only repos with uncommitted changes
  class StatusCommand
    # One directory's resolved state. `exists` is tracked separately from
    # the git Status so a gone path (✗ gone) reads differently from a
    # live non-repo directory (✗ not a git repo).
    private record RepoState,
      entry : Doma::Entry,
      exists : Bool,
      status : Doma::GitStatus::Status,
      committed_at : Int64? = nil

    def run(args : Array(String))
      json_mode = false
      dirty_only = false
      jobs : Int32? = nil
      flag_tags = [] of String
      branch : String? = nil
      any_tags = Set(String).new
      excludes = [] of String
      positional = [] of String

      parser = OptionParser.new do |p|
        p.banner = "Usage: doma status [<tag> | -t TAG]... [--any-tag TAGS] [-x TAG]... [--branch NAME] [--dirty] [--jobs N] [--json]"
        p.on("-t TAG", "--tag=TAG", "Tag selector (repeatable or comma-separated; AND with the positional tag)") do |t|
          flag_tags.concat(Doma::Validator.split_tag_flag!(t))
        end
        SweepArgs.any_tag_option(p, any_tags)
        p.on("--branch NAME", "Only Git worktrees currently on this exact branch") do |name|
          branch = SweepArgs.branch!(name, branch)
        end
        p.on("-x TAG", "--exclude=TAG", "Skip directories carrying TAG (repeatable or comma-separated, glob ok)") do |t|
          excludes.concat(SweepArgs.exclusions!(t))
        end
        p.on("--dirty", "Only show repos with uncommitted changes") { dirty_only = true }
        p.on("--jobs N", "Max concurrent git probes (default: CPU count)") do |n|
          jobs = SweepArgs.jobs!(n)
        end
        p.on("--json", "Output as JSON") { json_mode = true }
        p.on("-h", "--help", "Show help") do
          puts p
          STDOUT.puts ""
          STDOUT.puts "Probes each directory with `git status` and reports branch,"
          STDOUT.puts "ahead/behind vs upstream, a dirty-file count, stashes, and the"
          STDOUT.puts "age of the last commit. With no tag, every tracked directory is"
          STDOUT.puts "scanned. Non-git and missing paths are shown too (use --dirty to"
          STDOUT.puts "hide everything that's clean)."
          exit 0
        end
        p.unknown_args do |before, after|
          positional.concat(before)
          positional.concat(after)
        end
      end
      parser.parse(args)

      tags = SweepArgs.tags!("status", flag_tags, positional)
      # `@dirty` / `@ahead` / `@behind` filter from the probe this command
      # runs anyway instead of probing every repo twice; `--dirty` is `@dirty`.
      probe_sets, tags = tags.partition { |t| SweepArgs::STATUS_SETS.has_key?(t) }
      probe_excludes, other_excludes = excludes.partition { |t| SweepArgs::STATUS_SETS.has_key?(t) }
      probe_sets << "@dirty" if dirty_only && !probe_sets.includes?("@dirty")
      has_include = !tags.empty? || !any_tags.empty?
      filtered = has_include || !excludes.empty?

      # Fail fast and clearly if git isn't installed — otherwise every
      # directory would probe to "not a git repo" and the user would
      # chase a phantom problem.
      unless Doma::GitStatus.available?
        raise Doma::Error.new(
          "git executable not found on PATH",
          hint: "`doma status` shells out to git; install it or put it on your PATH"
        )
      end

      entries = Doma::Database.open do |db|
        SweepArgs.select(db, tags, other_excludes, Doma::Database::SortBy::Path, jobs, any_tags: any_tags)
      end

      states = probe_all(entries, jobs)
      unless probe_excludes.empty?
        states.reject! { |s| probe_excludes.any? { |name| SweepArgs::STATUS_SETS[name].call(s.status) } }
      end
      if states.empty?
        if filtered
          hint = Doma::Database.open { |db| SweepArgs.miss_hint(tags, db) } unless tags.empty?
          raise Doma::NotFoundError.new(
            has_include ? "no directories tagged #{SweepArgs.phrase(tags, excludes, any_tags)}" : "nothing left after excluding #{SweepArgs.excluded(excludes)}",
            hint: hint
          )
        else
          # Keep `--json` parseable, like `list --json` on an empty db.
          json_mode ? puts("[]") : Doma::Logger.info("nothing tracked yet — `doma add <path> -t <tag>` to start")
          return
        end
      end

      # A gone path or non-repo probes as NON_GIT, which is in none of them.
      if branch || !probe_sets.empty?
        states.select! do |s|
          (!branch || s.status.branch == branch) && probe_sets.all? { |name| SweepArgs::STATUS_SETS[name].call(s.status) }
        end
      end
      # Commit age is a second git call, so only for the rows that survived.
      # (`jobs` is captured by the option block, so it needs a local to narrow.)
      j = jobs
      if states.any?(&.status.git)
        Doma::Parallel.map!(states, j || Doma::Parallel.default_jobs) do |s|
          s.status.git ? s.copy_with(committed_at: Doma::GitStatus.last_commit_at(s.entry.path)) : s
        end
      end

      if json_mode
        emit_json(states)
        return
      end

      if states.empty?
        if branch
          Doma::Logger.info "no matching repos on branch '#{branch}'"
          return
        end
        scope = has_include ? " tagged #{SweepArgs.phrase(tags, excludes, any_tags)}" : ""
        Doma::Logger.info probe_sets == ["@dirty"] ? "all repos#{scope} are clean" : "no repos#{scope} in #{probe_sets.join(" + ")}"
        return
      end

      render_text(states)
    end

    # Bounded fan-out over the directory set (see Doma::Parallel). Each
    # probe forks git, and Process.run yields the fiber while the child
    # runs, so the sweep overlaps real subprocess time even on doma's
    # single-threaded runtime — the same reason `run --parallel` is a win.
    # Results come back in input order, so the rendered table stays
    # path-sorted regardless of which probe finishes first.
    private def probe_all(entries : Array(Doma::Entry), jobs : Int32?) : Array(RepoState)
      states = entries.map { |entry| RepoState.new(entry, true, Doma::GitStatus::NON_GIT) }
      Doma::Parallel.map!(states, jobs || Doma::Parallel.default_jobs) do |state|
        inspect_one(state.entry)
      rescue ex : Doma::Error
        # git couldn't be spawned at all: a "not a git repo" row would be
        # a wrong answer, so let the clear error end the sweep.
        raise ex
      rescue
        # Degrade cleanly: one probe blowing up must never abort the sweep.
        # Don't re-stat here: an unstat-able path (EACCES on a parent) is
        # what usually lands us here, and it would raise again. It's not
        # known to be gone, so don't steer toward `prune --gone`.
        state
      end
    end

    private def inspect_one(entry : Doma::Entry) : RepoState
      return RepoState.new(entry, false, Doma::GitStatus::NON_GIT) unless Dir.exists?(entry.path)
      RepoState.new(entry, true, Doma::GitStatus.probe(entry.path))
    end

    # ---------- rendering ----------

    private def render_text(states : Array(RepoState))
      color = Doma::Logger.color_enabled?
      # Display width, not `size`: a CJK/Hangul char takes two columns.
      # Sanitize first so a control byte is neither drawn nor counted.
      width = 0
      shown = states.map do |state|
        text = Doma::TUI::Text.sanitize(state.entry.path)
        columns = Doma::TUI::Text.display_width(text)
        width = Math.max(width, columns)
        {text, columns}
      end

      now = Time.utc.to_unix
      states.each_with_index do |s, i|
        text, columns = shown[i]
        path = color ? text.colorize(:cyan).to_s : text
        # Pad the plain text; colorized strings carry invisible ANSI
        # bytes that would throw the column math off.
        pad = " " * (width - columns)
        STDOUT << path << pad << "  " << status_cell(s, color)
        if s.status.git
          {branch_cell(s, color), ab_cell(s, color), stash_cell(s, color), age_cell(s, color, now)}.each do |cell|
            STDOUT << "  " << cell unless cell.empty?
          end
        end
        STDOUT.puts
      end

      puts ""
      puts summary_line(states, color)
    end

    private def status_cell(s : RepoState, color : Bool) : String
      unless s.exists
        return color ? "✗ gone".colorize(:red).to_s : "✗ gone"
      end
      unless s.status.git
        return color ? "✗ not a git repo".colorize(:dark_gray).to_s : "✗ not a git repo"
      end
      if s.status.clean?
        return color ? "✔ clean".colorize(:green).to_s : "✔ clean"
      end
      label = "● #{s.status.dirty} dirty"
      color ? label.colorize(:yellow).to_s : label
    end

    private def branch_cell(s : RepoState, color : Bool) : String
      return "" unless s.exists && s.status.git
      name = s.status.detached ? "(detached)" : s.status.branch
      return "" unless name
      color ? name.colorize(:magenta).to_s : name
    end

    private def ab_cell(s : RepoState, color : Bool) : String
      return "" unless s.exists && s.status.git
      st = s.status
      out = if st.behind > 0
              st.ahead > 0 ? "↓#{st.behind} ↑#{st.ahead}" : "↓#{st.behind}"
            elsif st.ahead > 0
              "↑#{st.ahead}"
            else
              return ""
            end
      color ? out.colorize(:yellow).to_s : out
    end

    private def stash_cell(s : RepoState, color : Bool) : String
      return "" unless s.status.stash > 0
      label = "≡#{s.status.stash} stashed"
      color ? label.colorize(:blue).to_s : label
    end

    # How long ago HEAD was committed — the "what have I left alone" column.
    private def age_cell(s : RepoState, color : Bool, now : Int64) : String
      s.committed_at.try { |at| Doma::TimeFormatter.relative_past(at, color, now) } || ""
    end

    private def summary_line(states : Array(RepoState), color : Bool) : String
      dirty = ahead = behind = gone = 0
      states.each do |state|
        unless state.exists
          gone += 1
          next
        end
        status = state.status
        next unless status.git
        dirty += 1 unless status.clean?
        ahead += 1 if status.ahead > 0
        behind += 1 if status.behind > 0
      end

      bits = ["#{states.size} repo#{states.size == 1 ? "" : "s"}"]
      bits << "#{dirty} dirty" if dirty > 0
      bits << "#{ahead} ahead" if ahead > 0
      bits << "#{behind} behind" if behind > 0
      bits << "#{gone} gone" if gone > 0
      line = bits.join(" · ")
      color ? line.colorize(:dark_gray).to_s : line
    end

    private def emit_json(states : Array(RepoState))
      JSON.build(STDOUT) do |json|
        json.array do
          states.each do |s|
            json.object do
              json.field "path", s.entry.path
              json.field "short_id", s.entry.short_id
              json.field "tags" do
                json.array { s.entry.tags.each { |t| json.string t } }
              end
              json.field "exists", s.exists
              json.field "git", s.status.git
              if s.exists && s.status.git
                st = s.status
                json.field "branch", st.branch
                json.field "upstream", st.upstream
                json.field "detached", st.detached
                json.field "ahead", st.ahead
                json.field "behind", st.behind
                json.field "modified", st.modified
                json.field "staged", st.staged
                json.field "unstaged", st.unstaged
                json.field "untracked", st.untracked
                json.field "conflicts", st.conflicts
                json.field "dirty", st.dirty
                json.field "clean", st.clean?
                json.field "stash", st.stash
                json.field "last_commit_at", s.committed_at
              end
            end
          end
        end
      end
      puts
    end
  end
end
