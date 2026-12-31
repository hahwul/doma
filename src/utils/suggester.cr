require "levenshtein"
require "./tag_glob"

module Doma
  # Picks a "did you mean ...?" candidate from a list. The threshold scales
  # with input length so short typos in long words don't dominate (e.g.
  # `cd` vs `add` shouldn't match, but `add` vs `ad` should).
  module Suggester
    extend self

    def suggest(input : String, candidates : Enumerable(String)) : String?
      return if input.empty?
      length = input.size
      max_distance = case length
                     when 0..3 then 1
                     when 4..6 then 2
                     else           3
                     end

      # A length gap alone can rule out most candidates. Track the
      # lexicographic tie-breaker without sorting or copying the catalog.
      best = nil
      candidates.each do |candidate|
        next if (candidate.size - length).abs > max_distance
        distance = Levenshtein.distance(input, candidate)
        next if distance > max_distance
        return candidate if distance.zero?
        prior = best
        next if distance == max_distance && prior && prior <= candidate
        best = candidate
        max_distance = distance
      end
      best
    end

    # Convenience wrapper that returns the rendered hint string ready to
    # attach to `Doma::Error.new(..., hint: ...)`.
    def hint_for(input : String, candidates : Enumerable(String)) : String?
      if pick = suggest(input, candidates)
        "Did you mean '#{pick}'?"
      end
    end

    # Tag-aware variant of `hint_for`. Adds a hierarchical-glob hint
    # for the case where the user types `-t work` and misses tags
    # like `work/proj-a` and `work/proj-b`. Doma's globs follow
    # shell-glob rules — `*` doesn't cross `/` — so `-t work` and
    # `-t work*` both miss those; the right incantation is `-t 'work/*'`.
    # When the literal input doesn't exist but `<input>/...` tags do,
    # we surface that glob form before falling back to a typo hint.
    def tag_hint_for(input : String, candidates : Enumerable(String)) : String?
      return if input.empty?
      return if TagGlob.pattern?(input)

      child_hint(input, candidates) || hint_for(input, candidates)
    end

    def child_hint(input : String, candidates : Enumerable(String)) : String?
      unless input.includes?('/')
        prefix = "#{input}/"
        # Keep at most two examples and one overflow marker per kind.
        # Direct children win even when deeper entries appeared first.
        direct = [] of String
        nested = [] of String
        candidates.each do |name|
          next unless name.starts_with?(prefix)
          if name.byte_index('/', prefix.bytesize)
            nested << name if nested.size < 3
          else
            direct << name
            break if direct.size == 3
          end
        end
        children = direct.empty? ? nested : direct
        unless children.empty?
          glob = direct.empty? ? "#{input}/**" : "#{input}/*"
          sample = children.first(2).join(", ")
          more = children.size > 2 ? ", ..." : ""
          return "did you mean '#{glob}'? (matches #{sample}#{more})"
        end
      end
    end
  end
end
