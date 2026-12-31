require "./errors"
require "./validator"

module Doma
  # Strict glob matcher for tag patterns passed to `-t` and `run <tag>`.
  #
  # SQLite's GLOB operator (which the database queries use as a permissive
  # prefilter) treats `*` as "match any chars including `/`", which means
  # `-t 'a/*'` matches `a/b/c/d/e/f`. That diverges from shell glob
  # intuition: in zsh/bash a single `*` does not cross `/`, and `**` does.
  # We re-impose those semantics in Crystal so the SQL prefilter is just
  # a coarse net and the final answer is what users expect.
  #
  # Rules:
  #   `**`  →  match anything, including `/`
  #   `*`   →  match anything *except* `/`
  #   `?`   →  match exactly one character, not `/`
  #   other →  literal match
  module TagGlob
    extend self

    # Matcher memo keyed by the raw glob pattern. A single
    # `doma run 'work/*' -- …` (or `list -t 'proj/*'`) calls `match?` once
    # per tag per directory, all with the *same* pattern; without this
    # cache each call recompiles an identical regex. Trim between
    # finder edits so even a long selector list compiles once per pass.
    private CACHE_LIMIT = 128
    private record Prefix, text : String, recursive : Bool do
      def matches?(name : String) : Bool
        name.starts_with?(text) && !name.byte_index(recursive ? '\n' : '/', text.bytesize)
      end
    end

    @@matchers = {} of String => (Regex | Prefix)

    # Comfortably above any real tag glob (`work/**`, `proj-*`, …) but far
    # below the point where a translated pattern's chain of `.*`/`[^/]*`
    # tokens makes PCRE2's JIT compiler choke — verified empirically
    # around ~4500 chained star-tokens (tens of thousands of compiled
    # chars). Past that, `Regex.new` doesn't raise a catchable timeout —
    # it raises a raw `ArgumentError` ("Regex JIT compile error: -68")
    # that only the CLI's generic top-level handler catches, surfacing
    # as an opaque "internal error" instead of a clean rejection. Reject
    # early with a real validation error instead.
    MAX_PATTERN_LEN = 256

    # True when `s` carries a glob metacharacter (`*` or `?`) and so needs
    # GLOB matching rather than plain equality. Centralizes the check that
    # list/run/status and the SQL prefilter each spelled out inline.
    def pattern?(s : String) : Bool
      s.includes?('*') || s.includes?('?')
    end

    # True when `name` matches `pattern` under the strict semantics.
    # Plain (no glob char) patterns short-circuit to equality so the
    # common case stays cheap.
    def match?(pattern : String, name : String) : Bool
      return pattern == name unless pattern?(pattern)
      matcher(pattern).matches?(name)
    end

    # True when `tags` has a match for every include pattern and none for
    # any exclude pattern — the gate behind `-t`/`-x` and the TUI's
    # `tag:` / `-tag:` tokens.
    def satisfy?(tags : Array(String), includes : Array(String), excludes : Array(String), any_tags : Set(String)? = nil) : Bool
      (!any_tags || any_tags.empty? || tags.any? { |tag| any_tags.includes?(tag) }) &&
        includes.all? { |pattern| matches_any?(pattern, tags) } &&
        excludes.none? { |pattern| matches_any?(pattern, tags) }
    end

    private def matches_any?(pattern : String, tags : Array(String)) : Bool
      return false if tags.empty?
      return tags.includes?(pattern) unless pattern?(pattern)
      regex = matcher(pattern)
      tags.any? { |tag| regex.matches?(tag) }
    end

    # A malformed exclusion would silently include the paths it meant
    # to remove. Check the stored tag alphabet plus the wildcard syntax.
    def validate_selector!(pattern : String) : Nil
      unless pattern?(pattern)
        Validator.tag!(pattern)
        return
      end
      if !pattern.matches?(/\A[A-Za-z0-9*?][A-Za-z0-9_.+*?:\/-]*\z/) || pattern.ends_with?('/') || pattern.includes?("//")
        raise ValidationError.new("invalid tag glob '#{pattern}' (use *, ** or ?)")
      end
      validate!(pattern)
    end

    def validate!(pattern : String) : Nil
      matcher(pattern) if pattern?(pattern)
    end

    # Memoized compile — see `compile_matcher` for the translation. The
    # pattern mapping is pure, so caching by pattern string is safe.
    private def matcher(pattern : String) : Regex | Prefix
      @@matchers[pattern] ||= compile_matcher(pattern)
    end

    def trim_cache : Nil
      @@matchers.clear if @@matchers.size > CACHE_LIMIT
    end

    # Trailing stars use a literal prefix. Other globs use a regex. The alternation tries `**`
    # before `*` so it isn't split into two single-`*` tokens; literal
    # runs go through `Regex.escape`. Anchored on both ends — globs are
    # whole-string matches.
    private def compile_matcher(pattern : String) : Regex | Prefix
      if pattern.size > MAX_PATTERN_LEN
        raise Doma::ValidationError.new(
          "tag pattern is too long (#{pattern.size} chars, max #{MAX_PATTERN_LEN})"
        )
      end
      if pattern.ends_with?('*')
        recursive = pattern.ends_with?("**")
        prefix = recursive ? pattern.rchop("**") : pattern.rchop
        return Prefix.new(prefix, recursive) unless pattern?(prefix)
      end
      body = pattern.gsub(/\*\*|[*?]|[^*?]+/) do |m|
        case m
        when "**" then ".*"
        when "*"  then "[^/]*"
        when "?"  then "[^/]"
        else           Regex.escape(m)
        end
      end
      Regex.new("\\A#{body}\\z")
    end
  end
end
