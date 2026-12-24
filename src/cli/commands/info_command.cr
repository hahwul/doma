require "option_parser"
require "json"
require "colorize"
require "../../db/database"
require "../../services/trash"
require "../../tui/text"
require "../../utils/duration"
require "../../utils/errors"
require "../../utils/logger"
require "../../utils/short_id_resolver"
require "../../utils/tag_renderer"
require "../../utils/time_formatter"
require "../../utils/validator"

module Doma::CLI
  # Detail view for a single registered path. Defaults to cwd because
  # the typical question — "did I tag this directory? with what?" —
  # is asked from inside it. Without `info`, the user has to fall back
  # to `list <substring>` (noisy, can match other paths) or
  # `list --json | jq` (heavy). This is the dedicated single-entry
  # lookup that complements `list`'s set view.
  class InfoCommand
    def run(args : Array(String))
      json_mode = false
      positional = [] of String

      parser = OptionParser.new do |p|
        p.banner = "Usage: doma info [<path>] [--json]"
        p.on("--json", "Output as JSON") { json_mode = true }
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

      raw = positional.first? || "."

      # Under `--json` every outcome — found, not registered, ambiguous —
      # leaves a JSON object on stdout, so a consumer never has to fall
      # back to scraping the human error text off stderr. The exit code
      # still carries the class of failure (3 not found, 2 ambiguous),
      # so `&&` chains behave exactly as before.
      begin
        if positional.size > 1
          raise Doma::ValidationError.new("info takes one path or short_id; got #{positional.size}")
        end
        lookup(raw, json_mode)
      rescue ex : Doma::Error
        raise ex unless json_mode
        emit_error_json(raw, ex)
      end
    end

    private def lookup(raw : String, json_mode : Bool)
      Doma::Database.open do |db|
        # Three input shapes, resolution order:
        #   1. short_id-shaped (hex, no path separators) → resolve via
        #      ShortIdResolver (also checks trash for a restore hint).
        #      Mirrors `rm <id>` / `trash restore <id>` so the same 7-char
        #      id from `list` output works everywhere.
        #   2. path-shaped → canonicalize and look up directly.
        #   3. not registered + path-shaped → check trash so a recent
        #      `rm` doesn't leave the user staring at "not registered"
        #      with no clue the entry is recoverable.
        canonical, info = resolve_target(db, raw)

        unless info
          # Bare-name fallback: when the user types `doma info doma`,
          # they almost certainly mean "show me the entry whose path
          # or tag contains `doma`", not "look up `<cwd>/doma` as a
          # filesystem path". Mirror `list <query>` here when the
          # input has no path-like markers (no `/`, `.`, or `~`),
          # didn't resolve as a short_id, and isn't `.` (which always
          # means cwd). Exactly one hit → show it. Multiple →
          # disambiguate with short_ids so the user can re-issue.
          # Runs before the short_id miss below so hex-looking names
          # (`cafe`, `added`) still find their directory.
          # An existing `./<name>` *is* a filesystem path, so it gets the
          # plain not-registered answer rather than some other entry.
          if name_like?(raw) && !dir?(canonical) && (info = resolve_by_search(db, raw))
            render_entry(info, json_mode, raw)
            return
          end

          # An existing `./<name>` was never read as a short_id (see
          # `resolve_target`), so a hex-shaped dir name falls through to
          # the not-registered answer below.
          if Doma::ShortIdResolver.looks_like?(raw) && !File.exists?(raw)
            msg = "no entry with short_id '#{raw}'"
            if trashed = Doma::Trash.find_by_short_id(raw.downcase)
              raise Doma::NotFoundError.new(msg, hint: Doma::Trash.restore_hint(trashed))
            end
            # short_id input that didn't resolve: caller-friendly message
            # without an `add` hint (the user typed an id, not a path).
            raise Doma::NotFoundError.new(msg)
          end

          if trashed = Doma::Trash.find_by_path(canonical)
            raise Doma::NotFoundError.new(
              "not registered: #{canonical}",
              hint: "in trash (id #{trashed.display_id}). " \
                    "Restore: doma trash restore #{trashed.display_id}"
            )
          end
          raise Doma::NotFoundError.new(
            "not registered: #{canonical}",
            hint: "to register it, run: doma add #{shell_arg(raw)}"
          )
        end

        render_entry(info, json_mode, raw)
      end
    end

    # Failure counterpart to `render_json`. Carries the same `found`
    # discriminator so a consumer can branch on one key, plus the hint
    # the text path would have printed — that's where the "it's in the
    # trash, restore with …" steer lives, and it's too useful to drop
    # just because the caller asked for JSON.
    private def emit_error_json(raw : String, ex : Doma::Error)
      message = ex.message || "not registered"
      unless ex.rows.empty?
        message = String.build do |io|
          io << message
          ex.rows.each { |row| io << '\n'; io << row }
        end
      end
      payload = {
        "input" => raw,
        "found" => false,
        "error" => message,
      } of String => String | Bool
      if hint = ex.hint
        payload["hint"] = hint
      end
      puts payload.to_json
      exit ex.exit_code
    end

    # Fetch the entry's tags/TTLs/existence and emit it — shared by the
    # direct-lookup path and the bare-name search fallback so the two
    # can't render differently.
    private def render_entry(info : Doma::Entry, json_mode : Bool, raw : String)
      # Show every TTL — including past ones — so an expired tag
      # doesn't silently disappear from the detail view. The render
      # layer marks "expired" rows distinctly.
      ttl_map = info.expirations || {} of String => Int64
      exists = dir?(info.path)

      if json_mode
        render_json(info, ttl_map, exists)
      else
        render_text(info, ttl_map, exists, raw)
      end
    end

    # `Dir.exists?` raises on EACCES (parent without search permission).
    # The path may well exist, so it isn't reported gone — same call as
    # `list --check`.
    private def dir?(path : String) : Bool
      Dir.exists?(path)
    rescue File::Error
      true
    end

    # Returns {canonical_path, Entry?}. Entry is nil if not
    # registered; canonical_path is set in both cases (used by the
    # trash fallback and the not-found message).
    private def resolve_target(db : Doma::Database, raw : String) : {String, Doma::Entry?}
      if !File.exists?(raw) && Doma::ShortIdResolver.looks_like?(raw) && !registered_path?(db, raw)
        path = Doma::ShortIdResolver.resolve(db, raw)
        # Non-resolving short_id-shaped input comes back as raw with no
        # entry so the caller can raise a clean "no entry with short_id"
        # error — there's nothing to canonicalize.
        return {path || raw, path ? db.find_entry(path) : nil}
      end

      canonical = db.row_path(raw)
      {canonical, db.find_entry(canonical)}
    end

    # A registered hex-named dir that's gone from disk is still that
    # row — don't let its name resolve as another entry's short_id.
    private def registered_path?(db : Doma::Database, raw : String) : Bool
      !db.find_entry(db.row_path(raw)).nil?
    rescue Doma::ValidationError
      false # relative input with no cwd: only the short_id reading is left
    end

    # Single-quote `raw` for a copy-pasteable hint when it has shell
    # metacharacters (spaces, quotes, ...); plain paths stay readable.
    private def shell_arg(raw : String) : String
      raw.matches?(/\A[A-Za-z0-9_.\/~+:@%,=-]+\z/) ? raw : "'#{raw.gsub("'", %q('\''))}'"
    end

    # True for inputs the user clearly didn't mean as a filesystem
    # path: no path separators, no parent/relative markers. Anchors
    # the substring-search fallback so `info <abs_path>` for a
    # missing path still produces "not registered" instead of being
    # silently broadened.
    private def name_like?(raw : String) : Bool
      return false if raw.empty? || raw == "."
      !raw.includes?('/') && !raw.includes?('.') && !raw.includes?('~')
    end

    # Substring fallback for bare-name `info` inputs. One match → show
    # it. Multiple matches raise a ValidationError with a candidate
    # list; the user picks one and re-issues with the short_id (which
    # is unambiguous). No matches → return nil so the caller falls
    # through to the existing not-registered + trash hint flow.
    private def resolve_by_search(db : Doma::Database, query : String) : Doma::Entry?
      hits = [] of Doma::Entry
      count = 0
      db.each_search_match(query) do |entry|
        count += 1
        hits << entry if hits.size < 8
      end
      return if count.zero?

      if count == 1
        return db.find_entry(hits.first.path)
      end

      shown = Doma::TUI::Text.sanitize(query)
      rows = hits.map do |e|
        tag_str = e.tags.empty? ? "" : "\t##{e.tags.join(" #")}"
        "  #{e.short_id}  #{Doma::TUI::Text.sanitize(e.path)}#{tag_str}"
      end
      rows << "  ... and #{count - hits.size} more" if count > hits.size
      raise Doma::ValidationError.new(
        "multiple matches for '#{shown}':",
        "pick one with `doma info <short_id>` or narrow with `doma list #{shown}`",
        rows: rows
      )
    end

    private def render_json(info : Doma::Entry, ttl_map : Hash(String, Int64), exists : Bool)
      payload = {
        # Always present, in both the hit and miss shapes, so a consumer
        # branches on one key instead of probing for `short_id`.
        "found"        => true,
        "short_id"     => info.short_id,
        "path"         => info.path,
        "basename"     => info.basename,
        "tags"         => info.tags,
        "created_at"   => info.created_at,
        "last_used_at" => info.last_used_at,
        "exists"       => exists,
      } of String => String | Bool | Int64 | Array(String) | Hash(String, Int64)
      unless ttl_map.empty?
        payload["expirations"] = ttl_map
      end
      puts payload.to_json
    end

    private def render_text(info : Doma::Entry, ttl_map : Hash(String, Int64), exists : Bool, raw : String)
      color = Doma::Logger.color_enabled?

      # Header: short_id (dim) + canonical path (cyan), so the eye lands
      # on the path while the id stays available for copy-paste.
      short_str = color ? info.short_id.colorize(:dark_gray).to_s : info.short_id
      shown = Doma::TUI::Text.sanitize(info.path)
      path_str = color ? shown.colorize(:cyan).to_s : shown
      puts "#{short_str}  #{path_str}"

      kv "basename", Doma::TUI::Text.sanitize(info.basename)
      exists_label = if exists
                       "yes"
                     elsif color
                       "NO".colorize(:red).to_s
                     else
                       "NO"
                     end
      kv "exists", exists_label

      if info.tags.empty?
        kv "tags", "(none)"
      else
        rendered = info.tags.map { |t| Doma::TagRenderer.render(t, ttl_map[t]?, color) }.join(' ')
        kv "tags", rendered
      end

      # Show absolute + relative side-by-side. Absolute is the source
      # of truth; relative ("3d ago") is what the eye actually wants
      # for "how stale is this entry?" — the question users actually
      # ask. Same compact `Nu` form `Duration.humanize_remaining` uses,
      # for symmetry across the suite.
      kv "added", "#{Doma::TimeFormatter.absolute(info.created_at)}  (#{Doma::TimeFormatter.relative_past(info.created_at, color)})"
      if info.last_used_at == 0
        kv "last used", "never"
      else
        kv "last used", "#{Doma::TimeFormatter.absolute(info.last_used_at)}  (#{Doma::TimeFormatter.relative_past(info.last_used_at, color)})"
      end

      # If the user typed a non-canonical form (relative path, symlink,
      # trailing slash), show what we resolved it to so they know which
      # entry they're looking at — silently rewriting the input is a UX
      # trap when paths look almost-but-not-identical.
      canonical = info.path
      if raw != canonical && raw != "."
        STDERR.puts "  (resolved '#{Doma::TUI::Text.sanitize(raw)}' → '#{Doma::TUI::Text.sanitize(canonical)}')"
      end
    end

    private def kv(key : String, value : String)
      puts "  #{key.ljust(11)} #{value}"
    end
  end
end
