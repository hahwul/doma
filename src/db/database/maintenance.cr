# Maintenance paths for the Database: detecting and sweeping dead paths,
# pruning expired tag associations, removing explicit id sets, and the
# shared orphan-tag cleanup that every destructive write funnels through.
class Doma::Database
  # ---------- Maintenance ----------

  # Doctor only reports a count. A path-only scan can use the
  # covering path index and retain no entries.
  def dead_path_count : Int64
    count = 0_i64
    @db.query_each("SELECT path FROM directories") do |row|
      count += 1 if missing_directory?(row.read(String))
    end
    count
  end

  # Callers that need Entry values get directory metadata but no tags.
  # Prune selects narrower identities through missing_targets below.
  def dead_paths : Array(Entry)
    missing = [] of Entry
    @db.query_each("SELECT path, id, short_id, basename FROM directories") do |row|
      path = row.read(String)
      next unless missing_directory?(path)
      id, short_id, basename = row.read(Int64, String, String)
      missing << Entry.new(id, short_id, path, basename, [] of String)
    end
    missing
  end

  # (path, tag) pair that was pruned. Surfaced by `prune --expired` so
  # the user sees what disappeared instead of just a count.
  record ExpiredAssoc, path : String, tag : String

  # Removes every directory_tags row whose TTL has elapsed. Returns
  # the (path, tag) pairs that were dropped. The size of the returned
  # array is what previous callers used as the count, so call sites
  # asking "how many did we prune?" can still use `result.size`. Empty
  # tags from `tags` table get garbage-collected too via the orphan
  # cleanup.
  def prune_expired! : Array(ExpiredAssoc)
    removed = [] of ExpiredAssoc
    # One clock read shared by the SELECT and the DELETE: with
    # `strftime('%s','now')` in each, a row expiring on the second that
    # ticks between them would be deleted without being reported.
    now = Time.utc.to_unix
    @db.transaction do |tx|
      cnn = tx.connection
      # Capture the (path, tag) pairs *before* the DELETE so we can
      # report what was swept. Deferring this to after the DELETE
      # would lose them; the JOIN is cheap because the WHERE filters
      # to already-expired rows only.
      previous_id = nil
      path = ""
      cnn.query_each(<<-SQL, now) do |row|
        SELECT d.id, t.name, d.path
        FROM directory_tags dt
        INNER JOIN directories d ON d.id = dt.directory_id
        INNER JOIN tags t ON t.id = dt.tag_id
        WHERE dt.expires_at IS NOT NULL AND dt.expires_at <= ?
        ORDER BY d.path, t.name
        SQL
        id, tag = row.read(Int64, String)
        path = row.read(String) if previous_id != id
        previous_id = id
        removed << ExpiredAssoc.new(path, tag)
      end
      next if removed.empty?

      delete_expired_tx(cnn, now)
    end
    removed
  end

  def prune_expired_silently! : Nil
    transaction { |cnn| delete_expired_tx(cnn, Time.utc.to_unix) }
  end

  private def delete_expired_tx(cnn : DB::Connection, now : Int64)
    result = cnn.exec("DELETE FROM directory_tags WHERE expires_at IS NOT NULL AND expires_at <= ?", now)
    cleanup_orphans_tx(cnn) if result.rows_affected > 0
  end

  # The actual trash snapshot is read under the writer lock. Selection
  # needs just enough to recognize the same registration at that point.
  record RemovalTarget, id : Int64, path : String, short_id : String

  def missing_targets : Array(RemovalTarget)
    missing = [] of RemovalTarget
    @db.query_each("SELECT path, id, short_id FROM directories") do |row|
      path = row.read(String)
      next unless missing_directory?(path)
      missing << RemovalTarget.new(row.read(Int64), path, row.read(String))
    end
    missing
  end

  def removal_target(path : String) : RemovalTarget?
    if pair = @db.query_one?("SELECT id, short_id FROM directories WHERE path = ?", path, as: {Int64, String})
      RemovalTarget.new(pair[0], path, pair[1])
    end
  end

  # Batch exact lookups without changing argument order. A miss makes
  # the CLI fall back to individual alias and short ID resolution.
  def removal_targets(paths : Array(String)) : Array(RemovalTarget)?
    candidates = Array(RemovalTarget).new(paths.size)
    Sql.each_batch(paths) do |batch|
      by_path = Hash(String, RemovalTarget).new(initial_capacity: batch.size)
      @db.query_each("SELECT id, path, short_id FROM directories WHERE path IN (#{Sql.placeholders_for(batch.size)})", args: batch) do |row|
        id, path, short_id = row.read(Int64, String, String)
        by_path[path] = RemovalTarget.new(id, path, short_id)
      end
      return unless by_path.size == batch.size
      batch.each { |path| candidates << by_path[path] }
    end
    candidates
  end

  # Permanent removal needs the same identity and disk rechecks as
  # trash, but can skip all tag and deadline reads. Keep the original
  # order and only retain a batch of current identities at a time.
  def remove_permanently!(candidates : Array(RemovalTarget), *, missing_only : Bool) : Array(RemovalTarget)
    selected = Array(RemovalTarget).new(candidates.size)
    return selected if candidates.empty?
    transaction do |cnn|
      Sql.each_batch(candidates) do |batch|
        ids = batch.map(&.id)
        current = Hash(Int64, RemovalTarget).new(initial_capacity: batch.size)
        cnn.query_each("SELECT id, path, short_id FROM directories WHERE id IN (#{Sql.placeholders_for(ids.size)})", args: ids) do |row|
          id, path, short_id = row.read(Int64, String, String)
          current[id] = RemovalTarget.new(id, path, short_id)
        end
        batch.each do |target|
          next unless current[target.id]? == target
          next if missing_only && !missing_directory?(target.path)
          selected << target
        end
      end
      delete_selected_tx(cnn, selected)
    end
    selected
  end

  # Revalidate the identity under BEGIN IMMEDIATE. A concurrent move keeps
  # the id, and replacing a registration can reuse its path. Neither is the
  # row the caller selected. Never wait for the trash lock inside this block.
  def remove_selected!(candidates : Array(Entry) | Array(RemovalTarget), *, missing_only : Bool, &) : Array(Entry)
    selected = Array(Entry).new(candidates.size)
    return selected if candidates.empty?
    transaction do |cnn|
      seen = Set(Int64).new if candidates.size > Sql::MAX_BINDS
      Sql.each_batch(candidates) do |targets|
        expected = targets.to_h { |e| {e.id, {e.path, e.short_id}} }
        batch = expected.keys
        if ids = seen
          batch.select! { |id| ids.add?(id) }
          next if batch.empty?
        end
        scope = "WHERE d.id IN (#{Sql.placeholders_for(batch.size)})"
        # Preserve argv order across the SQL lookup. Bare trash restore
        # must undo the last argument even when it has the lowest row id.
        by_id = Hash(Int64, Entry).new(initial_capacity: batch.size)
        each_tagged_entry(cnn, scope, batch, "ORDER BY d.id") do |entry|
          next unless expected[entry.id] == {entry.path, entry.short_id}
          next if missing_only && !missing_directory?(entry.path)
          by_id[entry.id] = entry
        end
        batch.each { |id| by_id[id]?.try { |entry| selected << entry } }
      end
      next if selected.empty?
      yield selected, cnn
      delete_selected_tx(cnn, selected)
    end
    selected
  end

  private def delete_selected_tx(cnn, selected)
    count = 0
    Sql.each_batch(selected) do |batch|
      count += delete_batch_tx(cnn, batch.map(&.id))
    end
    cleanup_orphans_tx(cnn) if count > 0
    raise ConflictError.new("could not remove every selected directory") unless count == selected.size
  end

  private def missing_directory?(path : String) : Bool
    !Dir.exists?(path)
  rescue File::Error
    false
  end

  # Low-level removal for callers that explicitly intend to remove by id.
  def remove_ids!(ids : Array(Int64)) : Int32
    return 0 if ids.empty?
    removed = 0
    transaction { |cnn| removed = remove_ids_tx(cnn, ids) }
    removed
  end

  private def delete_batch_tx(cnn, ids)
    placeholders = Sql.placeholders_for(ids.size)
    cnn.exec("DELETE FROM directories WHERE id IN (#{placeholders})", args: ids).rows_affected.to_i
  end

  private def remove_ids_tx(cnn : DB::Connection, ids : Array(Int64)) : Int32
    removed = 0
    Sql.each_batch(ids) do |batch|
      removed += delete_batch_tx(cnn, batch)
    end
    cleanup_orphans_tx(cnn) if removed > 0
    removed
  end

  # tag_id is NOT NULL. Without DISTINCT SQLite can use its index
  # directly, or build the lookup once on older unindexed databases.
  private def cleanup_orphans_tx(cnn : DB::Connection)
    cnn.exec(
      "DELETE FROM tags WHERE id NOT IN (SELECT tag_id FROM directory_tags)"
    )
  end
end
