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
        terms : Array(Term) do
        def gated? : Bool
          !tag_includes.empty? || !tag_excludes.empty? || !id_prefixes.empty?
        end
      end

      record Scored, entry : Entry, score : Int32, positions : Array(Int32)

      # Tag and ID filters preserve recency with no highlights. Retain
      # only matching indices and wrap rows as they become visible.
      struct Results
        include Indexable(Scored)
        private record Rank, index : Int32, score : Int32
        @scores : Array(Rank)?
        @patterns : Array(Fuzzy::Pattern)?
        @indices : Array(Int32)?

        def initialize(@entries : Array(Entry), query : String)
          return if query.empty?
          parsed = Query.parse(query)
          if parsed.terms.empty?
            return unless parsed.gated?
            indices = [] of Int32
            Query.each_candidate(@entries, parsed) { |_, i| indices << i }
            @indices = indices
          else
            patterns = Query.patterns_for(parsed)
            @patterns = patterns
            ranks = [] of Rank
            needs_sort = false
            Query.each_candidate(@entries, parsed) do |entry, index|
              if score = Query.score_path(entry.path, patterns, nil)
                needs_sort = true if !ranks.empty? && score > ranks.last.score
                ranks << Rank.new(index, score)
              end
            end
            ranks.sort! { |a, b| b.score <=> a.score } if needs_sort
            @scores = ranks
          end
        end

        def size : Int32
          @scores.try(&.size) || @indices.try(&.size) || @entries.size
        end

        def path_at?(index : Int32) : String?
          return unless 0 <= index < size
          row = @scores.try(&.[index].index) || @indices.try(&.[index]) || index
          @entries[row].path
        end

        def unsafe_fetch(index : Int) : Scored
          if scores = @scores
            rank = scores.unsafe_fetch(index)
            entry = @entries[rank.index]
            positions = [] of Int32
            Query.score_path(entry.path, @patterns.not_nil!, positions)
            Scored.new(entry, rank.score, positions)
          else
            index = @indices.try(&.unsafe_fetch(index)) || index
            Scored.new(@entries.unsafe_fetch(index), 0, [] of Int32)
          end
        end
      end

      def parse(raw : String) : Parsed
        TagGlob.trim_cache
        tag_includes = [] of String
        tag_excludes = [] of String
        id_prefixes = [] of String
        terms = [] of Term

        raw = raw.unicode_normalize(:nfc) unless raw.ascii_only?
        raw.split do |tok|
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

      def patterns_for(parsed : Parsed)
        parsed.terms.map { |term| Fuzzy::Pattern.new(term.text, basename_bonus: !term.path_only) }
      end

      # Filters `entries` by the parsed gates and fuzzy terms, returning the
      # survivors sorted by score (desc) with a *stable* tiebreak on the input
      # order — so an empty query preserves the caller's ordering (recency).
      def filter(entries : Array(Entry), parsed : Parsed) : Array(Scored)
        patterns = patterns_for(parsed)
        if patterns.empty? && !parsed.gated?
          return entries.map { |entry| Scored.new(entry, 0, [] of Int32) }
        end
        scored = [] of Scored
        # Limit the initial reservation for large pasted queries.
        capacity = Math.min(parsed.terms.sum(&.text.size), 128)
        # A rejected path leaves no retained highlights. Transfer
        # ownership of the buffer only when a match survives.
        positions = Array(Int32).new(capacity)

        needs_sort = false
        each_candidate(entries, parsed) do |entry|
          if patterns.empty?
            scored << Scored.new(entry, 0, [] of Int32)
            next
          end

          if total = score_path(entry.path, patterns, positions)
            needs_sort = true if !scored.empty? && total > scored.last.score
            scored << Scored.new(entry, total, positions)
            positions = Array(Int32).new(capacity)
          else
            positions.clear unless positions.empty?
          end
        end

        # Ties and already ranked rows keep the incoming recency order.
        scored.sort! { |a, b| b.score <=> a.score } if needs_sort
        scored
      end

      def each_candidate(entries : Array(Entry), parsed : Parsed, &)
        has_tags = !parsed.tag_includes.empty? || !parsed.tag_excludes.empty?
        unless parsed.gated?
          entries.each_with_index { |entry, index| yield entry, index }
          return
        end
        entries.each_with_index do |entry, index|
          next unless id_satisfy?(entry, parsed)
          next if has_tags && !TagGlob.satisfy?(entry.tags, parsed.tag_includes, parsed.tag_excludes)
          yield entry, index
        end
      end

      # Case-insensitive substring match on the path or the `#tag` list —
      # the plain `list --pick --query Q` prefilter, which also has to work
      # without a terminal (`--first`). Keeps input order.
      def contains(entries : Array(Entry), query : String) : Array(Entry)
        return entries if query.empty?
        # NFC both sides: macOS paths come back decomposed (NFD), typed
        # queries composed, and the two never compare equal otherwise.
        term = Substring.new(query)
        entries.select { |entry| term.matches?(entry) }
      end

      struct Substring
        @term : String
        @prefix : String?

        def initialize(query : String)
          @term = Entry.search_text(query)
          @join = @term.includes?(' ')
          @prefix = @term.byte_slice(1..) if !@join && @term.starts_with?('#')
        end

        def matches?(entry : Entry) : Bool
          return true if Entry.search_text(entry.path).includes?(@term)
          # Only a space can bridge two displayed tags. A leading
          # hash matches the start of an individual tag label.
          if @join
            labels = String.build do |io|
              entry.tags.each_with_index do |tag, i|
                io << ' ' unless i.zero?
                io << '#' << tag
              end
            end
            Entry.search_text(labels).includes?(@term)
          elsif prefix = @prefix
            entry.tags.any? do |tag|
              text = Entry.search_text(tag)
              text.starts_with?(prefix) || text.includes?(@term)
            end
          else
            entry.tags.any? { |tag| Entry.search_text(tag).includes?(@term) }
          end
        end
      end

      def score_path(path : String, patterns : Array(Fuzzy::Pattern), positions : Array(Int32)?) : Int32?
        # Match the same NFC path the TUI draws, including on macOS.
        path = path.unicode_normalize(:nfc) unless path.ascii_only?
        total = 0
        patterns.each do |pattern|
          score = pattern.append_score(path, positions)
          return unless score
          total += score
        end
        if positions && patterns.size > 1
          previous = -1
          positions.sort!.reject! do |index|
            duplicate = previous == index
            previous = index
            duplicate
          end
        end
        total
      end

      private def strip_prefix(token : String, prefix : String) : String?
        token.starts_with?(prefix) ? token.byte_slice(prefix.bytesize..) : nil
      end

      private def id_satisfy?(entry : Entry, parsed : Parsed) : Bool
        return true if parsed.id_prefixes.empty?
        id = Entry.search_text(entry.short_id)
        parsed.id_prefixes.all? { |prefix| id.starts_with?(prefix) }
      end
    end
  end
end
