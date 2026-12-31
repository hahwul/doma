module Doma
  struct Entry
    getter id : Int64
    getter short_id : String
    getter path : String
    getter basename : String
    getter tags : Array(String)
    # Present on reads that need the tag deadlines from the same snapshot.
    property expirations : Hash(String, Int64)?
    # Epoch seconds. `last_used_at == 0` is the schema's "never used"
    # sentinel (see `info`'s "last used: never"), and both default to 0
    # for the narrow-column reads that never render them — `dead_paths`
    # deliberately skips these columns to stay cheap at 10k rows.
    getter created_at : Int64
    getter last_used_at : Int64

    def initialize(@id : Int64, @short_id : String, @path : String, @basename : String, @tags : Array(String),
                   @created_at : Int64 = 0_i64, @last_used_at : Int64 = 0_i64, @expirations : Hash(String, Int64)? = nil)
    end

    # Both listings and snapshots group rows by directory. Keep the
    # expiration map in the same order as the visible tags for JSON.
    def self.sort_tags!(tags : Array(String), deadlines : Hash(String, Int64)?) : Hash(String, Int64)?
      # Both row readers insert deadlines in tag encounter order.
      return deadlines if tags.size < 2
      if deadlines && deadlines.size > 1
        return deadlines if (1...tags.size).all? { |i| tags[i - 1] <= tags[i] }
      end
      tags.sort!
      return deadlines unless deadlines && deadlines.size > 1
      ordered = Hash(String, Int64).new(initial_capacity: deadlines.size)
      tags.each { |name| deadlines[name]?.try { |at| ordered[name] = at } }
      ordered
    end

    def active_at(now : Int64) : Entry
      deadlines = @expirations
      return self unless deadlines && deadlines.any? { |_, at| at <= now }
      live = @tags.reject { |tag| deadlines[tag]?.try { |at| at <= now } }
      future = deadlines.select { |_, at| at > now }
      Entry.new(id, short_id, path, basename, live, created_at, last_used_at, future.empty? ? nil : future)
    end

    # Stored paths and tags often already have the form used for
    # substring matching. Keep Unicode normalization and full case
    # mappings for everything outside lower-case ASCII.
    def self.search_text(text : String) : String
      text.each_byte do |byte|
        return text.unicode_normalize(:nfc).downcase if byte >= 128
        if 'A'.ord <= byte <= 'Z'.ord
          return text.ascii_only? ? text.downcase : text.unicode_normalize(:nfc).downcase
        end
      end
      text
    end

    # The caller normalizes the query once per search.
    def matches_query?(normalized : String) : Bool
      Entry.search_text(path).includes?(normalized) ||
        # An ASCII basename at a path boundary was already searched.
        (!(path.ends_with?(basename) && basename.ascii_only?) && Entry.search_text(basename).includes?(normalized)) ||
        tags.any? { |tag| Entry.search_text(tag).includes?(normalized) }
    end
  end
end
