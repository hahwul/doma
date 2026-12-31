# Read paths for the Database: listing/searching directories, resolving
# short-id prefixes and tag globs, hydrating per-entry TTLs, and the
# stats roll-up. All of these are pure reads — no method here mutates
# state. Row→Entry mapping and the SQL-shaping helpers they share live
# at the bottom of the file.
class Doma::Database
  # ---------- Queries ----------

  alias TagSelector = String | Array(String)

  enum SortBy
    Path
    Recent # most-recently-used first
  end

  def empty? : Bool
    @db.scalar("SELECT EXISTS(SELECT 1 FROM directories)").as(Int64).zero?
  end

  def directories(tag : String? = nil, *, sort : SortBy = SortBy::Path, include_expired : Bool = false) : Array(Entry)
    entries = [] of Entry
    each_directory(tag, sort: sort, include_expired: include_expired) { |entry| entries << entry }
    entries
  end

  # Narrow to unique directory ids before collecting their tags. A glob
  # matching several tags must only hydrate each directory once.
  def each_directory(tag : TagSelector? = nil, *, sort : SortBy = SortBy::Path, include_expired : Bool = false, paths : Set(String)? = nil, any_tags : Set(String)? = nil, &)
    tag_select = include_expired ? TAGS_GROUP_CONCAT_ALL : TAGS_GROUP_CONCAT_ACTIVE
    scope, args = directory_scope(tag, include_expired, paths, any_tags)
    @db.query_each(<<-SQL, args: args) do |row|
      SELECT #{ENTRY_COLUMNS}, #{tag_select}
      FROM directories d
      #{scope}
      #{order_clause(sort)}
      SQL
      yield build_entry(row.read(*ENTRY_ROW))
    end
  end

  # Search and noninteractive selection never display IDs or dates.
  def each_search_row(selector, sort, include_expired, any_tags, *, order_tags = true, &)
    tag_select = include_expired ? TAGS_GROUP_CONCAT_ALL : TAGS_GROUP_CONCAT_ACTIVE
    scope, args = directory_scope(selector, include_expired, nil, any_tags)
    @db.query_each("SELECT d.path, d.basename, #{tag_select} FROM directories d #{scope} #{order_clause(sort)}", args: args) do |row|
      path, base, joined = row.read(String, String, String?)
      yield build_entry({0_i64, "", path, base, 0_i64, 0_i64, joined}, order_tags)
    end
  end

  # A broad OR group can cost more to materialize than a full listing.
  # Probe only the tag index, stopping at a fixed number of bindings.
  # The estimate only selects a plan. Even a zero estimate must run the
  # real query, since another shell may commit between the two reads.
  private def sparse_tags?(names : Array(String)) : Bool
    @db.query_one?(<<-SQL, args: names, as: Int64).nil?
      SELECT 1 FROM directory_tags
      WHERE tag_id IN (SELECT id FROM tags WHERE name IN (#{Sql.placeholders_for(names.size)}))
      LIMIT 1 OFFSET 4096
      SQL
  end

  # CLI callers recheck every selector against each complete entry.
  # Use one small mandatory set as a prefilter, falling back to the
  # original first pattern for broad filters. Bound the number of probes
  # even for huge selector lists. A retry list already has a path index.
  private def directory_scope(selector : TagSelector?, include_expired : Bool, paths : Set(String)?, any_tags = nil)
    tag = selector.is_a?(Array) ? selector.first? : selector
    unless paths
      if any_tags && 0 < any_tags.size < Sql::MAX_BINDS && sparse_tags?(any_tags.to_a)
        return literal_scope([] of String, [] of String, include_expired, any_tags)
      end
      if selector.is_a?(Array) && selector.size > 1
        small = selector.each.first(4).find { |name| !TagGlob.pattern?(name) && sparse_tags?([name]) }
        if !small && selector.size == 2 && selector.none? { |name| TagGlob.pattern?(name) }
          return literal_scope(selector, [] of String, include_expired, Set(String).new, probe: false)
        end
        tag = small || tag
      end
    end
    if tag && !paths && !TagGlob.pattern?(tag)
      return literal_scope([tag], [] of String, include_expired, Set(String).new)
    end
    return {"WHERE 0", [] of String} if paths && paths.empty?
    args = tag ? [tag] : [] of String
    scope = ""
    if tag
      op = TagGlob.pattern?(tag) ? "GLOB" : "="
      expiry = include_expired ? "" : " AND #{NOT_EXPIRED_DT}"
      # A short retry list should probe only those directories, even
      # when the tag belongs to the entire catalog.
      scope = paths ? "WHERE EXISTS (SELECT 1" : "WHERE d.id IN (SELECT dt.directory_id"
      scope += " FROM directory_tags dt JOIN tags t ON t.id = dt.tag_id WHERE "
      scope += "dt.directory_id = d.id AND " if paths
      scope += "t.name #{op} ?#{expiry})"
    end
    if paths
      scope += tag ? " AND " : "WHERE "
      scope += "d.path IN (#{Sql.placeholders_for(paths.size)})"
      args.concat(paths)
    end
    {scope, args}
  end

  # Keep the count and the winning path in the same SQLite snapshot.
  def first_and_count(sort : SortBy)
    @db.query_one(<<-SQL, as: {String?, Int64})
      SELECT (SELECT d.path FROM directories d #{order_clause(sort)} LIMIT 1),
             (SELECT COUNT(*) FROM directories)
      SQL
  end

  # In auto mode an ambiguous set never emits a choice, so its
  # ordering is immaterial. For path order MIN also resolves ties.
  def first_path_and_count(includes, excludes, include_expired, any_tags)
    scope, args = literal_scope(includes, excludes, include_expired, any_tags)
    @db.query_one("SELECT MIN(d.path), COUNT(*) FROM directories d #{scope}", args: args, as: {String?, Int64})
  end

  # A single exact tag cannot duplicate paths. Join it directly to
  # avoid building a temporary ID set for this common pipeline.
  def each_path(tag : String?, sort : SortBy, include_expired : Bool, *, first_only : Bool = false, &)
    if tag && TagGlob.pattern?(tag)
      return each_glob_path(tag, sort, include_expired) do |path|
        yield path
        break if first_only
      end
    end
    scope = if tag
              expiry = include_expired ? "" : " AND #{NOT_EXPIRED_DT}"
              "JOIN directory_tags dt ON dt.directory_id = d.id " \
              "JOIN tags t ON t.id = dt.tag_id WHERE t.name = ?#{expiry}"
            else
              ""
            end
    limit = first_only ? " LIMIT 1" : ""
    @db.query_each("SELECT d.path FROM directories d #{scope} #{order_clause(sort)}#{limit}", args: tag ? [tag] : nil) do |row|
      yield row.read(String)
    end
  end

  # Read only matching associations, then enforce the slash rules
  # SQLite GLOB lacks. Paths are unique and contiguous in both orders.
  private def each_glob_path(tag : String, sort : SortBy, include_expired : Bool, &)
    TagGlob.validate!(tag)
    expiry = include_expired ? "" : " AND #{NOT_EXPIRED_DT}"
    emitted = nil
    @db.query_each(<<-SQL, tag) do |row|
      SELECT d.id, t.name, d.path FROM directories d
      JOIN directory_tags dt ON dt.directory_id = d.id
      JOIN tags t ON t.id = dt.tag_id
      WHERE t.name GLOB ?#{expiry}
      #{order_clause(sort)}
      SQL
      id = row.read(Int64)
      next if id == emitted || !TagGlob.match?(tag, row.read(String))
      emitted = id
      yield row.read(String)
    end
  end

  # A grouped path appears exactly once under its earliest visible tag.
  # Keep untagged and fully expired paths in the final group.
  def each_grouped_path(include_expired : Bool, includes = [] of String, excludes = [] of String, *, any_tags = Set(String).new, &)
    scope, args = literal_scope(includes, excludes, include_expired, any_tags)
    expiry = include_expired ? "" : " AND #{NOT_EXPIRED_DT}"
    # A scalar minimum avoids grouping the entire join. SQLite sorts
    # blobs after every text value, so X'' puts untagged rows last.
    @db.query_each(<<-SQL, args: args) do |row|
      SELECT d.path FROM directories d
      #{scope}
      ORDER BY COALESCE((
        SELECT MIN(t.name) FROM directory_tags dt JOIN tags t ON t.id = dt.tag_id
        WHERE dt.directory_id = d.id#{expiry}
      ), X''), d.path
      SQL
      yield row.read(String)
    end
  end

  # The directory/tag pair is unique, so matching N distinct includes
  # requires N live associations. Exclusions reject any match. The
  # non-null directory_id makes NOT IN safe even for untagged paths.
  def each_path(includes : Array(String), excludes : Array(String), sort : SortBy, include_expired : Bool, *, first_only : Bool = false, any_tags = Set(String).new, &)
    if any_tags.empty? && excludes.empty? && includes.size <= 1
      return each_path(includes.first?, sort, include_expired, first_only: first_only) { |path| yield path }
    end

    scope, args = literal_scope(includes, excludes, include_expired, any_tags)
    limit = first_only ? " LIMIT 1" : ""
    @db.query_each("SELECT d.path FROM directories d #{scope} #{order_clause(sort)}#{limit}", args: args) do |row|
      yield row.read(String)
    end
  end

  record PinTarget, id : Int64, path : String

  def pin_targets(includes, excludes) : Array(PinTarget)
    scope, args = literal_scope(includes, excludes, false, Set(String).new)
    @db.query_all("SELECT d.id, d.path FROM directories d #{scope} ORDER BY d.path", args: args) do |row|
      PinTarget.new(row.read(Int64), row.read(String))
    end
  end

  private def literal_scope(includes, excludes, include_expired, any_tags, *, probe = true)
    tags = includes.size > 1 ? includes.uniq : includes
    # SQLite commonly drives the join from the first binding. Prefer
    # the smaller set when just one of the two tags is widespread.
    if probe && tags.size == 2 && !sparse_tags?([tags.first]) && sparse_tags?([tags.last])
      tags.reverse!
    end
    expiry = include_expired ? "" : " AND #{NOT_EXPIRED_DT}"
    predicates = [] of String
    joins = ""
    # The unique (directory_id, tag_id) key makes each literal join
    # one-to-one. Keep large intersections on the grouped plan so the
    # number of tables never approaches SQLite's join limit.
    if tags.size <= 2
      tags.size.times do |i|
        binding = "binding#{i}"
        live = include_expired ? "" : " AND (#{binding}.expires_at IS NULL OR #{binding}.expires_at > #{NOW_EPOCH})"
        joins += " JOIN directory_tags #{binding} ON #{binding}.directory_id = d.id " \
                 "AND #{binding}.tag_id = (SELECT id FROM tags WHERE name = ?)#{live}"
      end
    else
      group = " GROUP BY dt.directory_id HAVING COUNT(*) = #{tags.size}"
      predicates << "d.id IN (SELECT dt.directory_id FROM directory_tags dt JOIN tags t ON t.id = dt.tag_id " \
                    "WHERE t.name IN (#{Sql.placeholders_for(tags.size)})#{expiry}#{group})"
    end
    unless excludes.empty?
      predicates << "d.id NOT IN (SELECT dt.directory_id FROM directory_tags dt JOIN tags t ON t.id = dt.tag_id " \
                    "WHERE t.name IN (#{Sql.placeholders_for(excludes.size)})#{expiry})"
    end
    args = excludes.empty? && any_tags.empty? ? tags : tags + excludes
    unless any_tags.empty?
      predicates << "d.id IN (SELECT dt.directory_id FROM directory_tags dt JOIN tags t ON t.id = dt.tag_id " \
                    "WHERE t.name IN (#{Sql.placeholders_for(any_tags.size)})#{expiry})"
      args.concat(any_tags)
    end
    scope = predicates.empty? ? "" : "WHERE #{predicates.join(" AND ")}"
    {joins + " " + scope, args}
  end

  # Include lapsed tags so the caller can derive both the visible rows and
  # the expiry footer from the same snapshot. IN prevents duplicate rows
  # when a glob matches more than one tag on the same directory.
  def each_listing(tag : TagSelector? = nil, sort : SortBy = SortBy::Path, *, paths : Set(String)? = nil, active_at : Int64? = nil, any_tags : Set(String)? = nil, &)
    # Leave a bind for the cutoff even with a full retry set.
    scope, args = directory_scope(tag, true, paths, any_tags)
    if active_at && args.size == Sql::MAX_BINDS
      return each_tagged_entry(@db, scope, args, order_clause(sort)) { |entry| yield entry.active_at(active_at) }
    end
    # An unfiltered scan can already follow the path or recency index.
    unless scope.empty?
      return each_compact_listing(scope, args, sort, active_at) { |entry| yield entry }
    end
    each_tagged_entry(@db, scope, args, order_clause(sort), active_at) { |entry| yield entry }
  end

  # Keep repeated directory columns out of the SQLite sorter. Like
  # TAGS_GROUP_CONCAT_ACTIVE, use separators outside the tag alphabet.
  # The optional record separator introduces the signed epoch.
  private def each_compact_listing(scope, args, sort, active_at, &)
    expiry = active_at ? " AND (dt.expires_at IS NULL OR dt.expires_at > ?)" : ""
    bindings = active_at ? [active_at] + args : args
    @db.query_each(<<-SQL, args: bindings) do |row|
      SELECT #{ENTRY_COLUMNS}, (
        SELECT GROUP_CONCAT(CASE WHEN dt.expires_at IS NULL THEN t.name
          ELSE t.name || X'1e' || dt.expires_at END, X'1f')
        FROM directory_tags dt JOIN tags t ON t.id = dt.tag_id
        WHERE dt.directory_id = d.id#{expiry}
      )
      FROM directories d #{scope} #{order_clause(sort)}
      SQL
      fields = row.read(*ENTRY_ROW)
      unless fields.last.try(&.includes?('\u001e'))
        yield build_entry(fields)
        next
      end
      id, short_id, path, base, created, used, joined = fields
      tags = [] of String
      deadlines = nil
      if joined
        start = 0
        while start < joined.bytesize
          stop = joined.byte_index('\u001f', start) || joined.bytesize
          item = joined.to_slice[start, stop - start]
          if split = item.index(0x1e_u8)
            name = joined.byte_slice(start, split)
            deadline = start + split + 1
            (deadlines ||= {} of String => Int64)[name] = joined.byte_slice(deadline, stop - deadline).to_i64
            tags << name
          else
            tags << joined.byte_slice(start, stop - start)
          end
          start = stop + 1
        end
      end
      yield Entry.new(id, short_id, path, base, tags, created, used, Entry.sort_tags!(tags, deadlines))
    end
  end

  # Read the directory columns just once per group. The two LEFT JOINs
  # preserve untagged paths. The same reader runs inside the deletion
  # transaction to capture the exact tags and TTLs sent to the trash.
  private def each_tagged_entry(source, scope, args, order, active_at : Int64? = nil, &)
    current = nil
    expiry_filter = active_at ? " AND (dt.expires_at IS NULL OR dt.expires_at > ?)" : ""
    bindings = active_at ? [active_at] + args : args
    source.query_each(<<-SQL, args: bindings) do |row|
      SELECT d.id, t.name, dt.expires_at, d.short_id, d.path, d.basename, d.created_at, d.last_used_at
      FROM directories d
      LEFT JOIN directory_tags dt ON dt.directory_id = d.id#{expiry_filter}
      LEFT JOIN tags t ON t.id = dt.tag_id
      #{scope}
      #{order}
      SQL
      id, tag, expiry = row.read(Int64, String?, Int64?)
      entry = current
      unless entry && entry.id == id
        yield sort_tags(entry) if entry
        short_id, path, base, created, used = row.read(String, String, String, Int64, Int64)
        entry = Entry.new(id, short_id, path, base, [] of String, created, used)
      end
      if tag
        entry.tags << tag
        (entry.expirations ||= {} of String => Int64)[tag] = expiry if expiry
      end
      current = entry
    end
    current.try { |entry| yield sort_tags(entry) }
  end

  # Sort one directory at a time. Adding t.name to ORDER BY makes
  # SQLite sort repeated directory metadata for every association.
  private def sort_tags(entry : Entry) : Entry
    entry.expirations = Entry.sort_tags!(entry.tags, entry.expirations)
    entry
  end

  # A single SQLite statement gives export a consistent view of tags
  # and deadlines even when another shell re-tags a directory mid-read.
  # Filter on the join so untagged and fully expired paths survive.
  def each_snapshot_row(tag : TagSelector? = nil, *, ordered_tags : Bool = true, &)
    # Use the tag index to narrow candidates before decoding every path.
    # The join below applies one cutoff to all tags, including this one.
    scope, args = directory_scope(tag, true, nil)
    # The path order keeps each directory contiguous. Decode its strings
    # just once, even if it carries many tags.
    previous_id = nil
    path = basename = ""
    @db.query_each(<<-SQL, args: [Time.utc.to_unix] + args) do |row|
      SELECT d.id, t.name, dt.expires_at, d.path, d.basename
      FROM directories d
      LEFT JOIN directory_tags dt ON dt.directory_id = d.id
        AND (dt.expires_at IS NULL OR dt.expires_at > ?)
      LEFT JOIN tags t ON t.id = dt.tag_id
      #{scope}
      ORDER BY d.path#{ordered_tags ? ", t.name" : ""}
      SQL
      id, tag, expiry = row.read(Int64, String?, Int64?)
      if id != previous_id
        path, basename = row.read(String, String)
        previous_id = id
      end
      yield({path, basename, tag, expiry})
    end
  end

  record TagSummary, name : String, count : Int64

  # "Name tags": a tag on exactly one directory that is just that
  # directory's (sanitized) basename — what `--auto-tag` produces. They
  # alias one path rather than group a set, so overview listings hide them.
  def name_tags : Set(String)
    names = Set(String).new
    each_tag_summary(check_name: true) { |tag, is_name| names << tag.name if is_name }
    names
  end

  # The expiry range probe runs once per statement. If no association
  # has lapsed, count from the tag index without visiting the table.
  private HAS_EXPIRED = "EXISTS (SELECT 1 FROM directory_tags WHERE expires_at <= #{NOW_EPOCH})"
  private LIVE_COUNT  = <<-SQL
    CASE WHEN #{HAS_EXPIRED} THEN
      (SELECT COUNT(*) FROM directory_tags dt WHERE dt.tag_id = t.id AND #{NOT_EXPIRED_DT})
    ELSE
      (SELECT COUNT(*) FROM directory_tags dt WHERE dt.tag_id = t.id)
    END
    SQL

  # In the singleton case the one active binding identifies the
  # basename. Keep its lookup in the same snapshot as the count.
  def each_tag_summary(*, check_name : Bool = false, &)
    if check_name
      sql = <<-SQL
        SELECT name, cnt, CASE WHEN cnt = 1 THEN (
          SELECT d.basename FROM directory_tags dt
          JOIN directories d ON d.id = dt.directory_id
          WHERE dt.tag_id = counted.id AND #{NOT_EXPIRED_DT}
        ) END
        FROM (SELECT t.id, t.name, #{LIVE_COUNT} AS cnt FROM tags t LIMIT -1) counted
        ORDER BY name
        SQL
    else
      sql = "SELECT t.name, #{LIVE_COUNT}, NULL FROM tags t ORDER BY t.name"
    end
    @db.query_each(sql) do |row|
      name, count, base = row.read(String, Int64, String?)
      next if count.zero?
      yield TagSummary.new(name, count), !base.nil? && Validator.sanitize_tag(base) == name
    end
  end

  def all_tags : Array(TagSummary)
    tags = [] of TagSummary
    each_tag_summary { |tag| tags << tag }
    tags
  end

  # Completion needs active names, not counts. Stop at the first live
  # association for each tag and walk the name index in output order.
  private ACTIVE_TAG = <<-SQL
    CASE WHEN #{HAS_EXPIRED} THEN
      EXISTS (SELECT 1 FROM directory_tags dt WHERE dt.tag_id = t.id AND #{NOT_EXPIRED_DT})
    ELSE
      EXISTS (SELECT 1 FROM directory_tags dt WHERE dt.tag_id = t.id)
    END
    SQL

  def each_active_tag_name(&)
    @db.query_each("SELECT t.name FROM tags t WHERE #{ACTIVE_TAG} ORDER BY t.name") do |row|
      yield row.read(String)
    end
  end

  private record Candidates, source : DB::Database | DB::Connection, sql : String, args : Array(String)? = nil do
    include Enumerable(String)

    def each(&)
      source.query_each(sql, args: args) { |row| yield row.read(String) }
    end
  end

  def tag_hint(name : String)
    return if name.empty? || TagGlob.pattern?(name)
    unless name.includes?('/')
      # Slash and zero are adjacent in SQLite's binary collation.
      children = Candidates.new(@db, "SELECT name FROM tags WHERE name >= ? AND name < ? ORDER BY name", ["#{name}/", "#{name}0"])
      if hint = Suggester.child_hint(name, children)
        return hint
      end
    end
    Suggester.hint_for(name, Candidates.new(@db, "SELECT name FROM tags"))
  end

  def path_hint(path : String, source = @db)
    Suggester.hint_for(path, Candidates.new(source, "SELECT path FROM directories"))
  end

  def path_registered?(path : String) : Bool
    !@db.query_one?("SELECT 1 FROM directories WHERE path = ?", path, as: Int64).nil?
  end

  def tag_exists?(name : String) : Bool
    !@db.query_one?("SELECT 1 FROM tags WHERE name = ?", name, as: Int64).nil?
  end

  # Returns just the tag names — used by the Suggester to build "did
  # you mean …?" hints without round-tripping through TagSummary.
  def tag_names : Array(String)
    @db.query_all("SELECT name FROM tags ORDER BY name", as: String)
  end

  # Include all associations and their deadlines in a single read.
  def find_entry(path : String, *, connection : DB::Connection? = nil) : Entry?
    each_tagged_entry(connection || @db, "WHERE d.path = ?", [path], "ORDER BY d.id") { |entry| return entry }
    nil
  end

  # Generated IDs are lowercase hex. GLOB can seek into their binary
  # index, whereas SQLite's default case-insensitive LIKE scans it.
  # Resolution only needs the first path and the IDs for ambiguity.
  def each_short_id_match(prefix : String, &)
    first = true
    @db.query_each("SELECT short_id, path FROM directories WHERE short_id GLOB ? ORDER BY short_id", "#{prefix.downcase}*") do |row|
      yield row.read(String), first ? row.read(String) : nil
      first = false
    end
  end

  # Full entries for callers that also need the active tags.
  def directories_by_short_id_prefix(prefix : String) : Array(Entry)
    # Preserve LIKE for legacy mixed-case IDs and escaped prefixes.
    @db.query_all(<<-SQL, "#{prefix}%") do |row|
      SELECT #{ENTRY_COLUMNS}, #{TAGS_GROUP_CONCAT_ACTIVE}
      FROM directories d
      WHERE d.short_id LIKE ? ESCAPE '\\'
      ORDER BY d.short_id
      SQL
      build_entry(row.read(*ENTRY_ROW))
    end
  end

  # Count lapsed associations, optionally scoped to the given directories.
  def expired_tag_count(ids : Array(Int64)? = nil) : Int64
    return @db.scalar("SELECT COUNT(*) FROM directory_tags WHERE #{IS_EXPIRED}").as(Int64) unless ids

    # A repeated id must count only once, even across batch boundaries.
    now = Time.utc.to_unix
    count = 0_i64
    Sql.each_batch(ids.size < Sql::MAX_BINDS ? ids : ids.uniq, fixed: 1) do |batch|
      count += @db.scalar(
        "SELECT COUNT(*) FROM directory_tags WHERE expires_at <= ? " \
        "AND directory_id IN (#{Sql.placeholders_for(batch.size)})",
        now, args: batch
      ).as(Int64)
    end
    count
  end

  # Substring search across path, basename, and tag name. Returns
  # deduped entries in `sort` order (path by default).
  #
  # Matched in Crystal, not SQL LIKE: LIKE only folds ASCII case and
  # never normalizes, so an NFD-stored path (what macOS hands back for
  # Hangul/accents) missed an NFC-typed query. NFC + downcase both
  # sides, same as `TUI::Query.contains`.
  #
  # A path / basename hit works regardless of tag expiry; a tag-name
  # hit only counts for tags `directories` returns, i.e. active ones
  # unless `include_expired` — so `-t TAG --include-expired <query>`
  # honors the flag end-to-end.
  def search(query : String, *, tag : String? = nil, sort : SortBy = SortBy::Path, include_expired : Bool = false) : Array(Entry)
    matches = [] of Entry
    each_search_match(query, tag: tag, sort: sort, include_expired: include_expired) { |entry| matches << entry }
    matches
  end

  def each_search_match(query : String, *, tag : String? = nil, sort : SortBy = SortBy::Path, include_expired : Bool = false, &)
    term = Entry.search_text(query)
    each_directory(tag, sort: sort, include_expired: include_expired) do |entry|
      yield entry if entry.matches_query?(term)
    end
  end

  # Include lapsed deadlines when inspecting or trashing a directory.
  def tag_expirations(directory_id : Int64, *, include_past : Bool = false) : Hash(String, Int64)
    deadlines = {} of String => Int64
    condition = include_past ? "IS NOT NULL" : "> #{NOW_EPOCH}"
    @db.query_each(<<-SQL, directory_id) do |row|
      SELECT t.name, dt.expires_at FROM directory_tags dt
      JOIN tags t ON t.id = dt.tag_id
      WHERE dt.directory_id = ? AND dt.expires_at #{condition}
      ORDER BY t.name
      SQL
      name, at = row.read(String, Int64)
      deadlines[name] = at
    end
    deadlines
  end

  # Use one cutoff for all batches. Each directory belongs to one batch,
  # so ordering by name keeps its JSON output stable.
  def tag_expirations_bulk(ids : Array(Int64), *, include_past : Bool = false) : Hash(Int64, Hash(String, Int64))
    result = {} of Int64 => Hash(String, Int64)
    return result if ids.empty?
    cutoff = include_past ? nil : Time.utc.to_unix
    if ids.size >= Sql::MAX_BINDS
      # A negative probe is itself a complete answer at this instant.
      return result unless @db.query_one?("SELECT 1 FROM directory_tags WHERE expires_at IS NOT NULL LIMIT 1", as: Int64)
    end
    Sql.each_batch(ids.size < Sql::MAX_BINDS ? ids : ids.uniq, fixed: 1) do |batch|
      @db.query_each(
        "SELECT dt.directory_id, t.name, dt.expires_at FROM directory_tags dt " \
        "INNER JOIN tags t ON t.id = dt.tag_id " \
        "WHERE dt.expires_at IS NOT NULL AND (?1 IS NULL OR dt.expires_at > ?1) " \
        "AND dt.directory_id IN (#{Sql.placeholders_for(batch.size)}) " \
        "ORDER BY t.name",
        cutoff, args: batch
      ) do |row|
        dir_id, name, exp = row.read(Int64, String, Int64)
        (result[dir_id] ||= {} of String => Int64)[name] = exp
      end
    end
    result
  end

  record Stats,
    total_directories : Int64,
    total_tags : Int64,
    top_tags : Array(TagSummary),
    recent : Array(NamedTuple(path: String, created_at: Int64)),
    most_used : Array(NamedTuple(path: String, last_used_at: Int64))

  # Keep both totals on the same snapshot. Only tags with a live
  # association contribute to the headline count.
  def totals : {Int64, Int64}
    @db.query_one(
      "SELECT (SELECT COUNT(*) FROM directories), (SELECT COUNT(*) FROM tags t WHERE #{ACTIVE_TAG})",
      as: {Int64, Int64}
    )
  end

  def stats(top_n : Int32 = 10, recent_n : Int32 = 5, used_n : Int32 = 5, *, group_prefix : Bool = false) : Stats
    total_dirs, total_tags = totals

    top = top_n.zero? ? [] of TagSummary : ranked_tags(top_n, group_prefix)
    recent = recent_n.zero? ? [] of NamedTuple(path: String, created_at: Int64) : @db.query_all(
      <<-SQL, recent_n, as: {path: String, created_at: Int64}
        SELECT path, created_at
        FROM directories
        ORDER BY created_at DESC, path ASC
        LIMIT ?
        SQL
    )

    # Filter out never-used rows (last_used_at = 0) so a fresh DB
    # doesn't show a meaningless "Most used" section listing things
    # the user has never actually opened.
    most_used = used_n.zero? ? [] of NamedTuple(path: String, last_used_at: Int64) : @db.query_all(
      <<-SQL, used_n, as: {path: String, last_used_at: Int64}
        SELECT path, last_used_at
        FROM directories
        WHERE last_used_at > 0
        ORDER BY last_used_at DESC, path ASC
        LIMIT ?
        SQL
    )

    Stats.new(total_dirs, total_tags, top, recent, most_used)
  end

  private def ranked_tags(top_n, group_prefix)
    # Count live bindings per tag first. Prefix rollups must happen
    # before LIMIT, and a bare tag stays separate from its descendants.
    # LIMIT -1 prevents SQLite from flattening this subquery and
    # repeating the correlated counts for the filter and the sort.
    counts = <<-SQL
      SELECT tag, cnt FROM (
        SELECT t.name AS tag, #{LIVE_COUNT} AS cnt FROM tags t LIMIT -1
      ) WHERE cnt > 0
      SQL
    if group_prefix
      counts = <<-SQL
        SELECT CASE WHEN instr(tag, '/') = 0 THEN tag
                    ELSE substr(tag, 1, instr(tag, '/')) || '*' END AS tag_group,
               SUM(cnt) AS cnt
        FROM (#{counts})
        GROUP BY tag_group
        SQL
    end
    @db.query_all("#{counts} ORDER BY cnt DESC, 1 ASC LIMIT ?", top_n) do |row|
      TagSummary.new(row.read(String), row.read(Int64))
    end
  end

  # ------------------------------------------------------------------
  # Row-mapping and SQL-shaping helpers shared by the query methods
  # above (and, for `build_entry`, by anything that hydrates an Entry
  # from the standard GROUP_CONCAT column shape).
  # ------------------------------------------------------------------

  private def order_clause(sort : SortBy) : String
    case sort
    in SortBy::Path   then "ORDER BY d.path"
    in SortBy::Recent then "ORDER BY d.last_used_at DESC, d.path ASC"
    end
  end

  private def build_entry(row : EntryRow, order_tags = true) : Entry
    id, short_id, path, basename, created_at, last_used_at, joined = row
    tags = if !joined || joined.empty?
             [] of String
           elsif joined.includes?('\u001f')
             names = joined.split('\u001f', remove_empty: true)
             order_tags ? names.sort! : names
           else
             [joined]
           end
    Entry.new(id, short_id, path, basename, tags, created_at, last_used_at)
  end
end
