# Write paths for the Database: registering paths/tags, removing tag
# associations, moving paths, renaming tags, and wholesale clears. Every
# multi-statement write runs inside a transaction so a partial failure
# can never leave dangling tag rows or half-applied edits.
class Doma::Database
  # ---------- Mutations ----------

  # Adds a path with the given tags. The path must already exist on disk
  # unless `validate_path` is false (used by the importer for cross-machine
  # snapshots). Tags are validated and de-duplicated.
  #
  # `expires_at` (unix epoch seconds) sets a per-tag TTL — passed as nil
  # the tags are permanent. Re-tagging *refreshes* the TTL: doing
  # `add . -t bookmark --ttl 7d` again resets the clock.
  def add(path : String, tags : Array(String), *, validate_path : Bool = true, expires_at : Int64? = nil) : Int64
    directory_id = 0_i64
    @db.transaction do |tx|
      directory_id = add_tx(tx.connection, path, tags,
        validate_path: validate_path, expires_at: expires_at)
    end
    directory_id
  end

  # Same as `add`, but operates on an already-open transaction.
  def add_tx(cnn : DB::Connection, path : String, tags : Array(String),
             *, validate_path : Bool = true, expires_at : Int64? = nil) : Int64
    abs = validate_path ? Validator.path!(path) : Validator.canonicalize(path)
    clean_tags = Validator.tags!(tags)
    now = Time.utc.to_unix
    directory_id = upsert_directory_tx(cnn, abs, now)
    attach_tags_tx(cnn, directory_id, clean_tags, now) { expires_at }
    directory_id
  end

  # The caller has canonicalized the path and validated every tag.
  def upsert_directory_tx(cnn : DB::Connection, abs : String, now : Int64) : Int64
    register_directory_tx(cnn, abs, now).first
  end

  # BEGIN IMMEDIATE protects this lookup through insertion. Return the
  # prior membership too so import can count duplicates in one pass.
  def register_directory_tx(cnn : DB::Connection, abs : String, now : Int64) : {Int64, Bool}
    basename = File.basename(abs)
    if existing = cnn.query_one?("SELECT id, basename FROM directories WHERE path = ?", abs, as: {Int64, String})
      id, stored = existing
      cnn.exec("UPDATE directories SET basename = ? WHERE id = ?", basename, id) if stored != basename
      return {id, true}
    end

    {insert_directory_tx(cnn, abs, now, basename).first, false}
  end

  # Caller already checked for an existing path under the writer lock.
  def insert_directory_tx(cnn : DB::Connection, abs : String, now : Int64, basename : String = File.basename(abs)) : {Int64, String}
    short_id = Migrations.generate_short_id(cnn)
    result = cnn.exec(
      "INSERT INTO directories (path, basename, short_id, created_at) VALUES (?, ?, ?, ?)",
      abs, basename, short_id, now
    )
    # An ignored insert leaves last_insert_id pointing at an unrelated row.
    raise ConflictError.new("could not register #{abs}") unless result.rows_affected == 1
    {result.last_insert_id, short_id}
  end

  # Keep every batch in the caller's transaction. Re-tagging refreshes
  # the TTL (including a reset to permanent). Restoring from trash must
  # preserve a live binding even if the snapshot has a different TTL.
  def attach_tags_tx(cnn : DB::Connection, directory_id : Int64, tags : Array(String), now : Int64,
                     *, keep_existing : Bool = false, merge : Bool = false, tag_ids : Hash(String, Int64)? = nil, & : String -> Int64?)
    conflict = if keep_existing
                 "ON CONFLICT(directory_id, tag_id) DO NOTHING"
               elsif merge
                 MERGE_KEEP_LONGER_TTL
               else
                 "ON CONFLICT(directory_id, tag_id) DO UPDATE SET expires_at = excluded.expires_at " \
                 "WHERE directory_tags.expires_at IS NOT excluded.expires_at"
               end
    return if tags.empty?
    if tags.size == 1
      tag = tags.first
      tag_id = tag_ids.try(&.[tag]?) || cnn.query_one?("SELECT id FROM tags WHERE name = ?", tag, as: Int64)
      unless tag_id
        inserted = cnn.exec("INSERT INTO tags (name, created_at) VALUES (?, ?)", tag, now)
        raise ConflictError.new("could not register tag #{tag}") unless inserted.rows_affected == 1
        tag_id = inserted.last_insert_id
      end
      tag_ids[tag] = tag_id if tag_ids && tag_ids.size < Sql::MAX_BINDS
      cnn.exec(<<-SQL, directory_id, tag_id, yield tag)
        INSERT INTO directory_tags (directory_id, tag_id, expires_at)
        VALUES (?, ?, ?)
        #{conflict}
        SQL
      return
    end
    Sql.each_batch(tags, per_row: 2, fixed: 1) do |batch|
      pairs = Sql.placeholders_for(batch.size, "(?, ?)")
      args = Array(DB::Any).new(batch.size * 2 + 1)
      batch.each { |tag| args << tag << now }
      cnn.exec("INSERT OR IGNORE INTO tags (name, created_at) VALUES #{pairs}", args: args)

      # Resolve tag IDs inside the insert. The directory ID is shared
      # across the batch, leaving two binds per association.
      args.clear
      batch.each { |tag| args << tag << yield tag }
      args << directory_id
      cnn.exec(<<-SQL, args: args)
        WITH incoming(name, deadline) AS (VALUES #{pairs})
        INSERT INTO directory_tags (directory_id, tag_id, expires_at)
        SELECT ?, (SELECT id FROM tags WHERE tags.name = incoming.name), deadline
        FROM incoming WHERE true
        #{conflict}
        SQL
    end
  end

  # Selectors can involve slow Git probes, so we select before taking the
  # writer lock. Check both ID and path while inserting to catch moves and
  # re-registrations. A single stale entry rolls back the entire pin.
  def pin(name : String, entries : Array(Entry) | Array(PinTarget), ttl : Int64) : Int64
    name = Validator.tag!(name)
    raise ValidationError.new("cannot pin an empty selection") if entries.empty?
    raise ValidationError.new("duration must be positive") if ttl <= 0
    deadline = 0_i64
    transaction do |cnn|
      now = Time.utc.to_unix
      deadline = now + ttl
      tag = cnn.exec("INSERT INTO tags (name, created_at) VALUES (?, ?) ON CONFLICT(name) DO NOTHING", name, now)
      raise ConflictError.new("tag already exists: #{name}") unless tag.rows_affected == 1

      Sql.each_batch(entries, per_row: 2, fixed: 2) do |batch|
        pairs = Sql.placeholders_for(batch.size, "(?, ?)")
        args = Array(DB::Any).new(batch.size * 2 + 2)
        batch.each { |entry| args << entry.id << entry.path }
        args << tag.last_insert_id << deadline
        inserted = cnn.exec(<<-SQL, args: args)
          WITH selected(id, path) AS (VALUES #{pairs})
          INSERT INTO directory_tags (directory_id, tag_id, expires_at)
          SELECT d.id, ?, ? FROM selected s JOIN directories d ON d.id = s.id AND d.path = s.path
          SQL
        unless inserted.rows_affected == batch.size
          raise ConflictError.new("a selected directory changed during pin, retry the command")
        end
      end
    end
    deadline
  end

  # Run a block inside a single transaction. Used by the importer to
  # group clear + many adds together. The block receives the connection
  # so it can call `*_tx` variants.
  def transaction(&)
    @db.transaction do |tx|
      yield tx.connection
    end
  end

  # Outcome of `remove_tags`. Three states because the CLI surfaces
  # different messages for each:
  #   :not_registered — the path isn't tracked at all
  #   :no_match       — path exists but none of the requested tags were on it
  #   :removed        — at least one tag association was actually deleted
  enum RemoveTagsResult
    NotRegistered
    NoMatch
    Removed
  end

  # The stored key `path` refers to. An input that already names a row
  # verbatim (a short_id-resolved `entry.path`, or a typed path) acts on
  # that row even if a component has since become a symlink — re-running
  # it through `canonicalize` would realpath it onto a *different* row,
  # or onto none. Only a miss falls back to the canonical form.
  def row_path(path : String) : String
    # Same empty-path refusal as `canonicalize`: `expand_home("")` is the cwd.
    raise ValidationError.new("path is empty") if path.empty?
    expanded = Validator.expand_home(path)
    expanded = expanded.rchop('/') unless expanded == "/"
    return expanded if @db.query_one?("SELECT 1 FROM directories WHERE path = ?", expanded, as: Int64)
    Validator.canonicalize_expanded(expanded)
  end

  def remove_tags(path : String, tags : Array(String)) : RemoveTagsResult
    remove_tags_at(row_path(path), tags)
  end

  # The CLI already resolved the stored path. Record only requested
  # bindings, under the same writer lock that protects the deletion.
  def remove_tags_at(abs : String, tags : Array(String), *, report : Set(String)? = nil) : RemoveTagsResult
    result = RemoveTagsResult::NotRegistered
    @db.transaction do |tx|
      cnn = tx.connection
      directory_id = cnn.query_one?("SELECT id FROM directories WHERE path = ?", abs, as: Int64)
      next unless directory_id
      result = RemoveTagsResult::NoMatch

      Sql.each_batch(tags, fixed: 1) do |batch|
        placeholders = Sql.placeholders_for(batch.size)
        if report && batch.size > 1
          cnn.query_each(<<-SQL, directory_id, args: batch) do |row|
            SELECT name FROM tags WHERE EXISTS (
              SELECT 1 FROM directory_tags WHERE directory_id = ? AND tag_id = tags.id
            ) AND name IN (#{placeholders})
            SQL
            report << row.read(String)
          end
        end
        deleted = cnn.exec(
          "DELETE FROM directory_tags WHERE directory_id = ? " \
          "AND tag_id IN (SELECT id FROM tags WHERE name IN (#{placeholders}))",
          directory_id, args: batch
        ).rows_affected
        next if deleted.zero?
        report << batch.first if report && batch.size == 1
        result = RemoveTagsResult::Removed
        # Only names in this batch can have lost their final binding.
        cnn.exec(<<-SQL, args: batch)
          DELETE FROM tags WHERE name IN (#{placeholders})
          AND NOT EXISTS (SELECT 1 FROM directory_tags WHERE tag_id = tags.id)
          SQL
      end
    end
    result
  end

  def remove_path(path : String) : Bool
    abs = row_path(path)
    affected = 0_i64
    @db.transaction do |tx|
      cnn = tx.connection
      affected = cnn.exec("DELETE FROM directories WHERE path = ?", abs).rows_affected
      cleanup_orphans_tx(cnn) if affected > 0
    end
    affected > 0
  end

  # Updates a registered directory's path while keeping its tags. If the
  # destination is already registered, the two entries are merged: tags
  # from `old_path` are added to the destination row and the source row
  # is dropped. Returns one of `:moved`, `:merged`, or raises if either
  # side validates badly.
  def move_path(old_path : String, new_path : String, *, validate_path : Bool = true) : Symbol
    old_abs = row_path(old_path)
    new_abs = Validator.path!(new_path, must_exist: validate_path)
    return :noop if old_abs == new_abs

    result : Symbol = :moved
    @db.transaction do |tx|
      cnn = tx.connection
      old_id = cnn.query_one?("SELECT id FROM directories WHERE path = ?", old_abs, as: Int64)
      unless old_id
        known = cnn.query_all("SELECT path FROM directories", as: String)
        raise NotFoundError.new(
          "path not registered: #{old_abs}",
          hint: Suggester.hint_for(old_abs, known)
        )
      end

      existing_id = cnn.query_one?("SELECT id FROM directories WHERE path = ?", new_abs, as: Int64)
      if existing_id
        # Merge: copy the source's tags onto the destination, then drop
        # the source. Carry each association's `expires_at` so a TTL'd
        # tag isn't silently promoted to permanent (and an already-lapsed
        # one isn't resurrected as permanent — it keeps its past epoch and
        # stays hidden). Per-path collisions keep the more permissive
        # lifetime (see MERGE_KEEP_LONGER_TTL), matching `rename_tag`.
        cnn.exec(
          "INSERT INTO directory_tags (directory_id, tag_id, expires_at) " \
          "SELECT ?, tag_id, expires_at FROM directory_tags WHERE directory_id = ? " \
          "#{MERGE_KEEP_LONGER_TTL}",
          existing_id, old_id
        )
        cnn.exec("DELETE FROM directories WHERE id = ?", old_id)
        result = :merged
      else
        cnn.exec(
          "UPDATE directories SET path = ?, basename = ? WHERE id = ?",
          new_abs, File.basename(new_abs), old_id
        )
      end
      # A move retains every association, including on a merge.
    end
    result
  end

  # Wipes every row, scoped to an existing transaction. Used by
  # `import --replace` so the clear and the re-inserts commit
  # atomically.
  def clear_tx(cnn : DB::Connection)
    cnn.exec("DELETE FROM directory_tags")
    cnn.exec("DELETE FROM directories")
    cnn.exec("DELETE FROM tags")
  end

  # Stamps a directory as just-used. Idempotent on missing paths
  # (silently no-ops) so callers don't need to gate the bump on
  # existence — `cd` still wants to print whatever was selected even
  # if the underlying row got pruned in a parallel session.
  def bump_used!(path : String)
    abs = row_path(path)
    @db.exec(
      "UPDATE directories SET last_used_at = ?1 WHERE path = ?2 AND last_used_at != ?1",
      Time.utc.to_unix, abs
    )
  end

  # Best-effort variant for callers about to print a selection
  # (`list --pick`, the TUI): frecency bookkeeping must never block
  # the actual output, so every failure is swallowed.
  def bump_used_safe(path : String)
    bump_used!(path)
  rescue
  end

  # Renames a tag. If `new_name` already exists, the two are merged:
  # every `directory_tags` row pointing at the old tag is re-pointed
  # at the new one, carrying its `expires_at` along. When a path
  # already had both tags, the merge keeps whichever lifetime is
  # *longer* (NULL/permanent beats any TTL; among two TTLs the later
  # epoch wins) — picking the more permissive duration matches how
  # `add` treats a tagless re-add as "make permanent." Runs in one
  # transaction so a failure can't leave a half-merged tag behind.
  def rename_tag(old_name : String, new_name : String) : Symbol
    # Every other tag-accepting write path (`add -t`, `rm -t`, `mark`,
    # `list -t`) strips whitespace before use, and stored tag names are
    # always pre-stripped on insert — so a stray leading/trailing space
    # here (stray shell quoting, copy-paste) would otherwise silently
    # miss the stored row and surface as a confusing "tag not found".
    old_name = old_name.strip
    cleaned = Validator.tag!(new_name)

    result = :renamed
    @db.transaction do |tx|
      cnn = tx.connection
      # The source name can change while this connection waits for the
      # writer lock. Resolve it only after the transaction starts.
      old_id = cnn.query_one?("SELECT id FROM tags WHERE name = ?", old_name, as: Int64)
      unless old_id
        known = cnn.query_all("SELECT name FROM tags ORDER BY name", as: String)
        raise NotFoundError.new(
          "tag not found: #{old_name}",
          hint: Suggester.hint_for(old_name, known)
        )
      end
      if cleaned == old_name
        result = :noop
        next
      end

      existing = cnn.query_one?("SELECT id FROM tags WHERE name = ?", cleaned, as: Int64)
      if existing
        # Re-point every old-tag row at the new tag, carrying the
        # original `expires_at` so a TTL'd source row doesn't get
        # silently promoted to permanent. Per-path collisions (path
        # already had both tags) keep the more permissive lifetime
        # (see MERGE_KEEP_LONGER_TTL).
        cnn.exec(
          "INSERT INTO directory_tags (directory_id, tag_id, expires_at) " \
          "SELECT directory_id, ?, expires_at FROM directory_tags WHERE tag_id = ? " \
          "#{MERGE_KEEP_LONGER_TTL}",
          existing, old_id
        )
        cnn.exec("DELETE FROM tags WHERE id = ?", old_id)
        result = :merged
      else
        cnn.exec("UPDATE tags SET name = ? WHERE id = ?", cleaned, old_id)
      end
    end
    result
  end
end
