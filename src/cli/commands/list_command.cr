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

    private record Filter, includes : Array(String), excludes : Array(String), query : String? do
      def matches?(entry : Doma::Entry) : Bool
        term = query
        (!term || entry.matches_query?(term)) && Doma::TagGlob.satisfy?(entry.tags, includes, excludes)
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
      excludes = [] of String
      positional = [] of String

      parser = OptionParser.new do |p|
        p.banner = "Usage: doma list [<query>] [-t TAG ...] [-x TAG ...] [--by path|recent|tag] [--check] [--include-expired] [--json] [--paths] [-0] [--pick]\n" \
                   "  (aliases for 'recent': 'used', 'recency')"
        # Repeatable / comma-separated, mirroring `add` and `rm`. Multiple
        # tags AND together — i.e. only directories carrying every listed
        # tag survive the filter. Pre-fix this clobbered to last-wins.
        p.on("-t TAG", "--tag=TAG", "Filter by tag (repeatable; AND semantics)") do |t|
          # Reject `-t ''`, `-t '   '`, `-t ',,'` — anything that would
          # collapse to an empty filter and silently match every path.
          Doma::Validator.split_tag_flag!(t).each { |x| tags << x }
        end
        p.on("-x TAG", "--exclude=TAG", "Drop directories carrying TAG (repeatable, glob ok)") do |t|
          Doma::Validator.split_tag_flag!(t, "-x").each { |x| excludes << x }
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

      query = positional.empty? ? nil : positional.join(" ")
      tags.uniq!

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
        filter = Filter.new(tag_in, tag_ex, query.try(&.unicode_normalize(:nfc).downcase))
        failed = SweepArgs::FailedFilter.new(set_in, set_ex)
        dynamic = !set_in.empty? || !set_ex.empty?
        git_sets = {set_in, set_ex}.any? { |sets| sets.any? { |name| name != "@failed" } }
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
            each_pick_path(db, filter, pick_query, by, include_expired, first_only) do |path|
              first ||= path
              count += 1
              break if first_only
            end
            if chosen = first
              return emit_noninteractive(db, chosen, count, tags, mode.first?)
            end
            return pick_miss!(db, tags, excludes, query)
          end
        end

        if paths_only && group_by_tag && !query && !dynamic &&
           tag_in.size + tag_ex.size <= Doma::Sql::MAX_BINDS &&
           {tag_in, tag_ex}.all? { |names| names.none? { |name| Doma::TagGlob.pattern?(name) } }
          db.each_grouped_path(include_expired, tag_in, tag_ex) do |path|
            STDOUT << path << sep
            written = true
          end
          # A filtered miss still needs the expiry footer and hints.
          return if written
        end

        if paths_only && stream && !dynamic && !query && SweepArgs.project_paths?(tag_in, tag_ex)
          db.each_path(tag_in, tag_ex, by, include_expired) do |path|
            STDOUT << path << sep
            written = true
          end
          # A miss still needs the usual hints, including expired matches.
          return if written
        end

        now = Time.utc.to_unix
        if json_mode && stream
          JSON.build(STDOUT) do |json|
            json.array do
              cutoff = include_expired ? nil : now
              db.each_listing(tag_in.first?, by, paths: failed.scope, active_at: cutoff) do |entry|
                next unless failed.matches?(entry.path)
                write_row(json, entry, check_existence) if filter.matches?(entry)
              end
            end
          end
          puts
          return
        end

        # Derive the footer and visible tags from the same SQL rows. With
        # @sets, count only surviving paths without running Git again.
        entries = [] of Doma::Entry
        count_hidden = !include_expired && !json_mode && !pick_mode && !Doma::Logger.quiet?
        hidden_by_id = {} of Int64 => Int32
        hidden = 0_i64
        missing = 0
        count_missing = !check_existence && !Doma::Logger.quiet?
        color = stream && !paths_only && Doma::Logger.color_enabled?
        db.each_listing(tag_in.first?, by, paths: failed.scope) do |row|
          next unless failed.matches?(row.path)
          entry = include_expired ? row : row.active_at(now)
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
          unless stream
            entries << entry
            next
          end

          written = true
          if paths_only
            STDOUT << entry.path << sep
          else
            puts render_row(entry, check_existence, color)
            missing += 1 if count_missing && gone?(entry.path)
          end
        end

        if stream
          if !written
            report_empty(db, tags, excludes, query, hidden)
          elsif !paths_only
            print_ttl_footer(hidden)
            print_missing_footer(missing)
          end
          return
        end

        entries = SweepArgs.apply_git_sets(entries, set_in, set_ex)
        hidden = entries.sum(0_i64) { |e| hidden_by_id[e.id]? || 0 } unless hidden_by_id.empty?

        if pick_mode
          run_pick(db, entries, pick_query, pick_override, tags, excludes, query)
        elsif json_mode
          emit_json(entries, group_by_tag, check_existence)
        elsif entries.empty?
          report_empty(db, tags, excludes, query, hidden)
        elsif paths_only
          emit_paths(entries, group_by_tag, null_sep)
        else
          emit_text(entries, group_by_tag, check_existence, hidden)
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

      def each(&)
        @buckets.keys.sort!.each do |tag|
          yield tag, @buckets[tag] unless tag.empty?
        end
        yield "", @buckets[""] if @buckets.has_key?("")
      end
    end

    private def emit_json(entries : Array(Doma::Entry), group_by_tag : Bool, check_existence : Bool)
      JSON.build(STDOUT) do |json|
        if group_by_tag
          groups = Groups.new
          entries.each do |entry|
            groups.add(entry.tags, JSON.build { |builder| write_row(builder, entry, check_existence) })
          end
          json.object do
            groups.each do |key, group|
              # Each row is a complete object produced by JSON.build above.
              json.field(key) { json.array { group.each { |row| json.raw(row) } } }
            end
          end
        else
          json.array { entries.each { |e| write_row(json, e, check_existence) } }
        end
      end
      puts
    end

    # Nothing matched: explain why (the empty_message), then layer on the
    # most useful next step — a typo/parent hint for a bogus tag, or the
    # first-run "add ." cue when the database is simply empty.
    private def report_empty(db : Doma::Database, tags : Array(String), excludes : Array(String), query : String?, hidden : Int64)
      STDERR.puts(Doma::TUI::Text.sanitize(empty_message(tags, query, excludes)))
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
      if tags.empty? && query.nil? && db.empty?
        STDERR.puts "  hint: try `doma add .` to register the current directory"
      end
    end

    # Print paths only, one per line (or NUL-terminated for `-0`). Each
    # value is *terminated* (not just separated) by the chosen delimiter,
    # matching `find -print0` semantics so xargs -0 sees a clean N-record
    # stream.
    private def emit_paths(entries : Array(Doma::Entry), group_by_tag : Bool, null_sep : Bool)
      sep = null_sep ? '\0' : '\n'
      if group_by_tag
        # A path is emitted at its first tag in lexical order. Listing
        # rows already have sorted tags and arrive in path order.
        buckets = {} of String => Array(String)
        entries.each do |entry|
          (buckets[entry.tags.first? || ""] ||= [] of String) << entry.path
        end
        untagged = buckets.delete("")
        buckets.keys.sort!.each do |tag|
          buckets[tag].each { |path| STDOUT << path << sep }
        end
        untagged.try &.each { |path| STDOUT << path << sep }
      else
        entries.each { |e| STDOUT.print(e.path); STDOUT.print(sep) }
      end
    end

    # Default human-facing listing: the short_id / path / tags columns
    # (optionally grouped under tag headers), then the two footers that
    # surface what the default view hides — TTL-expired tags and missing
    # paths — alongside the flag that would reveal each.
    private def emit_text(entries : Array(Doma::Entry), group_by_tag : Bool, check_existence : Bool, hidden : Int64)
      color = Doma::Logger.color_enabled?
      if group_by_tag
        group_entries_by_tag(entries).each do |(tag_key, group)|
          header = tag_key.empty? ? "(no tags)" : "##{tag_key}"
          header = header.colorize(:yellow).bold.to_s if color
          puts header
          group.each { |e| puts "  #{render_row(e, check_existence, color)}" }
        end
      else
        entries.each { |e| puts render_row(e, check_existence, color) }
      end

      print_ttl_footer(hidden)

      # Count once per directory even if it appeared in multiple groups.
      unless check_existence || Doma::Logger.quiet?
        print_missing_footer(entries.count { |e| gone?(e.path) })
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
      if !filter.query && !pick_query && SweepArgs.project_paths?(filter.includes, filter.excludes)
        return db.each_path(filter.includes, filter.excludes, by, include_expired, first_only: first_only) { |path| yield path }
      end

      # Keep the distinction between an empty selector and a secondary
      # --query that eliminated every candidate.
      term = pick_query.try { |query| Doma::TUI::Query::Substring.new(query) }
      candidates = matched = false
      db.each_directory(filter.includes.first?, sort: by, include_expired: include_expired) do |entry|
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
    private def run_pick(db : Doma::Database, entries : Array(Doma::Entry), pick_query : String?, pick_override : Doma::Settings::SelectorMode?, tags : Array(String), excludes : Array(String), query : String?)
      pick_miss!(db, tags, excludes, query) if entries.empty?

      if pick_query
        entries = Doma::TUI::Query.contains(entries, pick_query)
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

    private def pick_miss!(db, tags, excludes, query) : NoReturn
      raise Doma::NotFoundError.new(
        empty_message(tags, query, excludes),
        hint: pick_miss_hint(db, tags, query)
      )
    end

    private def emit_noninteractive(db : Doma::Database, path : String, count : Int32, tags : Array(String), allow_first : Bool)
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
          via = active.empty? ? "it has no tags (doma add #{candidate} -t TAG)" : "pick it by tag: #{active.map { |t| "##{t}" }.join(' ')}"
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

    private def empty_message(tags : Array(String), query : String?, excludes : Array(String)) : String
      if !tags.empty?
        query ? "no matches for '#{query}' tagged #{SweepArgs.phrase(tags, excludes)}" : "no directories tagged #{SweepArgs.phrase(tags, excludes)}"
      elsif !excludes.empty?
        query ? "no matches for '#{query}', excluding #{SweepArgs.excluded(excludes)}" : "nothing left after excluding #{SweepArgs.excluded(excludes)}"
      else
        query ? "no matches for '#{query}'" : "no directories registered"
      end
    end

    # Bucket entries by tag name. An entry with N tags lands in N
    # buckets — the `--by tag` view is meant to show *every* tag's
    # contents, not pick a primary. Untagged entries collect under the
    # empty-string key so they can render under a "(no tags)" header
    # at the end.
    private def group_entries_by_tag(entries : Array(Doma::Entry)) : Array({String, Array(Doma::Entry)})
      buckets = {} of String => Array(Doma::Entry)
      entries.each do |e|
        if e.tags.empty?
          (buckets[""] ||= [] of Doma::Entry) << e
        else
          e.tags.each { |t| (buckets[t] ||= [] of Doma::Entry) << e }
        end
      end
      ordered = buckets.keys.reject(&.empty?).sort!.map { |k| {k, buckets[k]} }
      if untagged = buckets[""]?
        ordered << {"", untagged}
      end
      ordered
    end

    # Shared row formatter for the default (non-paths, non-json) output.
    # Extracted so the grouped renderer can prefix each line with two
    # spaces of indent without duplicating the column logic.
    private def render_row(e : Doma::Entry, check_existence : Bool, color : Bool) : String
      short_str = color ? e.short_id.colorize(:dark_gray).to_s : e.short_id
      # Sanitize before colorizing. `--paths` / `--json` keep the raw path.
      shown = Doma::TUI::Text.sanitize(e.path)
      path_str = color ? shown.colorize(:cyan).to_s : shown
      ttl_map = e.expirations
      tags_str = e.tags.join(' ') { |t| Doma::TagRenderer.render(t, ttl_map.try(&.[t]?), color) }
      marker = ""
      if check_existence && gone?(e.path)
        marker = color ? " #{"[gone]".colorize(:red)}" : " [gone]"
      end
      "#{short_str}  #{path_str}\t#{tags_str}#{marker}"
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
