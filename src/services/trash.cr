require "file_utils"
require "json"
require "../db/database"
require "./trash_journal"
require "../utils/atomic_file"
require "../utils/config"
require "../utils/errors"
require "../utils/logger"

module Doma
  # Soft-delete recovery store. `rm` writes a snapshot of the entry here
  # before dropping it from sqlite; `doma trash restore` reads it back
  # and re-inserts. The format is JSONL because:
  #   - a malformed record can be skipped without hiding the rest
  #   - a user can `cat`/`grep` it without tooling
  #   - migrations are unnecessary — older lines are still valid JSON
  module Trash
    extend self

    # Default retention. Issue #5 picked 7d as the recovery window.
    DEFAULT_RETENTION_SECONDS = 7_i64 * 86_400_i64

    # Per-line record. JSON keys are intentionally explicit so future
    # fields can be added without breaking older readers.
    struct Entry
      include JSON::Serializable

      property deleted_at : Int64
      property short_id : String
      property path : String
      property basename : String
      property last_used_at : Int64
      property tags : Array(String)
      # tag_name => unix epoch. Restore re-applies these so a tagged
      # `--ttl 7d` entry comes back with the original deadline (not a
      # fresh 7-day clock).
      property expirations : Hash(String, Int64)
      # nil for entries trashed before this field existed; restore then
      # falls back to "now".
      property created_at : Int64?

      def initialize(@deleted_at, @short_id, @path, @basename,
                     @last_used_at, @tags, @expirations, @created_at = nil)
      end

      # 7-char display form of the short id — what `trash list` prints
      # and what restore hints reference.
      def display_id : String
        short_id[0..6]
      end
    end

    # Canonical "it's recoverable" hint attached to errors by add/rm/
    # info when the input matches a trashed entry. One format so the
    # restore incantation can't drift between commands.
    def restore_hint(entry : Entry) : String
      "in trash (#{entry.path}). Restore: doma trash restore #{entry.display_id}"
    end

    def file_path : String
      File.join(Doma::Config.home, "trash.jsonl")
    end

    def snapshot(db : Doma::Database, abs_path : String) : Entry?
      db.find_entry(abs_path).try { |info| snapshot(info, Time.utc.to_unix) }
    end

    private def snapshot(info : Doma::Entry, now : Int64) : Entry
      Entry.new(now, info.short_id, info.path, info.basename, info.last_used_at, info.tags,
        info.expirations || {} of String => Int64, info.created_at)
    end

    # Match restore's lock order (trash first, then SQLite). Keep the
    # lock through commit so nobody else can append or consume these
    # snapshots before we know the transaction succeeded.
    def remove!(db : Doma::Database, candidates : Array(Doma::Entry), *, missing_only : Bool = false, prune : Bool = true)
      return candidates if candidates.empty?
      with_lock do
        recoverable_entries(prune: true) if prune
        previous = Journal.current(db)
        begin
          removed = db.remove_selected!(candidates, missing_only: missing_only) do |selected, cnn|
            now = Time.utc.to_unix
            append do |io, size, separator|
              Journal.new(previous, offset: size).prepare(cnn)
              io << '\n' if separator
              selected.each { |info| io.puts snapshot(info, now).to_json }
            end
          end
        rescue ex
          recover!(db) if File.exists?(Journal.path)
          raise ex
        end
        File.delete?(Journal.path)
        removed
      end
    end

    def add!(entry : Entry | Array(Entry), *, prune : Bool = true)
      additions = entry.is_a?(Entry) ? [entry] : entry
      return if additions.empty?
      with_lock do
        recoverable_entries(prune: true) if prune
        append do |io, _, separator|
          io << '\n' if separator
          additions.each { |addition| io.puts addition.to_json }
        end
      end
    end

    private def append(&)
      File.open(file_path, "a+", perm: 0o600) do |io|
        size = io.size
        separator = size > 0 && io.seek(-1, IO::Seek::End) { io.read_byte != 0x0a }
        yield io, size, separator
        io.flush
        io.fsync
      end
    end

    # All currently-recoverable entries (newest first). Lazy-prunes
    # anything older than the retention window so the file doesn't grow
    # unbounded — done here, on `empty`, and on `add!` so housekeeping
    # is never a separate user step.
    def entries(*, prune : Bool = true) : Array(Entry)
      with_lock(read_only: !prune) do
        # Newest first. `deleted_at` has 1-second granularity, so two
        # deletions in the same second tie; the file is written
        # chronologically, so reversing first and relying on `sort_by!`
        # being stable puts the later append (the more recent deletion)
        # first — "undo the latest" (bare `trash restore`) depends on it.
        recoverable_entries(prune).reverse.sort_by! { |e| -e.deleted_at }
      end
    end

    # Most-recent trash entry for a canonical path, or nil if there
    # isn't one. The same path can land in trash repeatedly (rm → add →
    # rm), so we return the freshest snapshot — that's what `info`
    # surfaces to the user as "in trash". `entries` is already
    # newest-first by `deleted_at`, so a `find` here picks the right one.
    def find_by_path(path : String) : Entry?
      entries(prune: false).find { |e| e.path == path }
    end

    # Resolve a short_id (full or unique prefix) to a trash entry. The
    # CLI mirrors `rm`/`trash restore`'s prefix resolution so the same
    # 7-char id works across the suite.
    def find_by_short_id(prefix : String) : Entry?
      hits = entries(prune: false).select(&.short_id.starts_with?(prefix))
      case hits.size
      when 0 then nil
      when 1 then hits.first
      else
        list = hits.map(&.short_id).join(", ")
        raise Doma::ValidationError.new(
          "short_id prefix '#{prefix}' is ambiguous (matches: #{list})"
        )
      end
    end

    # Restore a trashed entry back into the database. Returns true when
    # the tags were merged into an already-registered row, false on a
    # fresh insert. Raises ConflictError when the path already exists
    # and `merge` is false; with `merge: true` it folds the trashed tags
    # into the live row (like `move`'s collision path).
    def restore!(db : Doma::Database, entry : Entry, *, merge : Bool = false) : Bool
      with_lock do
        remaining = read_all
        index = remaining.rindex(entry)
        unless index && entry.deleted_at >= Time.utc.to_unix - DEFAULT_RETENTION_SECONDS
          raise NotFoundError.new("trash entry is no longer available: #{entry.path}")
        end
        journal = Journal.new(Journal.current(db), restored: entry, count: remaining.size)
        now = Time.utc.to_unix
        merged = false
        db.transaction do |cnn|
          # Resolve `existing` inside the transaction: `db.transaction`
          # takes the write lock up front (`BEGIN IMMEDIATE`, see
          # database.cr), so no other writer can slip in between this
          # SELECT and the INSERT below. `UNIQUE(path)` stays as the
          # backstop.
          existing = cnn.query_one?(
            "SELECT id FROM directories WHERE path = ?", entry.path, as: Int64
          )

          if existing && !merge
            raise Doma::ConflictError.new(
              "path already registered: #{entry.path} (use --merge to combine tags)"
            )
          end

          merged = !existing.nil?
          directory_id : Int64 = existing || begin
            cnn.exec(
              "INSERT INTO directories (path, basename, short_id, created_at, last_used_at) " \
              "VALUES (?, ?, ?, ?, ?)",
              entry.path, entry.basename, entry.short_id, entry.created_at || now, entry.last_used_at
            )
            cnn.scalar("SELECT id FROM directories WHERE path = ?", entry.path).as(Int64)
          end

          db.attach_tags_tx(cnn, directory_id, entry.tags, now, keep_existing: true) do |tag|
            entry.expirations[tag]?
          end
          journal.prepare(cnn)
        end

        remaining.delete_at(index)
        rewrite!(remaining)
        File.delete(Journal.path)
        merged
      end
    end

    # Permanently drop trashed entries, optionally only those older than
    # `older_seconds`, or exactly the `only` set (what the user was shown
    # and confirmed — anything trashed after that survives). Returns the
    # count purged.
    def empty!(*, older_seconds : Int64? = nil, only : Array(Entry)? = nil) : Int32
      with_lock do
        raw = read_all
        return 0 if raw.empty?

        kept, pruned =
          if targets = only
            # Count exact records so a later identical deletion survives.
            remaining = targets.tally
            raw.partition do |e|
              count = remaining[e]? || 0
              remaining[e] = count - 1 if count > 0
              count == 0
            end
          elsif cutoff_age = older_seconds
            cutoff = Time.utc.to_unix - cutoff_age
            raw.partition { |e| e.deleted_at >= cutoff }
          else
            {[] of Entry, raw}
          end

        rewrite!(kept)
        pruned.size
      end
    end

    # Drops one entry — used to undo an `add!` whose row delete then failed.
    def discard!(entry : Entry)
      with_lock { remove_from_file!(entry) }
    end

    # `read_only` callers (pure lookups) fall back to an unlocked read
    # when the lock can't be created (read-only DOMA_HOME); writers get a
    # clean ConfigError instead of a raw File::Error "internal error".
    private def with_lock(*, read_only : Bool = false, &)
      Doma::Config.ensure_home!
      lock_path = File.join(Doma::Config.home, "trash.lock")
      lock_file = begin
        File.open(lock_path, "a", perm: 0o600)
      rescue ex : File::Error
        return yield if read_only && !File.exists?(Journal.path)
        raise Doma::ConfigError.new("cannot use trash in #{Doma::Config.home}: #{ex.message}")
      end
      begin
        lock_file.flock_exclusive
        if File.exists?(Journal.path)
          raise ConfigError.new("pending trash operation needs its original database") unless File.file?(Config.db_path)
          Database.open { |db| recover!(db) }
        end
        yield
      ensure
        lock_file.close
      end
    rescue ex : IO::Error
      raise ConfigError.new("cannot update trash in #{Config.home}: #{ex.message}")
    end

    # ------------------------------------------------------------------
    # Internals
    # ------------------------------------------------------------------

    private def recoverable_entries(prune : Bool) : Array(Entry)
      raw = read_all
      cutoff = Time.utc.to_unix - DEFAULT_RETENTION_SECONDS
      kept = raw.select { |e| e.deleted_at >= cutoff }
      rewrite!(kept) if prune && kept.size != raw.size
      kept
    end

    private def read_all : Array(Entry)
      path = file_path
      return [] of Entry unless File.exists?(path)
      out = [] of Entry
      File.each_line(path) do |line|
        next if line.strip.empty?
        # A truncated or hand-edited line shouldn't take down the whole
        # trash — skip and continue. We can't usefully complain to the
        # user mid-`rm`, so drop the malformed row with only a debug
        # note. (Note the next lazy prune rewrites the file from the
        # parsed set, which erases the bad line permanently — the debug
        # line is the one trace it leaves.)
        begin
          out << Entry.from_json(line)
        rescue JSON::Error
          Doma::Logger.debug "trash: skipping malformed line in #{path}"
          next
        end
      end
      out
    end

    private def rewrite!(entries : Array(Entry))
      path = file_path
      if entries.empty?
        # `File.delete?` returns false (no raise) when another concurrent
        # prune already cleared the trash file out from under us.
        File.delete?(path)
        return
      end
      Doma::Config.ensure_home!
      AtomicFile.write(path) do |io|
        entries.each { |e| io.puts e.to_json }
      end
    end

    # Removes at most one matching line: two `rm`s of the same path in
    # the same second write identical lines, and the loser's `discard!`
    # must not take the winner's snapshot with it.
    private def remove_from_file!(target : Entry)
      remaining = read_all
      i = remaining.rindex do |e|
        e.deleted_at == target.deleted_at && e.short_id == target.short_id && e.path == target.path
      end
      return unless i
      remaining.delete_at(i)
      rewrite!(remaining)
    end
  end
end
