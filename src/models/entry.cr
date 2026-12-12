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

    def active_at(now : Int64) : Entry
      deadlines = @expirations
      return self unless deadlines && deadlines.any? { |_, at| at <= now }
      live = @tags.reject { |tag| deadlines[tag]?.try { |at| at <= now } }
      future = deadlines.select { |_, at| at > now }
      Entry.new(id, short_id, path, basename, live, created_at, last_used_at, future.empty? ? nil : future)
    end

    # The caller normalizes the query once per search.
    def matches_query?(normalized : String) : Bool
      path.unicode_normalize(:nfc).downcase.includes?(normalized) ||
        basename.unicode_normalize(:nfc).downcase.includes?(normalized) ||
        tags.any?(&.unicode_normalize(:nfc).downcase.includes?(normalized))
    end
  end
end
