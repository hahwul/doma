require "json"
require "yaml"
require "../db/database"
require "../utils/errors"
require "../utils/logger"
require "../utils/validator"
require "./exporter"

module Doma
  # Loads a snapshot back into the database. The whole operation runs inside
  # a single SQLite transaction so a torn import — a malformed entry, a
  # crashed process, anything — can never replace existing rows with
  # garbage. Merge imports may skip invalid entries.
  module Importer
    extend self

    # `imported` stays the total of successfully-applied entries
    # (`added + updated`) so existing callers keep working; `added` /
    # `updated` break that total down so the user can tell a real merge
    # from a no-op re-import (every entry already present → updated, not
    # added).
    record Result,
      imported : Int32,
      skipped : Int32,
      replaced : Bool,
      added : Int32 = 0,
      updated : Int32 = 0,
      # {path, remote} for applied entries that aren't on disk (see
      # `absent?`) but came with a remote — what `import --clone` fetches.
      clonable : Array({String, String}) = [] of {String, String}

    enum Mode
      Merge
      Replace
    end

    def from_file(db : Doma::Database, path : String, *, mode : Mode = Mode::Merge, dry_run : Bool = false, collect_remotes : Bool = true) : Result
      # Not `File.file?`: a pipe (`<(…)`, `/dev/stdin`) is readable too.
      info = File.info?(path)
      if !info || info.directory?
        raise ImportError.new("import file not found: #{path}")
      end
      content = begin
        File.read(path)
      rescue ex : IO::Error
        # Permission denied etc. — same actionable shape as the other
        # import failures instead of an "internal error".
        raise ImportError.new("cannot read import file (#{path}): #{ex.message}")
      end
      raise ImportError.new("import file is empty: #{path}") if content.blank?
      snapshot = parse(content, path)
      apply(db, snapshot, mode, dry_run, collect_remotes)
    end

    # A missing path or empty directory can be cloned into. Inspect the
    # entry itself so a dangling symlink still counts as occupied.
    def absent?(path : String) : Bool
      info = File.info?(path, follow_symlinks: false)
      !info || (info.directory? && Dir.empty?(path))
    rescue File::Error
      # Exists but unreadable: not something to clone into.
      false
    end

    def parse(content : String, source : String? = nil) : Snapshot
      label = source ? " (#{source})" : ""
      format = detect_format(content, source)

      case format
      in Exporter::Format::Json
        begin
          Snapshot.from_json(content)
        rescue ex : JSON::ParseException | JSON::SerializableError
          raise ImportError.new("malformed snapshot#{label}: invalid JSON — #{ex.message}")
        end
      in Exporter::Format::Yaml
        begin
          documents = YAML::Nodes.parse_all(content)
          unless documents.size == 1
            raise ImportError.new("malformed snapshot#{label}: invalid YAML — expected one document")
          end
          Snapshot.new(YAML::ParseContext.new, documents.first.nodes.first)
        rescue ex : YAML::Error
          raise ImportError.new("malformed snapshot#{label}: invalid YAML — #{ex.message}")
        end
      end
    end

    # Prefer file extension when the source path tells us — that way
    # `bad.json` reports as JSON failure even when its body happens to
    # look YAML-shaped (e.g. plain text). Fall back to leading-character
    # sniffing for content piped in without a filename.
    private def detect_format(content : String, source : String?) : Exporter::Format
      if source
        ext = File.extname(source).downcase
        return Exporter::Format::Json if ext == ".json"
        return Exporter::Format::Yaml if ext == ".yaml" || ext == ".yml"
      end
      first = content.each_char.find { |char| !char.whitespace? }
      first == '{' || first == '[' ? Exporter::Format::Json : Exporter::Format::Yaml
    end

    private def apply(db : Doma::Database, snapshot : Snapshot, mode : Mode, dry_run : Bool = false, collect_remotes : Bool = true) : Result
      if snapshot.version > Snapshot::SCHEMA_VERSION
        raise ImportError.new(
          "snapshot schema v#{snapshot.version} is newer than supported v#{Snapshot::SCHEMA_VERSION}"
        )
      end

      added = 0
      updated = 0
      skipped = 0
      skipped_messages = [] of String
      clonable = {} of String => String

      # Single transaction for the whole import — clear + every add — so
      # `--replace` can't half-wipe the database when a later entry fails.
      # On a dry-run the very same work runs, then `DB::Rollback` (which
      # crystal-db swallows) rolls it all back so the reported tallies are
      # exact without writing a single row.
      db.transaction do |cnn|
        db.clear_tx(cnn) if mode == Mode::Replace

        tag_ids = {} of String => Int64
        ttls = {} of String => Int64?
        snapshot.entries.each do |entry|
          # Snapshots only ever hold absolute paths; a blank or relative
          # one would otherwise canonicalize against the importer's cwd.
          unless Doma::Validator.cwd_independent?(entry.path)
            raise Doma::ValidationError.new("path is not absolute: '#{entry.path}'")
          end
          abs = Doma::Validator.canonicalize(entry.path)

          # Validate the entire snapshot entry before writing any part of it.
          ttls.clear
          entry.tags.each do |raw|
            ttl = entry.expirations.try(&.[raw]?)
            each_tag(raw, entry.path, skipped_messages) do |tag|
              ttls[tag] = ttl ? longer_ttl(ttls.fetch(tag, ttl), ttl) : nil
            end
          end
          # Register the path once, even for an untagged directory. A
          # snapshot from another machine may point to an absent path.
          now = Time.utc.to_unix
          directory_id, existed = db.register_directory_tx(cnn, abs, now)
          db.attach_tags_tx(cnn, directory_id, ttls.keys, now, merge: mode == Mode::Merge, tag_ids: tag_ids) { |tag| ttls[tag] } unless ttls.empty?
          existed ? (updated += 1) : (added += 1)
          if collect_remotes && (remote = entry.remote.presence) && !clonable.has_key?(abs) && absent?(abs)
            clonable[abs] = remote
          end
        rescue ex : Doma::ValidationError
          if mode == Mode::Replace
            raise ImportError.new("cannot replace database: invalid entry #{entry.path} (#{ex.message})")
          end
          skipped += 1
          skipped_messages << "import: skipped #{entry.path} (#{ex.message})"
        end

        # Discard the whole transaction for a preview — every tally above
        # is already final, so a rollback yields exact counts and zero
        # writes.
        raise DB::Rollback.new if dry_run
      end

      # Defer warnings until after the commit so they don't appear ahead of
      # an error from the transaction itself.
      skipped_messages.each { |msg| Doma::Logger.warn msg }

      # The same path listed twice is still one clone.
      Result.new(added + updated, skipped, mode == Mode::Replace, added, updated, clonable.to_a)
    end

    # Exports normally contain one tag per value. Keep the legacy
    # comma-separated case and its warning order for older snapshots.
    private def each_tag(raw : String, path : String, messages : Array(String), &)
      if raw.includes?(',')
        # Collect every rename warning before validation can skip the row.
        parts = raw.split(',').map! { |part| legacy_tag(part, path, messages) }
        parts.each { |tag| yield Doma::Validator.tag!(tag) unless tag.empty? }
      else
        tag = legacy_tag(raw, path, messages)
        yield Doma::Validator.tag!(tag) unless tag.empty?
      end
    end

    # nil (permanent) beats any TTL; otherwise the later deadline wins.
    private def longer_ttl(a : Int64?, b : Int64?) : Int64?
      a && b ? Math.max(a, b) : nil
    end

    # v0.1–v0.2.0 accepted empty segments (`work/`, `a//b`); such tags
    # can still sit in an upgraded DB and its exports. Normalize them so
    # restoring that backup doesn't skip the whole directory.
    private def legacy_tag(raw : String, path : String, messages : Array(String)) : String
      stripped = raw.strip
      return stripped unless stripped.ends_with?('/') || stripped.includes?("//")
      fixed = stripped.squeeze('/').rstrip('/')
      return stripped if fixed.empty?
      messages << "import: renamed legacy tag '#{stripped}' to '#{fixed}' on #{path}"
      fixed
    end
  end
end
