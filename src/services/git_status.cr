require "../utils/errors"

module Doma
  # Probes a directory's git working-tree state by spawning
  # `git status --porcelain=v2 --branch` once per directory. A detached
  # marker needs a symbolic-ref check because it is also a valid name.
  #
  # Unlike GitDetector — which parses `.git/config` by hand and never
  # spawns a subprocess, because auto-tagging runs on every `add` and a
  # static binary shouldn't fork git for that — this service deliberately
  # shells out. `status` is an explicit, on-demand command; calling the
  # user's own `git` at runtime is not a linked dependency, so the single
  # static binary stays dependency-free. Callers should confirm git is on
  # PATH once up front (see `.available?`) so a missing binary surfaces as
  # one clear error instead of N "not a git repo" rows.
  #
  # A non-repo, an unreadable tree, or a vanished git binary all come back
  # as a Status with `git == false`. Only a failure to spawn git at all
  # (e.g. out of file descriptors) raises, as a Doma::Error.
  module GitStatus
    extend self

    record Status,
      git : Bool,
      branch : String?,
      upstream : String?,
      detached : Bool,
      ahead : Int32,
      behind : Int32,
      # `modified` counts tracked files with any change (one per path);
      # `staged`/`unstaged` are overlapping subsets of it (a file can be
      # both), so they're for detail, not for summing.
      modified : Int32,
      staged : Int32,
      unstaged : Int32,
      untracked : Int32,
      conflicts : Int32,
      stash : Int32 = 0 do
      # Distinct changed paths in the working tree. modified/untracked/
      # conflicts each count one line (= one path) and never overlap, so
      # the sum is a true file count — unlike staged+unstaged, which can
      # double-count a partially-staged file.
      def dirty : Int32
        modified + untracked + conflicts
      end

      def clean? : Bool
        git && dirty == 0
      end
    end

    NON_GIT = Status.new(false, nil, nil, false, 0, 0, 0, 0, 0, 0, 0)

    # Whether `git` is callable. Checked once by the command before the
    # parallel sweep so "git not installed" is reported as a single
    # actionable error rather than every directory reading as a non-repo.
    def available? : Bool
      !Process.find_executable("git").nil?
    end

    private STATUS_ARGS = %w[status --porcelain=v2 --branch --show-stash --untracked-files=all]

    def probe(path : String) : Status
      # git exits non-zero (128) outside a work tree; 0 for both clean
      # and dirty repos. So success cleanly separates repo from non-repo.
      # The dirty count is per file and must hold even if the user's git
      # config hides untracked files or collapses them into directories.
      read_status(path, STATUS_ARGS)
    end

    # Branch and upstream selectors never inspect dirty counts. Keep
    # using status so bare repos are rejected and unborn branches work.
    # Only @dirty needs to enumerate untracked files and submodules.
    def probe_selector(path : String, *, dirty : Bool, divergence : Bool = true) : Status
      args = if divergence
               dirty ? DIRTY_ARGS : BRANCH_ARGS
             else
               dirty ? LOCAL_DIRTY_ARGS : LOCAL_BRANCH_ARGS
             end
      read_status(path, args)
    end

    private DIRTY_ARGS  = %w[status --porcelain=v2 --branch --untracked-files=normal]
    private BRANCH_ARGS = %w[status --porcelain=v2 --branch --untracked-files=no --ignore-submodules=all]

    private LOCAL_DIRTY_ARGS  = DIRTY_ARGS + ["--no-ahead-behind"]
    private LOCAL_BRANCH_ARGS = BRANCH_ARGS + ["--no-ahead-behind"]

    private def read_status(path : String, args : Array(String)) : Status
      status = read_git(path, args) { |io| parse(io) } || NON_GIT
      # Porcelain uses the same text for detached HEAD and a real
      # branch named "(detached)". Only that case needs a second look.
      if status.detached && on_branch?(path, "(detached)")
        return status.copy_with(branch: "(detached)", detached: false)
      end
      status
    end

    # Compare the full ref so a same-named tag cannot affect the answer.
    def on_branch?(path : String, name : String) : Bool
      ref = read_git(path, ["symbolic-ref", "--quiet", "HEAD"]) { |io| io.gets_to_end.chomp }
      ref == "refs/heads/#{name}"
    end

    # stdout of `git -C path <args>`, or nil when git exits non-zero or
    # vanished from PATH mid-sweep — degrade rather than crash a parallel
    # worker. Any other spawn failure (EMFILE under a big `--jobs`) raises
    # a Doma::Error: reading it as "not a git repo" would be a confident
    # wrong answer, and would silently drop repos from @dirty & co.
    #
    # `--no-optional-locks`: a status probe must not take index.lock and
    # rewrite the index under the user's own concurrent git commands.
    # Clear the monitor configuration. Older Git treats even "false" as
    # a hook path, so the override must be empty.
    private def read_git(path : String, args : Array(String), &)
      result = Process.run(
        "git",
        args: ["--no-optional-locks", "-c", "core.fsmonitor=", "-C", path].concat(args),
        output: Process::Redirect::Pipe,
        error: Process::Redirect::Close,
        input: Process::Redirect::Close,
      ) { |process| yield process.output }
      # The block drains stdout before Process.run waits for the child.
      # Discard even valid-looking partial output on a non-zero exit.
      result if $?.success?
    rescue File::NotFoundError
      nil
    rescue ex : IO::Error
      raise Doma::Error.new(
        "could not run git in #{path}: #{ex.message}",
        hint: "lower --jobs, or raise the open-file limit (`ulimit -n`)"
      )
    end

    # Epoch seconds of HEAD's commit; nil without one (unborn branch,
    # non-repo). Only `status` requests this extra Git call.
    def last_commit_at(path : String) : Int64?
      read_git(path, ["log", "-1", "--no-show-signature", "--format=%ct"]) { |io| io.gets_to_end.strip.to_i64? }
    end

    # Commits on HEAD since the nearest reachable tag — the `@unreleased`
    # probe. nil when there's no tag to measure from (or no repo, no git):
    # "never tagged" isn't "has unreleased work".
    def commits_since_tag(path : String) : Int32?
      read_git(path, ["describe", "--tags", "--long"]) { |io| parse_describe(io.gets_to_end) }
    end

    # `git describe --long` prints `<tag>-<commits>-g<sha>`; the tag itself
    # may contain dashes (`release-1.0-3-gabc1234`), so anchor on the tail.
    def parse_describe(output : String) : Int32?
      output.strip.match(/-(\d+)-g[0-9a-f]+\z/).try(&.[1].to_i?)
    end

    # Pure parser over `--porcelain=v2 --branch` output. Split out from
    # the spawn so the parsing logic is unit-testable without a real repo.
    #
    # Header lines (one field each):
    #   # branch.head  <name>       — "(detached)" when no branch
    #   # branch.upstream <name>    — absent when no upstream is set
    #   # branch.ab  +<ahead> -<behind>
    #   # stash <N>                 — only with stashes (and git ≥ 2.35)
    # Entry lines:
    #   1 <XY> ...  ordinary change   — X=staged col, Y=unstaged col, '.'=clean
    #   2 <XY> ...  renamed/copied    — same XY semantics
    #   u  ...      unmerged (conflict)
    #   ?  ...      untracked
    #   !  ...      ignored (never emitted without --ignored; skipped anyway)
    def parse(output : String | IO) : Status
      branch : String? = nil
      upstream : String? = nil
      detached = false
      ahead = 0
      behind = 0
      modified = 0
      staged = 0
      unstaged = 0
      untracked = 0
      conflicts = 0
      stash = 0

      output.each_line do |raw|
        line = raw.chomp
        next if line.empty?

        if line.starts_with?('#')
          if line.starts_with?("# stash ")
            stash = line.byte_slice(8..).to_i? || 0
          elsif line.starts_with?("# branch.head ")
            val = line.byte_slice(14..)
            if val == "(detached)"
              detached = true
            else
              branch = val
            end
          elsif line.starts_with?("# branch.upstream ")
            val = line.byte_slice(18..)
            upstream = val unless val.empty?
          elsif line.starts_with?("# branch.ab ")
            line.byte_slice(12..).split(' ') do |tok|
              if tok.starts_with?('+')
                ahead = tok[1..].to_i? || 0
              elsif tok.starts_with?('-')
                behind = tok[1..].to_i? || 0
              end
            end
          end
          next
        end

        case line.byte_at(0).chr
        when '1', '2'
          modified += 1
          # Porcelain v2 fixes the 2-char XY field at a known offset:
          # "1 XY …" / "2 XY …" → X at index 2, Y at index 3. Read those
          # directly instead of splitting the whole line into ~9 tokens;
          # this runs once per changed file across the whole sweep.
          # X != '.' → staged, Y != '.' → unstaged (a file can be both).
          if line.bytesize >= 4
            x = line.byte_at(2).chr
            y = line.byte_at(3).chr
            staged += 1 if x != '.'
            unstaged += 1 if y != '.'
          end
        when 'u'
          conflicts += 1
        when '?'
          untracked += 1
        end
      end

      Status.new(true, branch, upstream, detached, ahead, behind, modified, staged, unstaged, untracked, conflicts, stash)
    end
  end
end
