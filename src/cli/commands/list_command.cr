require "option_parser"
require "json"
require "colorize"
require "../../db/database"
require "../../tui/app"
require "../../utils/config"
require "../../utils/duration"
require "../../utils/errors"
require "../../utils/logger"
require "../../utils/suggester"
require "../../utils/tag_glob"
require "../../utils/tag_renderer"
require "./sweep_args"
require "./tui_command"

module Doma::CLI
  # Lists registered directories. Three filter dimensions, all optional
  # and composable:
  #
  #   doma list                 → everything
  #   doma list -t crystal      → exact tag match (was the only filter
  #                                originally)
  #   doma list crystl          → substring match across path/basename/
  #                                tag (replaces the old `search` command)
  #   doma list -t crystal foo  → both: tag-tagged AND containing "foo"
  class ListCommand
    # Accepted `--by` values (canonical names + aliases). Public so
    # `setup completion` completes exactly what the parser accepts.
    BY_CHOICES = %w[path recent used recency tag]

    private record Filter, includes : Array(String), excludes : Array(String), any_tags : Set(String), query : String? do
      def matches?(entry : Doma::Entry) : Bool
        unless includes.empty? && excludes.empty? && any_tags.empty?
          return false unless Doma::TagGlob.satisfy?(entry.tags, includes, excludes, any_tags)
        end
        term = query
        !term || entry.matches_query?(term)
      end
    end

    def run(args : Array(String))
      tags = [] of String
      json_mode = false
      paths_only = false
      null_sep = false
      pick_mode = false
      pick_query : String? = nil
      pick_override : Doma::Settings::SelectorMode? = nil
      check_existence = false
      include_expired = false
      # nil = no `--by`: path order for listings, most-recent for `--pick`
      # (what its non-TTY / `--first` fallback promises).
      sort : Doma::Database::SortBy? = nil
      group_by_tag = false
      branch : String? = nil
      any_tags = Set(String).new
      excludes = [] of String
      positional = [] of String

      parser = OptionParser.new do |p|
        p.banner = "Usage: doma list [<query>] [-t TAG ...] [--any-tag TAGS] [-x TAG ...] [--branch NAME] [--by path|recent|tag] [--check] [--include-expired] [--json] [--paths] [-0] [--pick]\n" \
                   "  (aliases for 'recent': 'used', 'recency')"
        # Repeatable / comma-separated, mirroring `add` and `rm`. Multiple
        # tags AND together — i.e. only directories carrying every listed
        # tag survive the filter. Pre-fix this clobbered to last-wins.
        p.on("-t TAG", "--tag=TAG", "Filter by tag (repeatable; AND semantics)") do |t|
          # Reject `-t ''`, `-t '   '`, `-t ',,'` — anything that would
          # collapse to an empty filter and silently match every path.
          Doma::Validator.split_tag_flag!(t).each { |x| tags << x }
        end
        p.on("--branch NAME", "Only Git worktrees currently on this exact branch") do |name|
          branch = SweepArgs.branch!(name, branch)
        end
        SweepArgs.any_tag_option(p, any_tags)
        p.on("-x TAG", "--exclude=TAG", "Drop directories carrying TAG (repeatable, glob ok)") do |t|
          excludes.concat(SweepArgs.exclusions!(t))
        end
        p.on("--by SORT", "Sort by 'path' (default), 'recent' ('used'/'recency'), or 'tag' (group)") do |val|
          # Grouped rows still use path order within each tag.
          group_by_tag = val == "tag"
          case val
          when "path", "tag"
            sort = Doma::Database::SortBy::Path
          when "recent", "used", "recency"
            sort = Doma::Database::SortBy::Recent
          else
            raise Doma::ValidationError.new(
              "--by must be 'path', 'recent' (aliases: 'used', 'recency'), or 'tag', got '#{val}'"
            )
          end
        end
        p.on("--check", "Mark entries whose path is gone from disk") { check_existence = true }
        p.on("--include-expired", "Show tags whose TTL has elapsed") { include_expired = true }
        p.on("--json", "Output as JSON") { json_mode = true }
        p.on("--paths", "Print paths only") { paths_only = true }
        # `-0` implies `--paths` so a pipeline call stays short:
        # `doma list -t crystal -0 | xargs -0 grep TODO`
        p.on("-0", "--print0", "Print paths only, NUL-separated (xargs -0)") do
          paths_only = true
          null_sep = true
        end
        # Single-element resolution: print one path so the shell can `cd`
        # to it. Replaces the old top-level `cd` command — the shell
        # wrapper (doma setup install) calls this under the hood.
        # Multiple matches + TTY → interactive picker; non-TTY → exit 4
        # unless `--first` / selector `first` (see `run_pick`).
        p.on("--pick", "Resolve to a single path (interactive if TTY)") { pick_mode = true }
        p.on("--query Q", "Pre-fill the picker filter (used with --pick)") { |q| pick_query = q }
        p.on("--first", "With --pick: always pick the first match (no prompt)") do
          pick_override = Doma::Settings::SelectorMode::First
        end
        p.on("--builtin", "With --pick: force interactive picker even when stdin is not a TTY") do
          pick_override = Doma::Settings::SelectorMode::Builtin
        end
        p.on("-h", "--help", "Show help") do
          puts p
          exit 0
        end
        p.unknown_args do |before, after|
          positional.concat(before)
          positional.concat(after)
        end
      end
      parser.parse(args)

      query = positional.size <= 1 ? positional.first? : positional.join(" ")
      tags.uniq!
      excludes.uniq!

      if pick_mode && (json_mode || paths_only)
        raise Doma::ValidationError.new("--pick is incompatible with --json / --paths / -0")
      end
      # Mirror the check above for the other two output formats: with both
      # set, JSON silently won and `--paths` was dropped. Fail loudly so a
      # pipeline that expected plain paths doesn't get JSON instead.
      if json_mode && paths_only
        raise Doma::ValidationError.new("--json is incompatible with --paths / -0 (pick one output format)")
      end
      if group_by_tag && pick_mode
        # --pick resolves to a single path; grouping by tag is purely a
        # display dimension that doesn't fit a single-path result.
        raise Doma::ValidationError.new("--by tag is incompatible with --pick")
      end
      if pick_query && !pick_mode
        raise Doma::ValidationError.new("--query requires --pick")
      end
      if pick_override && !pick_mode
        raise Doma::ValidationError.new("--first/--builtin require --pick")
      end

      Doma::Database.open do |db|
        # `.as?` narrows the closure-captured var (a plain `||` doesn't).
        by = sort.as?(Doma::Database::SortBy) || (pick_mode ? Doma::Database::SortBy::Recent : Doma::Database::SortBy::Path)
        tag_in, set_in = SweepArgs.split_sets(tags)
        tag_ex, set_ex = SweepArgs.split_sets(excludes)
        # Validate every glob before writing a streaming JSON prefix.
        (tag_in + tag_ex).each { |pattern| Doma::TagGlob.validate!(pattern) }
        filter = Filter.new(tag_in, tag_ex, any_tags, query.try { |text| Doma::Entry.search_text(text) })
        failed = SweepArgs::FailedFilter.new(set_in, set_ex)
        dynamic = !branch.nil? || !set_in.empty? || !set_ex.empty?
        git_sets = !branch.nil? || {set_in, set_ex}.any? { |sets| sets.any? { |name| name != "@failed" } }
        stream = !group_by_tag && !git_sets && !pick_mode
        sep = null_sep ? '\0' : '\n'
        written = false
        # A noninteractive pick only needs the first path and a count.
        # Auto must still reject ambiguity, even in quiet mode.
        if pick_mode && !dynamic
          mode = pick_override.as?(Doma::Settings::SelectorMode) || Doma::Settings.current.selector
          if mode.first? || (mode.auto? && !STDIN.tty?)
            first = nil
            count = 0
            first_only = mode.first? && Doma::Logger.quiet?
            if !first_only && !query && !pick_query && tag_in.empty? && tag_ex.empty? && any_tags.empty?
              first, count = db.first_and_count(mode.auto? ? Doma::Database::SortBy::Path : by)
            elsif !first_only && !query && !pick_query && (by.path? || mode.auto?) &&
                  SweepArgs.project_paths?(tag_in, tag_ex, any_tags) && !tag_in.any? { |name| Doma::TagGlob.pattern?(name) }
              first, count = db.first_path_and_count(tag_in, tag_ex, include_expired, any_tags)
            else
              each_pick_path(db, filter, pick_query, by, include_expired, first_only) do |path|
                first ||= path
                count += 1
                break if first_only
              end
            end
            if chosen = first
              return emit_noninteractive(db, chosen, count, tags, mode.first?)
            end
            return pick_miss!(db, tags, excludes, any_tags, query)
          end
        end

        if paths_only && group_by_tag && !query && !dynamic &&
           tag_in.size + tag_ex.size + any_tags.size <= Doma::Sql::MAX_BINDS &&
           {tag_in, tag_ex}.all? { |names| names.none? { |name| Doma::TagGlob.pattern?(name) } }
          db.each_grouped_path(include_expired, tag_in, tag_ex, any_tags: any_tags) do |path|
            STDOUT << path << sep
            written = true
          end
          # A filtered miss still needs the expiry footer and hints.
          return if written
        end

        if paths_only && stream && !dynamic && !query && SweepArgs.project_paths?(tag_in, tag_ex, any_tags)
          db.each_path(tag_in, tag_ex, by, include_expired, any_tags: any_tags) do |path|
            STDOUT << path << sep
            written = true
          end
          return if written
          if tag_in.empty? && tag_ex.empty? && any_tags.empty?
            return report_empty(db, tags, excludes, any_tags, query, 0_i64)
          end
        end

        if paths_only && stream && !dynamic && query
          db.each_search_row(tag_in, by, include_expired, any_tags, order_tags: false) do |entry|
            next unless filter.matches?(entry)
            STDOUT << entry.path << sep
            written = true
          end
          # An empty result still needs a TTL-aware explanation.
          return if written
        end

        now = Time.utc.to_unix
        if json_mode && stream
          buffer = IO::Memory.new(32 * 1024)
          JSON.build(buffer) do |json|
            json.array do
              accept_all = !dynamic && !query && tag_in.empty? && tag_ex.empty? && any_tags.empty?
              cutoff = include_expired ? nil : now
              db.each_listing(tag_in, by, any_tags: any_tags, paths: failed.scope, active_at: cutoff) do |entry|
                next unless accept_all || (failed.matches?(entry.path) && filter.matches?(entry))
                write_row(json, entry, check_existence)
                if buffer.size >= 32 * 1024
                  STDOUT.write(buffer.to_slice)
                  buffer.clear
                end
              end
            end
          end
          STDOUT.write(buffer.to_slice)
          puts
          return
        end

        # Derive the footer and visible tags from the same SQL rows. With
        # @sets, count only surviving paths without running Git again.
        groups = Groups.new if group_by_tag
        entries = [] of Doma::Entry
        count_hidden = !include_expired && !json_mode && !pick_mode && !Doma::Logger.quiet?
        hidden_by_id = {} of Int64 => Int32
        hidden = 0_i64
        missing = 0
        count_missing = !paths_only && !json_mode && !check_existence && !Doma::Logger.quiet?
        color = !json_mode && !paths_only && Doma::Logger.color_enabled?
        cutoff = now unless count_hidden || include_expired
        db.each_listing(tag_in, by, any_tags: any_tags, paths: failed.scope, active_at: cutoff) do |row|
          next unless failed.matches?(row.path)
          entry = count_hidden ? row.active_at(now) : row
          matches = filter.matches?(entry)
          if count_hidden && (expired = row.tags.size - entry.tags.size) > 0
            if !dynamic
              hidden += expired if filter.matches?(row)
            elsif matches && git_sets
              hidden_by_id[row.id] = expired
            elsif matches
              hidden += expired
            end
          end
          next unless matches
          if git_sets || pick_mode
            entries << entry
            next
          end

          written = true
          missing += 1 if count_missing && gone?(entry.path)
          output_row(entry, groups, json_mode, paths_only, check_existence, color, sep, now)
        end

        if git_sets || pick_mode
          entries = SweepArgs.apply_git_sets(entries, set_in, set_ex, branch: branch)
          if entries.empty? && branch && !json_mode
            message = "no matching directories on branch '#{branch}'"
            raise Doma::NotFoundError.new(message) if pick_mode
            STDERR.puts Doma::TUI::Text.sanitize(message)
            return
          end
          hidden = entries.sum(0_i64) { |e| hidden_by_id[e.id]? || 0 } unless hidden_by_id.empty?
          if pick_mode
            return run_pick(db, entries, pick_query, pick_override, tags, excludes, any_tags, query)
          end
          written = !entries.empty?
          if json_mode && !groups
            JSON.build(STDOUT) do |json|
              json.array { entries.each { |entry| write_row(json, entry, check_existence) } }
            end
            puts
            return
          end
          entries.each do |entry|
            missing += 1 if count_missing && gone?(entry.path)
            output_row(entry, groups, json_mode, paths_only, check_existence, color, sep, now)
          end
        end

        if !written && !json_mode
          report_empty(db, tags, excludes, any_tags, query, hidden)
          return
        end
        emit_groups(groups, json_mode, paths_only, sep, color) if groups
        unless paths_only || json_mode
          print_ttl_footer(hidden)
          print_missing_footer(missing)
        end
      end
    end

    # One string per directory, shared by every group it belongs to.
    # Rows arrive in path order. The empty key is always emitted last.
    private class Groups
      @buckets = {} of String => Array(String)

      def add(tags : Array(String), row : String)
        if tags.empty?
          (@buckets[""] ||= [] of String) << row
        else
          tags.each { |tag| (@buckets[tag] ||= [] of String) << row }
        end
      end

      # A path-only listing emits each directory at its first tag.
      def add_path(entry : Doma::Entry)
        (@buckets[entry.tags.first? || ""] ||= [] of String) << entry.path
      end

      def emit_paths(sep : Char)
        each { |_, rows| rows.each { |path| STDOUT << path << sep } }
      end

      def each(&)
        untagged = @buckets.delete("")
        @buckets.keys.sort!.each { |tag| yield tag, @buckets[tag] }
        yield "", untagged if untagged
      end
    end

    # Ungrouped JSON is written directly inside its array.
    private def output_row(entry, groups, json_mode, paths_only, check_existence, color, sep, now)
      unless groups
        if paths_only
          STDOUT << entry.path << sep
        else
          write_text_row(STDOUT, entry, check_existence, color, now)
          STDOUT.puts
        end
        return
      end
      if paths_only
        groups.add_path(entry)
      elsif json_mode
        groups.add(entry.tags, JSON.build { |json| write_row(json, entry, check_existence) })
      else
        groups.add(entry.tags, String.build { |io| write_text_row(io, entry, check_existence, color, now) })
      end
    end

    private def emit_groups(groups, json_mode, paths_only, sep, color)
      if paths_only
        groups.emit_paths(sep)
      elsif json_mode
        JSON.build(STDOUT) do |json|
          json.object do
            groups.each do |key, group|
              # Only complete objects from JSON.build enter this branch.
              json.field(key) { json.array { group.each { |row| json.raw(row) } } }
            end
          end
        end
        puts
      else
        groups.each do |tag_key, group|
          header = tag_key.empty? ? "(no tags)" : "##{tag_key}"
          header = header.colorize(:yellow).bold.to_s if color
          puts header
          group.each { |row| STDOUT << "  " << row << '\n' }
        end
      end
    end

    # Nothing matched: explain why (the empty_message), then layer on the
    # most useful next step — a typo/parent hint for a bogus tag, or the
    # first-run "add ." cue when the database is simply empty.
    private def report_empty(db : Doma::Database, tags : Array(String), excludes : Array(String), any_tags : Set(String), query : String?, hidden : Int64)
      STDERR.puts(Doma::TUI::Text.sanitize(empty_message(tags, query, excludes, any_tags)))
      print_ttl_footer(hidden)
      # Only suggest for literal (non-glob) tag names that aren't in
      # the catalog at all. An empty AND intersection between two
      # known tags is a legitimate result, not a typo.
      if !tags.empty? && (hint = SweepArgs.miss_hint(tags, db))
        Doma::Logger.detail(hint)
      end
      # First-run cue: an unfiltered, empty DB is almost always a
      # newcomer who just installed and ran `list` to see what doma
      # does. Point them at the obvious next step.
      if tags.empty? && any_tags.empty? && query.nil? && db.empty?
        STDERR.puts "  hint: try `doma add .` to register the current directory"
      end
    end

    private def print_missing_footer(gone : Int32)
      return if gone.zero?
      noun = gone == 1 ? "path is" : "paths are"
      STDERR.puts "  #{gone} #{noun} missing — pass --check to mark, or `doma prune --gone` to drop"
    end

    # Footer: when expired rows were filtered out, surface the count
    # and the flag that would reveal them. Symmetrical with the
    # `[gone]` story for missing paths — silent suppression is a UX
    # trap if the user is wondering why they don't see something.
    # `hidden` is already 0 under --include-expired / -q.
    private def print_ttl_footer(hidden : Int64)
      return unless hidden > 0
      noun = hidden == 1 ? "tag" : "tags"
      STDERR.puts "  #{hidden} #{noun} hidden by TTL — pass --include-expired to show"
    end

    # Only a definite ENOENT/ENOTDIR counts as gone. `Dir.exists?` raises
    # on EACCES (parent without search permission); that path may well
    # exist, and one unreadable entry must not crash the whole listing.
    private def gone?(path : String) : Bool
      !Dir.exists?(path)
    rescue File::Error
      false
    end

    private def each_pick_path(db, filter, pick_query, by, include_expired, first_only, &)
      if !filter.query && !pick_query && SweepArgs.project_paths?(filter.includes, filter.excludes, filter.any_tags)
        return db.each_path(filter.includes, filter.excludes, by, include_expired, first_only: first_only, any_tags: filter.any_tags) { |path| yield path }
      end

      # Keep the distinction between an empty selector and a secondary
      # --query that eliminated every candidate.
      term = pick_query.try { |query| Doma::TUI::Query::Substring.new(query) }
      candidates = matched = false
      db.each_search_row(filter.includes, by, include_expired, filter.any_tags, order_tags: !!pick_query.try(&.includes?(' '))) do |entry|
        next unless filter.matches?(entry)
        candidates = true
        next if term && !term.matches?(entry)
        matched = true
        yield entry.path
      end
      if candidates && !matched
        raise Doma::NotFoundError.new("no directories match '#{pick_query}'")
      end
    end

    # Narrow the filtered entries down to one path and print it to stdout.
    # Single-element output mode designed to compose with the shell
    # wrapper installed by `doma setup install` — `doma cd` runs this and
    # `cd`s to the result, since a child process can't change its parent's
    # working directory.
    #
    # Resolution rules:
    #   - 0 entries          → NotFoundError (with a hint that points
    #                          at `doma add` when the input looks like a
    #                          filesystem path)
    #   - 1 entry            → deliver and stamp recency
    #   - N entries + TTY    → the TUI finder over just these entries;
    #                          cancellation is exit 130
    #   - N entries + no TTY → error (exit 4) unless `--first` / selector
    #                          `first` opts into the first in sort order
    private def run_pick(db : Doma::Database, entries : Array(Doma::Entry), pick_query : String?, pick_override : Doma::Settings::SelectorMode?, tags : Array(String), excludes : Array(String), any_tags : Set(String), query : String?)
      pick_miss!(db, tags, excludes, any_tags, query) if entries.empty?

      if pick_query
        term = Doma::TUI::Query::Substring.new(pick_query)
        entries.select! { |entry| term.matches?(entry) }
        raise Doma::NotFoundError.new("no directories match '#{pick_query}'") if entries.empty?
      end

      return emit_choice(db, entries.first.path) if entries.size == 1
      mode = pick_override || Doma::Settings.current.selector
      if mode.first? || (mode.auto? && !STDIN.tty?)
        return emit_noninteractive(db, entries.first.path, entries.size, tags, mode.first?)
      end
      result = TuiCommand.run_app(db, entries, picking: true)
      raise Doma::Error.new("selection cancelled", 130) unless path = result.path
      emit_choice(db, path)
    end

    private def pick_miss!(db, tags, excludes, any_tags, query) : NoReturn
      raise Doma::NotFoundError.new(
        empty_message(tags, query, excludes, any_tags),
        hint: pick_miss_hint(db, tags, query)
      )
    end

    private def emit_noninteractive(db : Doma::Database, path : String, count : Int, tags : Array(String), allow_first : Bool)
      if count > 1 && !allow_first
        raise Doma::Error.new(
          "ambiguous --pick (#{pick_context(tags)} matches #{count} directories) " \
          "and stdin is not a TTY",
          exit_code: 4,
          hint: "narrow the filter, or pass --first to take the most-recent match",
        )
      end
      if count > 1 && !Doma::Logger.quiet?
        Doma::Logger.warn(
          "#{pick_context(tags)} matches #{count} directories; picked the first in sort order. " \
          "Refine the filter (or --by) to disambiguate."
        )
      end
      emit_choice(db, path)
    end

    # Deliver the picked path (stdout, or the wrapper's DOMA_CD_FILE),
    # stamping recency first (best-effort — see `Database#bump_used_safe`).
    # Every selection path funnels through here so no branch can forget the
    # frecency bump.
    private def emit_choice(db : Doma::Database, path : String)
      db.bump_used_safe(path)
      TuiCommand.deliver(path)
    end

    # Human label for what the user filtered by, used in ambiguity
    # warnings/errors.
    private def pick_context(tags : Array(String)) : String
      first_tag = tags.first?
      first_tag ? "tag '#{first_tag}'" : "current filter"
    end

    # Mirror cd's old miss-hint: when the user passes a path-like string
    # (`/foo`, `~/x`, `./bar`), they probably meant to register it. Steer
    # them to `doma add` instead of suggesting an unrelated tag.
    private def pick_miss_hint(db : Doma::Database, tags : Array(String), query : String?) : String?
      candidate = tags.first? || query
      return unless candidate
      if path_like?(candidate)
        # Already registered (just not under that tag/query): pointing at
        # `doma add` would only print "no change".
        if entry = db.find_entry(db.row_path(candidate))
          # find_entry includes expired tags; --pick would never match those.
          active = entry.active_at(Time.utc.to_unix).tags
          via = active.empty? ? "it has no tags (doma add #{candidate} -t TAG)" : "pick it by tag: #{active.join(' ') { |t| "##{t}" }}"
          return "#{entry.path} is already registered; #{via}"
        end
        return "to register this path, run: doma add #{candidate}"
      end
      SweepArgs.miss_hint(tags.empty? ? [candidate] : tags, db)
    end

    private def path_like?(input : String) : Bool
      input.starts_with?('/') ||
        input.starts_with?('~') ||
        input.starts_with?("./") ||
        input.starts_with?("../") ||
        input == "."
    end

    private def empty_message(tags : Array(String), query : String?, excludes : Array(String), any_tags : Set(String)) : String
      if !tags.empty? || !any_tags.empty?
        query ? "no matches for '#{query}' tagged #{SweepArgs.phrase(tags, excludes, any_tags)}" : "no directories tagged #{SweepArgs.phrase(tags, excludes, any_tags)}"
      elsif !excludes.empty?
        query ? "no matches for '#{query}', excluding #{SweepArgs.excluded(excludes)}" : "nothing left after excluding #{SweepArgs.excluded(excludes)}"
      else
        query ? "no matches for '#{query}'" : "no directories registered"
      end
    end

    # Shared row formatter for the default (non-paths, non-json) output.
    # Extracted so the grouped renderer can prefix each line with two
    # spaces of indent without duplicating the column logic.
    private def write_text_row(io : IO, e : Doma::Entry, check_existence : Bool, color : Bool, now : Int64) : Nil
      shown = Doma::TUI::Text.sanitize(e.path)
      if color
        io << e.short_id.colorize(:dark_gray) << "  " << shown.colorize(:cyan)
      else
        io << e.short_id << "  " << shown
      end
      io << '\t'
      e.tags.each_with_index do |tag, index|
        io << ' ' unless index.zero?
        Doma::TagRenderer.write(io, tag, e.expirations.try(&.[tag]?), color, now)
      end
      if check_existence && gone?(e.path)
        io << ' ' << (color ? "[gone]".colorize(:red) : "[gone]")
      end
    end

    private def write_row(json : JSON::Builder, entry : Doma::Entry, check_existence : Bool)
      json.object do
        json.field "short_id", entry.short_id
        json.field "path", entry.path
        json.field "basename", entry.basename
        json.field "tags", entry.tags
        json.field "created_at", entry.created_at
        json.field "last_used_at", entry.last_used_at
        json.field "expirations", entry.expirations if entry.expirations
        json.field "exists", !gone?(entry.path) if check_existence
      end
    end
  end
end
