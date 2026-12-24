require "../models/entry"
require "../utils/tag_glob"
require "./fuzzy"

module Doma
  module TUI
    # Parses the search box into a structured query, then filters and ranks
    # the in-memory entry set. Both halves are pure (no terminal, no DB) so
    # they're unit-testable — see `spec/tui_query_spec.cr`.
    #
    # Grammar (whitespace-separated tokens):
    #   tag:PATTERN    entry must have a tag matching PATTERN (glob via
    #                  TagGlob); repeatable → AND
    #   -tag:PATTERN   entry must NOT have any tag matching PATTERN
    #   !tag:PATTERN   alias for -tag:
    #   id:PREFIX      entry.short_id must start with PREFIX (case-insensitive)
    #   path:TERM      fuzzy term over the full path, no basename weighting
    #   TERM           bare fuzzy term over the path (basename-weighted)
    #
    # Tag / id tokens are gates (they don't contribute to the score); each
    # fuzzy term must match (AND) and their scores sum.
    module Query
      extend self

      record Term, text : String, path_only : Bool
      record Parsed,
        tag_includes : Array(String),
        tag_excludes : Array(String),
        id_prefixes : Array(String),
        terms : Array(Term)

      record Scored, entry : Entry, score : Int32, positions : Array(Int32)

      def parse(raw : String) : Parsed
        tag_includes = [] of String
        tag_excludes = [] of String
        id_prefixes = [] of String
        terms = [] of Term

        raw.unicode_normalize(:nfc).split.each do |tok|
          if v = strip_prefix(tok, "tag:")
            tag_includes << v unless v.empty?
          elsif v = strip_prefix(tok, "-tag:") || strip_prefix(tok, "!tag:")
            tag_excludes << v unless v.empty?
          elsif v = strip_prefix(tok, "id:")
            id_prefixes << v.downcase unless v.empty?
          elsif v = strip_prefix(tok, "path:")
            terms << Term.new(v, path_only: true) unless v.empty?
          else
            terms << Term.new(tok, path_only: false)
          end
        end

        Parsed.new(tag_includes, tag_excludes, id_prefixes, terms)
      end

      # Filters `entries` by the parsed gates and fuzzy terms, returning the
      # survivors sorted by score (desc) with a *stable* tiebreak on the input
      # order — so an empty query preserves the caller's ordering (recency).
      def filter(entries : Array(Entry), parsed : Parsed) : Array(Scored)
        patterns = parsed.terms.map { |term| Fuzzy::Pattern.new(term.text, basename_bonus: !term.path_only) }
        scored = [] of Scored

        entries.each do |entry|
          next unless TagGlob.satisfy?(entry.tags, parsed.tag_includes, parsed.tag_excludes)
          next unless id_satisfy?(entry, parsed)

          if result = score_entry(entry, patterns)
            scored << result
          end
        end

        # With only gates every score is zero. Otherwise sort stably in
        # place so equal scores keep their incoming recency order.
        scored.sort! { |a, b| b.score <=> a.score } unless patterns.empty?
        scored
      end

      # Case-insensitive substring match on the path or the `#tag` list —
      # the plain `list --pick --query Q` prefilter, which also has to work
      # without a terminal (`--first`). Keeps input order.
      def contains(entries : Array(Entry), query : String) : Array(Entry)
        return entries if query.empty?
        # NFC both sides: macOS paths come back decomposed (NFD), typed
        # queries composed, and the two never compare equal otherwise.
        q = query.unicode_normalize(:nfc).downcase
        entries.select { |entry| contains?(entry, q) }
      end

      # A query can span the separator between displayed tags. Only
      # build that display string when a space or '#' could matter.
      def contains?(entry : Entry, normalized : String) : Bool
        return true if entry.path.unicode_normalize(:nfc).downcase.includes?(normalized)
        if normalized.includes?(' ') || normalized.includes?('#')
          entry.tags.join(' ') { |t| "##{t}" }.unicode_normalize(:nfc).downcase.includes?(normalized)
        else
          entry.tags.any?(&.unicode_normalize(:nfc).downcase.includes?(normalized))
        end
      end

      private def score_entry(entry : Entry, patterns : Array(Fuzzy::Pattern)) : Scored?
        return Scored.new(entry, 0, [] of Int32) if patterns.empty?

        # Match the same NFC path the TUI draws, including on macOS.
        path = entry.path.unicode_normalize(:nfc)
        first = patterns.first.score(path)
        return unless first

        # One term already has sorted, distinct positions. Reuse its array
        # and only merge highlights when there are additional terms.
        total = first.score
        positions = first.positions
        (1...patterns.size).each do |i|
          match = patterns[i].score(path)
          return unless match
          total += match.score
          positions.concat(match.positions)
        end
        positions.uniq!.sort! if patterns.size > 1
        Scored.new(entry, total, positions)
      end

      private def strip_prefix(token : String, prefix : String) : String?
        token.starts_with?(prefix) ? token[prefix.size..] : nil
      end

      private def id_satisfy?(entry : Entry, parsed : Parsed) : Bool
        parsed.id_prefixes.all? { |prefix| entry.short_id.downcase.starts_with?(prefix) }
      end
    end
  end
end
