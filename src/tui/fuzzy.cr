module Doma
  module TUI
    # Pure fuzzy subsequence matcher. Returns a score *and* the matched
    # codepoint indices so callers can both rank results and highlight the
    # matched characters. No terminal or database dependencies — it's
    # exercised in isolation by `spec/tui_fuzzy_spec.cr`.
    #
    # doma deliberately ships no fuzzy matcher elsewhere (`--pick --query`
    # is substring-only by design, see `Query.contains`); this one exists only
    # for the interactive finder, where ranking and highlight matter.
    #
    # The algorithm is a single greedy left-to-right pass: each query
    # character is matched to the next equal target character. That's O(n)
    # and good enough for doma's corpus (a few hundred-to-thousand paths); it
    # can pick a slightly worse position than an optimal DP would, which is an
    # acceptable trade for the simplicity.
    module Fuzzy
      extend self

      # A successful match: a relevance `score` (higher is better) and the
      # codepoint indices into the *target* that were matched.
      record Match, score : Int32, positions : Array(Int32)

      # Scoring weights, tuned for filesystem paths: contiguous runs and hits
      # right after a separator carry the most signal; deep, scattered
      # matches the least.
      MATCH       = 16 # each matched character
      CONSECUTIVE =  8 # match immediately follows the previous match
      BOUNDARY    = 12 # match sits at a word boundary (start or after a sep)
      START       =  8 # the first match is at index 0
      CAMEL       =  8 # camelCase hump (Upper preceded by lower)
      BASENAME    = 24 # every match lands inside the basename segment
      GAP_PENALTY =  1 # per skipped character between two matches
      GAP_CAP     = 32 # ceiling on the total internal-gap penalty
      LEAD_GAP    =  2 # flat penalty for a match that doesn't start at 0

      # Characters that, when they precede a match, make it a "word boundary".
      BOUNDARY_BEFORE = {'/', '-', '_', '.', ' '}

      # Returns nil when `query` is not a (case-insensitive) subsequence of
      # `target`. An empty query trivially matches with score 0 and no
      # highlight positions, so an empty search box keeps every row.
      #
      # `basename_bonus` rewards matches confined to the final path segment;
      # the `path:` query operator disables it to weigh all segments equally.
      def score(query : String, target : String, *, basename_bonus : Bool = true) : Match?
        Pattern.new(query, basename_bonus: basename_bonus).score(target)
      end

      # Prepare each term once per filter pass. Downcase per character:
      # "İ".downcase expands to two codepoints and would shift highlights.
      struct Pattern
        @chars : Array(Char)

        def initialize(query : String, *, @basename_bonus : Bool = true)
          @chars = query.chars.map!(&.downcase)
        end

        def score(target : String) : Match?
          positions = [] of Int32
          if total = append_score(target, positions)
            Match.new(total, positions)
          end
        end

        # Append this term's indices to the caller's scratch buffer.
        # A miss may leave a partial match, discarded with the row.
        def append_score(target : String, positions : Array(Int32)?) : Int32?
          return 0 if @chars.empty?
          return if @chars.size > target.bytesize
          first_index = 0
          matched = 0
          wanted = @chars.first

          total = 0
          gap_total = 0
          last_index = -1
          previous = '\0'

          target.each_char_with_index do |char, index|
            if (char.ascii? ? char.downcase(:ascii) : char.downcase) == wanted
              total += MATCH
              total += BOUNDARY if index == 0 || BOUNDARY_BEFORE.includes?(previous)
              total += CAMEL if index > 0 && char.uppercase? && previous.lowercase?

              if matched > 0
                gap = index - last_index - 1
                total += CONSECUTIVE if gap == 0
                gap_total += gap
              else
                first_index = index
                total += index == 0 ? START : -LEAD_GAP
              end

              last_index = index
              positions.try(&.push(index))
              matched += 1
              break if matched == @chars.size
              wanted = @chars[matched]
            end
            previous = char
          end
          return unless matched == @chars.size

          total -= Math.min(gap_total * GAP_PENALTY, GAP_CAP)
          # Greedy matches are strictly increasing, so only the first matters.
          total += BASENAME if @basename_bonus && first_index >= basename_start(target)
          total
        end

        # Codepoint index of the first character of the basename — one past the
        # last `/`, or 0 when the target has no separator.
        private def basename_start(target : String) : Int32
          idx = target.rindex('/')
          idx ? idx + 1 : 0
        end
      end
    end
  end
end
