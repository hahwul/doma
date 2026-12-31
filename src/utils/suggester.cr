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
      input_chars = nil
      costs = Slice(Int32).new(length + 1)
      best = nil
      candidates.each do |candidate|
        next if (candidate.size - length).abs > max_distance
        distance = if input.ascii_only? && candidate.ascii_only?
                     bounded_distance(input.to_slice, candidate.to_slice, costs, max_distance)
                   else
                     input_chars ||= input.chars
                     bounded_distance(input_chars, candidate.chars, costs, max_distance)
                   end
        next if distance > max_distance
        return candidate if distance.zero?
        prior = best
        next if distance == max_distance && prior && prior <= candidate
        best = candidate
        max_distance = distance
      end
      best
    end

    # A path with at most k edits stays inside the diagonal band
    # |i-j| <= k. Only the previous row is needed, reused across names.
    private def bounded_distance(a, b, costs, limit)
      start = 0
      stop = Math.min(a.size, b.size)
      while start < stop && a[start] == b[start]
        start += 1
      end
      n = a.size - start
      m = b.size - start
      while n > 0 && m > 0 && a[start + n - 1] == b[start + m - 1]
        n -= 1
        m -= 1
      end
      return n + m if n.zero? || m.zero?
      over = limit + 1
      (0..Math.min(n, limit)).each { |j| costs[j] = j }
      (1..m).each do |i|
        left = Math.max(1, i - limit)
        right = Math.min(n, i + limit)
        diag = costs[left - 1]
        costs[left - 1] = left == 1 ? i : over
        minimum = costs[left - 1]
        (left..right).each do |j|
          above = j == i + limit ? over : costs[j]
          replace = diag + (a[start + j - 1] == b[start + i - 1] ? 0 : 1)
          costs[j] = Math.min(replace, Math.min(above, costs[j - 1]) + 1)
          minimum = Math.min(minimum, costs[j])
          diag = above
        end
        return over if minimum > limit
      end
      costs[n]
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
          "did you mean '#{glob}'? (matches #{sample}#{more})"
        end
      end
    end
  end
end
