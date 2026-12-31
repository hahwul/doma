require "./errors"

module Doma
  # Boundary validation for user input. Anything that ends up persisted in
  # the database flows through here so the storage layer never sees garbage.
  module Validator
    extend self

    MAX_TAG_LEN  =   64
    MAX_PATH_LEN = 4096

    private def alphanumeric?(c : UInt8) : Bool
      '0'.ord <= c <= '9'.ord || 'A'.ord <= c <= 'Z'.ord || 'a'.ord <= c <= 'z'.ord
    end

    private def tag_byte?(c : UInt8) : Bool
      alphanumeric?(c) || !"_.-+:/".byte_index(c).nil?
    end

    private def valid_spelling?(tag : String) : Bool
      0 < tag.bytesize <= MAX_TAG_LEN && alphanumeric?(tag.byte_at(0)) && tag.each_byte.all? { |c| tag_byte?(c) }
    end

    # Returns the canonicalized tag or raises ValidationError.
    def tag!(raw : String) : String
      validate_tag!(raw.strip)
    end

    private def validate_tag!(cleaned : String) : String
      raise ValidationError.new("tag is empty") if cleaned.empty?
      if cleaned.bytesize > MAX_TAG_LEN
        raise ValidationError.new("tag '#{cleaned}' exceeds #{MAX_TAG_LEN} bytes")
      end
      unless valid_spelling?(cleaned)
        raise ValidationError.new(
          "tag '#{cleaned}' is invalid (allowed: A-Z a-z 0-9 . _ - + : / starting alphanumeric)"
        )
      end
      # `/` is a hierarchy separator (see `tags --tree`), so an empty
      # segment is meaningless and renders as a blank/`/` node in the
      # tree. The spelling check blocks a leading slash (must start
      # alphanumeric); reject the trailing-`/` and doubled-`//` cases too
      # rather than persist a tag the tree view can't display sanely.
      if cleaned.ends_with?('/') || cleaned.includes?("//")
        raise ValidationError.new(
          "tag '#{cleaned}' has an empty path segment (no trailing or doubled '/')"
        )
      end
      cleaned
    end

    # Parse a single `-t`/`--tag` flag value into one or more tag strings.
    # The value may be comma-separated (`-t a,b`), so split, trim, and drop
    # empties — raising a clear error when nothing usable remains (`-t ''`,
    # `-t ','`, `-t '  '`) instead of letting it slip through as a silent
    # no-op tag write that prints a misleading "added (no tags)".
    def split_tag_flag!(raw : String, flag : String = "-t") : Array(String)
      parts = raw.split(',').map!(&.strip).reject!(&.empty?)
      if parts.empty?
        raise ValidationError.new("tag is empty (#{flag} got an empty value)")
      end
      # OptionParser accepts the next switch as a value. In particular,
      # swallowing --dry-run after -x would turn a preview into a write.
      if unexpected = parts.find(&.starts_with?('-'))
        raise ValidationError.new("#{flag} requires a tag, got '#{unexpected}'")
      end
      parts
    end

    def tags!(raw : Enumerable(String)) : Array(String)
      tags = [] of String
      raw.each do |value|
        unless value.includes?(',')
          tag = value.strip
          tags << validate_tag!(tag) unless tag.empty?
          next
        end
        value.split(',') do |part|
          tag = part.strip
          tags << validate_tag!(tag) unless tag.empty?
        end
      end
      tags.uniq!
    end

    # Best-effort coercion of a string into a valid tag — used for *derived*
    # tags (basename, git repo name) where the user didn't choose the value
    # and we'd rather skip silently than break their `add` because their
    # repo happens to be named `.dotfiles`. Returns nil when no salvageable
    # tag can be produced.
    def sanitize_tag(raw : String) : String?
      return if raw.empty?
      # A valid basename needs no substitutions or truncation.
      return raw if valid_spelling?(raw) && !raw.ends_with?('/') && !raw.includes?("//")
      # All accepted characters are ASCII. Discard unsupported bytes
      # and leading punctuation before truncating, coalescing slashes.
      cleaned = String.build(MAX_TAG_LEN) do |io|
        slash = false
        raw.each_byte do |c|
          next unless io.empty? ? alphanumeric?(c) : tag_byte?(c)
          next if slash && c == '/'.ord
          slash = c == '/'.ord
          io.write_byte(c)
          break if io.bytesize == MAX_TAG_LEN
        end
      end
      cleaned = cleaned.rchop('/')
      cleaned unless cleaned.empty?
    end

    # `~`/absolute-aware `File.expand_path` that survives a deleted cwd.
    #
    # `File.expand_path(path, home: true)` evaluates its `dir` default
    # (`Dir.current`) *eagerly*, so it raises "Error getting current
    # directory" even for absolute or `~`-rooted paths that never needed
    # the cwd. That turned a removed cwd into an "internal error:" on every
    # command that opens the DB (`list`, `tags`, `prune`, …) — including the
    # `prune --gone` you'd reach for precisely because a directory vanished.
    #
    # Supply the base explicitly and only touch the cwd when the path is
    # genuinely relative; absolute/`~` paths then resolve without it. When
    # the path *is* relative and the cwd is gone, recast the raw
    # "Error getting current directory" into a ValidationError so `add .`
    # from a deleted directory reads as an actionable message instead of
    # an "internal error:".
    def expand_home(raw : String) : String
      base = cwd_independent?(raw) ? "/" : current_dir_for(raw)
      File.expand_path(raw, base, home: true)
    rescue ex : ValidationError
      raise ex
    rescue ex
      # `home: true` resolves `~` via $HOME; in cron/systemd contexts
      # without it, expansion raises and every command (the default
      # DOMA_HOME is `~/.config/doma`) died with an "internal error".
      raise ValidationError.new(
        "cannot expand path '#{raw}': #{ex.message}",
        hint: "set $HOME, or point DOMA_HOME/DOMA_DB at absolute paths"
      )
    end

    # True when the cwd plays no part in resolving `raw`: an absolute path,
    # or the only `~` form Crystal's `home: true` actually expands (`~` or
    # `~/…`). `~user` is deliberately excluded — Crystal does not do
    # per-user home lookup, so it stays a *relative* segment that must
    # resolve against the cwd, exactly as before this helper existed.
    def cwd_independent?(raw : String) : Bool
      raw.starts_with?('/') || raw == "~" || raw.starts_with?("~/")
    end

    private def current_dir_for(raw : String) : String
      Dir.current
    rescue
      raise ValidationError.new(
        "cannot resolve relative path '#{raw}': the current directory is unavailable (was it deleted?)",
        hint: "cd into an existing directory, or pass an absolute path"
      )
    end

    # Canonicalize a directory path. Pass `must_exist: false` to allow an
    # absent path, such as the destination of a planned move.
    #
    # Leading/trailing spaces are legal in directory names, so the path is
    # used as given (like `canonicalize`); only a blank one is rejected.
    def path!(raw : String, *, must_exist : Bool = true) : String
      raise ValidationError.new("path is empty") if raw.strip.empty?
      abs = canonicalize(raw)
      if abs.bytesize > MAX_PATH_LEN
        raise ValidationError.new("path exceeds #{MAX_PATH_LEN} bytes")
      end
      if (must_exist || File.exists?(abs)) && !directory?(abs)
        raise ValidationError.new("not a directory: #{abs}")
      end
      abs
    end

    # `Dir.exists?` raises (EACCES) under a non-traversable parent instead
    # of returning false; surface that as a per-path ValidationError.
    def directory?(abs : String) : Bool
      Dir.exists?(abs)
    rescue ex : File::Error
      raise ValidationError.new("cannot access #{abs}: #{ex.message}")
    end

    # Canonicalize a path. The single source of truth for path expansion
    # in this codebase — every call site previously used
    # `File.expand_path(path)` which silently leaves `~` literal, which
    # created the `<cwd>/~/...` bug we shipped earlier.
    #
    # When the path exists we resolve symlinks via `File.realpath` so
    # different aliases for the same directory normalize to a single row.
    # When it doesn't (import from another machine, or `move
    # --allow-missing` to a path not yet on disk), we walk up to the
    # closest existing ancestor, realpath that, and re-attach the
    # nonexistent trailing segments. Without that walk, `/tmp/foo`
    # would store as-is for an absent leaf and then collide with
    # `/private/tmp/foo` once the directory is created and re-added,
    # producing two rows for the same physical directory.
    #
    # Trailing slashes are stripped so `/tmp` and `/tmp/` are the same key.
    #
    # An empty string is rejected rather than expanded to the cwd, so an
    # unset `$dir` in `doma rm "$dir"` can't act on the current directory.
    def canonicalize(raw : String) : String
      raise ValidationError.new("path is empty") if raw.empty?
      canonicalize_expanded(expand_home(raw))
    end

    def canonicalize_expanded(expanded : String) : String
      resolved = if File.exists?(expanded)
                   begin
                     File.realpath(expanded)
                   rescue File::Error
                     expanded
                   end
                 else
                   resolve_nonexistent(expanded)
                 end
      strip_trailing_slash(resolved)
    end

    private def resolve_nonexistent(path : String) : String
      # The leaf was already checked. Keep its missing suffix in the
      # expanded path instead of collecting and joining each component.
      current = File.dirname(path)
      until File.exists?(current)
        parent = File.dirname(current)
        return path if parent == current
        current = parent
      end

      real = File.realpath(current)
      return path if real == current
      File.join(real, path.byte_slice(current.bytesize..))
    rescue File::Error
      path
    end

    private def strip_trailing_slash(path : String) : String
      path == "/" ? path : path.rchop('/')
    end
  end
end
