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
    def remove!(db : Doma::Database, candidates : Array(Doma::Entry) | Array(Doma::Database::RemovalTarget), *, missing_only : Bool = false, prune : Bool = true)
      return [] of Doma::Entry if candidates.empty?
      with_lock do
        prune_expired! if prune
        previous = Journal.current(db)
        begin
          removed = db.remove_selected!(candidates, missing_only: missing_only) do |selected, cnn|
            now = Time.utc.to_unix
            append do |io, size, separator|
              Journal.new(previous, offset: size).prepare(cnn)
              io << '\n' if separator
              selected.each { |info| write_entry(io, snapshot(info, now)) }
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
        prune_expired! if prune
        append do |io, _, separator|
          io << '\n' if separator
          additions.each { |addition| write_entry(io, addition) }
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

    # Sort outside the lock. A stable descending sort after reversal
    # puts later appends first when several deletions share a second.
    def entries(*, prune : Bool = true) : Array(Entry)
      ordered = true
      kept = with_lock(read_only: !prune) do
        cutoff = Time.utc.to_unix - DEFAULT_RETENTION_SECONDS
        expired = false
        result = [] of Entry
        each_entry do |entry|
          if entry.deleted_at >= cutoff
            ordered = false if !result.empty? && result.last.deleted_at > entry.deleted_at
            result << entry
          else
            expired = true
          end
        end
        rewrite!(result) if prune && expired
        result
      end
      kept.reverse!
      return kept if ordered
      kept.sort! { |a, b| b.deleted_at <=> a.deleted_at }
    end

    # A bare restore needs just the newest recoverable entry. Equal
    # timestamps prefer the last append, even in an out-of-order file.
    def newest : Entry?
      with_lock do
        cutoff = Time.utc.to_unix - DEFAULT_RETENTION_SECONDS
        expired = false
        latest = nil
        each_entry do |entry|
          if entry.deleted_at < cutoff
            expired = true
          elsif !(prior = latest) || entry.deleted_at >= prior.deleted_at
            latest = entry
          end
        end
        remove_by_age!(...cutoff) if expired
        latest
      end
    end

    def find_by_path(path : String) : Entry?
      latest = nil
      each_recoverable do |entry|
        next unless entry.path == path
        # The file can be out of order. On ties the last append wins.
        next if (previous = latest) && previous.deleted_at > entry.deleted_at
        latest = entry
      end
      latest
    end

    def find_by_short_id(prefix : String) : Entry?
      match = nil
      hits = [] of Tuple(Int64, String)
      each_recoverable do |entry|
        next unless entry.short_id.starts_with?(prefix)
        match = entry
        hits << {entry.deleted_at, entry.short_id}
      end
      return match if hits.size <= 1

      # An ambiguous prefix needs only the IDs in listing order.
      hits.reverse!.sort! { |a, b| b[0] <=> a[0] }
      list = hits.join(", ", &.[1])
      raise Doma::ValidationError.new(
        "short_id prefix '#{prefix}' is ambiguous (matches: #{list})"
      )
    end

    # Restore a trashed entry back into the database. Returns true when
    # the tags were merged into an already-registered row, false on a
    # fresh insert. Raises ConflictError when the path already exists
    # and `merge` is false; with `merge: true` it folds the trashed tags
    # into the live row (like `move`'s collision path).
    def restore!(db : Doma::Database, entry : Entry, *, merge : Bool = false) : Bool
      with_lock do
        span, count = locate_last { |candidate| candidate == entry }
        unless span && entry.deleted_at >= Time.utc.to_unix - DEFAULT_RETENTION_SECONDS
          raise NotFoundError.new("trash entry is no longer available: #{entry.path}")
        end
        journal = Journal.new(Journal.current(db), restored: entry, count: count)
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
            inserted = cnn.exec(
              "INSERT INTO directories (path, basename, short_id, created_at, last_used_at) " \
              "VALUES (?, ?, ?, ?, ?)",
              entry.path, entry.basename, entry.short_id, entry.created_at || now, entry.last_used_at
            )
            raise ConflictError.new("could not restore #{entry.path}") unless inserted.rows_affected == 1
            inserted.last_insert_id
          end

          db.attach_tags_tx(cnn, directory_id, entry.tags, now, keep_existing: true) do |tag|
            entry.expirations[tag]?
          end
          journal.prepare(cnn)
        end

        remove_record!(span, count)
        File.delete(Journal.path)
        merged
      end
    end

    # Interactive callers release the lock while prompting and later
    # pass this exact snapshot to empty!, including duplicate records.
    def purge_count(older_seconds : Int64?) : Int32
      count = 0
      each_recoverable(older_seconds) { count += 1 }
      count
    end

    def purge_targets(older_seconds : Int64?) : Array(Entry)
      targets = [] of Entry
      each_recoverable(older_seconds) { |entry| targets << entry }
      targets
    end

    # With prior consent, select and purge under a single lock. As in
    # the prompt, only recoverable entries contribute to the count.
    def purge_recoverable!(older_seconds : Int64?) : Int32
      with_lock { remove_by_age!(recoverable_window(older_seconds)) }
    end

    def empty!(*, older_seconds : Int64? = nil, only : Array(Entry)? = nil) : Int32
      with_lock do
        unless targets = only
          before = older_seconds.try { |age| Time.utc.to_unix - age }
          return remove_by_age!(...before)
        end

        remaining = targets.tally
        # Track matched offsets under the lock, never the unrelated
        # snapshots. A second pass preserves unknown fields in survivors.
        offsets = Set(Int64).new
        kept = false
        each_entry do |entry, _, offset|
          count = remaining[entry]? || 0
          if count > 0
            remaining[entry] = count - 1
            offsets << offset
          else
            kept = true
          end
        end
        return 0 if offsets.empty?
        if kept
          AtomicFile.write(file_path) do |io|
            each_entry { |_, line, offset| io.puts line unless offsets.includes?(offset) }
          end
        else
          File.delete?(file_path)
        end
        offsets.size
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

    private def recoverable_window(older_seconds : Int64?)
      now = Time.utc.to_unix
      (now - DEFAULT_RETENTION_SECONDS)...older_seconds.try { |age| now - age }
    end

    private def each_recoverable(older_seconds : Int64? = nil, &)
      with_lock(read_only: true) do
        window = recoverable_window(older_seconds)
        each_entry { |entry| yield entry if window.includes?(entry.deleted_at) }
      end
    end

    private def prune_expired!
      cutoff = Time.utc.to_unix - DEFAULT_RETENTION_SECONDS
      remove_by_age!(...cutoff)
    end

    # Count valid entries for the recovery journal, but locate the
    # last match by byte offset so unrelated records need no storage.
    private def locate_last(&)
      span = nil
      count = 0
      each_entry do |entry, line, offset|
        count += 1
        span = offset...(offset + line.bytesize) if yield entry
      end
      {span, count}
    end

    # The same lock covers the scan and replacement. Copy both sides
    # verbatim, including fields written by newer versions.
    private def remove_record!(span : Range(Int64, Int64), count : Int32)
      path = file_path
      return File.delete?(path) if count == 1
      AtomicFile.write(path) do |output|
        File.open(path) do |source|
          size = source.size
          if size < span.end || IO.copy(source, output, span.begin) != span.begin
            raise ConfigError.new("trash changed during rewrite")
          end
          source.seek(span.end)
          unless IO.copy(source, output) == size - span.end
            raise ConfigError.new("trash changed during rewrite")
          end
        end
      end
    end

    # Caller holds the trash lock. Keep parser errors separate from
    # errors in the consumer, especially during an atomic rewrite.
    private def each_entry(&)
      path = file_path
      return unless File.exists?(path)
      offset = 0_i64
      File.each_line(path, chomp: false) do |line|
        start = offset
        offset += line.bytesize
        next if line.blank?
        entry = begin
          Entry.from_json(line)
        rescue JSON::Error
          Doma::Logger.debug "trash: skipping malformed line in #{path}"
          next
        end
        yield entry, line, start
      end
    end

    # Count first so a no-op never writes and a full purge just unlinks.
    # Only a partial purge needs a second pass. Keep the same cutoffs and
    # lock across both passes, copying surviving JSONL records verbatim.
    private def remove_by_age!(window : Range) : Int32
      removed = 0
      kept = false
      each_entry do |entry|
        if window.includes?(entry.deleted_at)
          removed += 1
        else
          kept = true
        end
      end
      return 0 if removed == 0

      if kept
        AtomicFile.write(file_path) do |io|
          each_entry do |entry, line|
            io.puts line unless window.includes?(entry.deleted_at)
          end
        end
      else
        File.delete?(file_path)
      end
      removed
    end

    private def write_entry(io : IO, entry : Entry)
      entry.to_json(io)
      io.puts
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
        entries.each { |e| write_entry(io, e) }
      end
    end

    # Removes at most one matching line: two `rm`s of the same path in
    # the same second write identical lines, and the loser's `discard!`
    # must not take the winner's snapshot with it.
    private def remove_from_file!(target : Entry)
      span, count = locate_last do |e|
        e.deleted_at == target.deleted_at && e.short_id == target.short_id && e.path == target.path
      end
      remove_record!(span, count) if span
    end
  end
end
