require "termisu"

module Doma
  module TUI
    # Terminal-text helpers for the finder: display width, tail fitting, and
    # control-byte scrubbing. Pure (no terminal handle), so specs cover them.
    module Text
      extend self

      # Terminal columns `text` occupies (CJK/Hangul take two, combining
      # marks none) — `String#size` counts codepoints, which wraps rows.
      def display_width(text : String) : Int32
        return text.bytesize if text.each_byte.all? { |byte| 32 <= byte <= 126 }
        text.each_char.sum { |c| char_width(c) }
      end

      def char_width(c : Char) : Int32
        return 1 if 32 <= c.ord <= 126
        Termisu::UnicodeWidth.codepoint_width(c.ord).to_i
      end

      # Each label takes at least one cell for its hash, plus a
      # separating space. Never join tags beyond the visible prefix.
      def tag_hint(tags : Array(String), columns : Int32) : String
        return "" if tags.empty?
        limit = tag_hint_limit(columns)
        return "" if limit.zero?
        String.build do |io|
          tags.each_with_index do |tag, i|
            break if limit <= 0
            # The label separator and hash each take one column.
            limit -= i.zero? ? 1 : 2
            limit -= display_width(tag)
            io << ' ' unless i.zero?
            io << '#' << tag
          end
        end
      end

      def tag_hint_width(text : String, columns : Int32) : Int32
        limit = tag_hint_limit(columns)
        width = 0
        text.each_char do |char|
          width += char_width(char)
          return limit if width >= limit
        end
        width
      end

      private def tag_hint_limit(columns : Int32) : Int32
        preferred = (columns // 3).clamp(8, 60)
        # Leave two columns for the marker, four for the path, and three for the gap.
        available = Math.max(columns - 9, 0)
        Math.min(preferred, available)
      end

      TAG_PROMPT       = "tags (space-separated) › "
      TAG_PROMPT_WIDTH = Text.display_width(TAG_PROMPT)

      def tag_prompt(columns : Int32) : String
        # Leave four columns for input and one for the cursor.
        columns >= TAG_PROMPT_WIDTH + 5 ? TAG_PROMPT : "tags › "
      end

      # The longest suffix of `text` that fits in `room` columns, so the end
      # being typed (and the cursor after it) stays visible.
      def tail_fit(text : String, room : Int) : String
        return text if text.bytesize <= room
        reader = Char::Reader.new(text, text.bytesize)
        start = text.bytesize
        while char = reader.previous_char?
          room -= char_width(char)
          break if room < 0
          start = reader.pos
        end
        start.zero? ? text : text.byte_slice(start..)
      end

      # Strip ANSI control bytes before text reaches the terminal. Paths come
      # from anywhere on disk and aren't validated against control
      # characters, so a path containing `\e` could otherwise inject
      # color/cursor sequences and spoof which entry is selected. Each control
      # byte becomes `?` so the row stays recognizable. Tab (0x09) passes
      # through — terminals render it as a gap, not an injection.
      def sanitize(text : String) : String
        return text unless text.each_byte.any? { |byte| control_byte?(byte) }
        String.new(text.bytesize) do |buffer|
          text.to_slice.each_with_index do |byte, i|
            buffer[i] = control_byte?(byte) ? '?'.ord.to_u8 : byte
          end
          {text.bytesize, text.size}
        end
      end

      private def control_byte?(ord : Int) : Bool
        (ord < 0x20 && ord != 0x09) || ord == 0x7f
      end

      # Any non-control codepoint counts as query input — `Char#printable?`
      # is ASCII-only, and Korean etc. must be typeable.
      def printable?(c : Char) : Bool
        ord = c.ord
        ord >= 0x20 && ord != 0x7f
      end
    end
  end
end
