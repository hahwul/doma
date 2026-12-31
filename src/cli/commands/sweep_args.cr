require "../../db/database"
require "../../services/git_status"
require "../../services/last_run"
require "../../utils/parallel"
require "../../utils/errors"
require "../../utils/suggester"
require "../../utils/tag_glob"
require "../../utils/validator"

module Doma::CLI
  # Argument checks and target selection shared by the tag sweeps
  # (`run`, `status`): tags positionally or via repeatable `-t` (AND),
  # `-x` exclusions, plus `--jobs`.
  module SweepArgs
    def self.jobs!(raw : String) : Int32
      n = raw.to_i?
      raise Doma::ValidationError.new("--jobs must be a positive integer, got '#{raw}'") if n.nil? || n < 1
      n
    end

    def self.branch!(name : String, previous : String?) : String
      raise Doma::ValidationError.new("--branch may only be given once") if previous
      raise Doma::ValidationError.new("--branch requires a branch name") if name.blank? || name.starts_with?('-')
      # A repository override can make every git -C probe report the
      # same branch, including for paths outside any worktree.
      %w[GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR].each do |key|
        if ENV.has_key?(key)
          raise Doma::ValidationError.new("unset #{key} before using --branch to probe each worktree")
        end
      end
      name
    end

    def self.exclusions!(raw : String) : Array(String)
      names = Doma::Validator.split_tag_flag!(raw, "-x")
      names.each do |name|
        Doma::TagGlob.validate_selector!(name) unless name.starts_with?('@')
      end
      names
    end

    # A single OR group. Ordinary tags only, so the same membership
    # check works in SQLite and the streaming entry reader.
    def self.any_tag_option(parser, any_tags : Set(String))
      parser.on("--any-tag=TAGS", "Require at least one comma-separated literal tag (once, no globs or @sets)") do |raw|
        raise Doma::ValidationError.new("--any-tag may only be specified once") unless any_tags.empty?
        Doma::Validator.split_tag_flag!(raw, "--any-tag").each do |name|
          if name.starts_with?('@') || Doma::TagGlob.pattern?(name)
            raise Doma::ValidationError.new("--any-tag accepts literal tags only, got '#{name}'")
          end
          any_tags << Doma::Validator.tag!(name)
        end
      end
    end

    # At most one positional tag — a second bare word is far more often a
    # command missing its `--` than a second filter. More tags go via
    # repeatable `-t`; all of them AND together.
    def self.tags!(command : String, flag_tags : Array(String), positional : Array(String)) : Array(String)
      if positional.size > 1
        raise Doma::ValidationError.new(
          "#{command} accepts one positional tag; got #{positional.size} positional args",
          hint: "AND more tags with -t (`#{command} #{positional.first} -t #{positional[1]}`), or use a glob like 'work*'"
        )
      end
      (positional + flag_tags).uniq!
    end

    # Dynamic sets: computed per call rather than stored as tags. Real tags
    # must start alphanumeric, so the `@` namespace can't collide.
    SETS = {
      "@failed"     => "directories that failed the last `doma run`",
      "@dirty"      => "git repos with uncommitted changes",
      "@ahead"      => "git repos ahead of their upstream",
      "@behind"     => "git repos behind their upstream as of the last fetch",
      "@unreleased" => "git repos with commits since their latest tag",
    }

    # The sets one `git status` probe answers. Public so `status` can filter
    # on the probe it runs anyway instead of probing twice.
    STATUS_SETS = {
      "@dirty"  => ->(s : Doma::GitStatus::Status) { s.dirty > 0 },
      "@ahead"  => ->(s : Doma::GitStatus::Status) { s.ahead > 0 },
      "@behind" => ->(s : Doma::GitStatus::Status) { s.behind > 0 },
    }

    # A single glob is checked against its matching tag names. More
    # complex projections require literal tags within SQLite's bind limit.
    def self.project_paths?(includes : Array(String), excludes : Array(String), any_tags = Set(String).new) : Bool
      return !includes.first.starts_with?('@') if includes.size == 1 && excludes.empty? && any_tags.empty?
      includes.size + excludes.size + any_tags.size <= Doma::Sql::MAX_BINDS &&
        {includes, excludes}.all? { |tags| tags.none? { |t| t.starts_with?('@') || Doma::TagGlob.pattern?(t) } }
    end

    # File membership is cheap enough to check while reading each row.
    # Keep a single snapshot even when the last run is being rewritten.
    struct FailedFilter
      @paths : Set(String)?

      def initialize(includes : Array(String), excludes : Array(String))
        @required = includes.includes?("@failed")
        @excluded = excludes.includes?("@failed")
        @paths = if @required && @excluded
                   Set(String).new
                 elsif @required || @excluded
                   Doma::LastRun.failed_set
                 end
      end

      # Reserve one bind for a possible tag predicate. A larger set
      # still uses one ordered read with the membership check below.
      def scope : Set(String)?
        paths = @paths
        paths if @required && paths && paths.size < Doma::Sql::MAX_BINDS
      end

      def matches?(path : String) : Bool
        paths = @paths
        return true unless paths
        paths.includes?(path) ? !@excluded : !@required
      end
    end

    # Entries carrying a match for every include and none for any exclude.
    # Literal includes narrow the SQL read. TagGlob then
    # applies the strict shell-glob rules to every pattern, and `@sets`
    # narrow what's left.
    def self.select(db : Doma::Database, includes : Array(String), excludes : Array(String),
                    sort : Doma::Database::SortBy, jobs : Int32? = nil, *, branch : String? = nil, any_tags : Set(String)? = nil) : Array(Doma::Entry)
      includes, set_in = split_sets(includes)
      excludes, set_ex = split_sets(excludes)
      failed = FailedFilter.new(set_in, set_ex)
      entries = [] of Doma::Entry
      db.each_directory(includes, any_tags: any_tags, sort: sort, paths: failed.scope) do |entry|
        next unless failed.matches?(entry.path)
        entries << entry if Doma::TagGlob.satisfy?(entry.tags, includes, excludes, any_tags)
      end
      apply_git_sets(entries, set_in, set_ex, jobs, branch: branch)
    end

    # Splits `@set` names out of a selector list → {tags, sets}. Unknown
    # sets are an error, not a silent empty match.
    def self.split_sets(names : Array(String)) : {Array(String), Array(String)}
      return {names, [] of String} if names.none?(&.starts_with?('@'))
      sets, tags = names.partition(&.starts_with?('@'))
      sets.each do |s|
        next if SETS.has_key?(s)
        raise Doma::ValidationError.new("unknown set '#{s}'",
          hint: "known sets: #{SETS.map { |k, v| "#{k} (#{v})" }.join(", ")}")
      end
      {tags, sets}
    end

    # Each worker reuses its status for both include and exclude predicates.
    def self.apply_git_sets(entries : Array(Doma::Entry), includes : Array(String), excludes : Array(String),
                            jobs : Int32? = nil, *, branch : String? = nil) : Array(Doma::Entry)
      return entries if !branch && includes.empty? && excludes.empty?
      selectors = (includes + excludes).uniq!.reject! { |name| name == "@failed" }
      return entries if selectors.empty? && !branch
      unless Doma::GitStatus.available?
        raise Doma::Error.new("git executable not found on PATH",
          hint: "#{branch ? "--branch" : selectors.first} shells out to git; install it or put it on your PATH")
      end
      dirty = selectors.includes?("@dirty")
      divergence = selectors.includes?("@ahead") || selectors.includes?("@behind")
      hits = Array(Bool).new(entries.size, false)
      Doma::Parallel.each_index(entries.size, jobs || Doma::Parallel.default_jobs) do |i|
        entry = entries[i]
        status = Doma::GitStatus.probe_selector(entry.path, dirty: dirty, divergence: divergence) if branch
        next if status && status.branch != branch
        hits[i] = selectors.all? do |name|
          member = if predicate = STATUS_SETS[name]?
                     status ||= Doma::GitStatus.probe_selector(entry.path, dirty: dirty, divergence: divergence)
                     predicate.call(status)
                   else
                     (Doma::GitStatus.commits_since_tag(entry.path) || 0) > 0
                   end
          member ? !excludes.includes?(name) : !includes.includes?(name)
        end
      end
      # Preserve input order. Keep only boolean decisions
      # while workers run, then compact the caller-owned entries in place.
      index = -1
      entries.select! { hits[index += 1] }
    end

    # "'a' AND 'b', excluding 'c'" — for not-found and dry-run messages.
    def self.phrase(includes : Array(String), excludes : Array(String), any_tags = Set(String).new) : String
      terms = includes.map { |t| "'#{t}'" }
      terms << "(#{any_tags.join(" OR ") { |t| "'#{t}'" }})" unless any_tags.empty?
      s = terms.join(" AND ")
      s += ", excluding #{excluded(excludes)}" unless excludes.empty?
      s
    end

    def self.excluded(excludes : Array(String)) : String
      excludes.map { |t| "'#{t}'" }.join(", ")
    end

    # Why an include came back empty: a did-you-mean for the first tag
    # that doesn't exist, or a note that `@failed` has nothing in it. A
    # known tag in an empty AND is a legitimate result, not a typo.
    def self.miss_hint(includes : Array(String), db : Doma::Database) : String?
      catalog = nil
      includes.each do |t|
        next if t.starts_with?('@') || Doma::TagGlob.pattern?(t) || db.tag_exists?(t)
        catalog ||= db.tag_names
        if hint = Doma::Suggester.tag_hint_for(t, catalog)
          return hint
        end
      end
      if includes.includes?("@failed") && Doma::LastRun.failed.empty?
        "@failed is empty: the last `doma run` had no failures"
      end
    end
  end
end
