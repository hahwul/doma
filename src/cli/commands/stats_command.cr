require "option_parser"
require "json"
require "colorize"
require "../../db/database"
require "../../tui/text"
require "../../utils/errors"
require "../../utils/logger"
require "../../utils/time_formatter"

module Doma::CLI
  # Quick "what's on the cutting board" summary: total counts, hottest tags,
  # most recently added directories. Designed for at-a-glance use; a JSON
  # form is provided for scripting.
  class StatsCommand
    def run(args : Array(String))
      json_mode = false
      top_n = 10
      recent_n = 5
      used_n = 5
      group_prefix = false

      parser = OptionParser.new do |p|
        p.banner = "Usage: doma stats [--top N] [--recent N] [--used N] [--group-by-prefix] [--json]"
        p.on("--top N", "Show the top N tags (default 10)") do |n|
          top_n = parse_count("--top", n)
        end
        p.on("--recent N", "Show the N most recently *added* paths (default 5)") do |n|
          recent_n = parse_count("--recent", n)
        end
        p.on("--used N", "Show the N most recently *used* paths (default 5)") do |n|
          used_n = parse_count("--used", n)
        end
        p.on("--group-by-prefix", "Roll the top-tags chart up by the first '/' segment") do
          group_prefix = true
        end
        p.on("--json", "Output as JSON") { json_mode = true }
        p.on("-h", "--help", "Show help") do
          puts p
          exit 0
        end
        p.unknown_args do |before, after|
          extra = before + after
          raise Doma::ValidationError.new("stats takes no positional arguments: #{extra.join(' ')}") unless extra.empty?
        end
      end
      parser.parse(args)

      Doma::Database.open do |db|
        stats = db.stats(top_n: top_n, recent_n: recent_n, used_n: used_n, group_prefix: group_prefix)

        if json_mode
          JSON.build(STDOUT) do |json|
            json.object do
              json.field "total_directories", stats.total_directories
              json.field "total_tags", stats.total_tags
              json.field "top_tags" do
                json.array do
                  stats.top_tags.each { |tag| {name: tag.name, count: tag.count}.to_json(json) }
                end
              end
              json.field "recent", stats.recent
              json.field "most_used", stats.most_used
            end
          end
          puts
          return
        end

        render_text(stats, group_prefix)
      end
    end

    private def parse_count(flag : String, raw : String) : Int32
      n = raw.to_i?
      raise Doma::ValidationError.new("#{flag} must be a non-negative integer, got '#{raw}'") if n.nil? || n < 0
      n
    end

    private BARS = {{ (0..24).map { |size| "█" * size } }}

    private def render_text(stats : Doma::Database::Stats, group_prefix : Bool)
      top_tags = stats.top_tags
      color = Doma::Logger.color_enabled?
      label = ->(s : String) { color ? s.colorize(:cyan).bold.to_s : s }

      puts "#{label.call("Directories:")} #{stats.total_directories}"
      puts "#{label.call("Tags:       ")} #{stats.total_tags}"
      puts ""

      heading = group_prefix ? "Top tags (grouped by /):" : "Top tags:"
      if top_tags.empty?
        puts label.call(heading) + " (none)"
      else
        puts label.call(heading)
        max = top_tags.first.count
        top_tags.each do |tag|
          bar_width = max == 0 ? 0 : ((tag.count.to_f / max) * 24).to_i
          bar = BARS[bar_width]
          # Pad the plain text, then color: `ljust` on a colorized string
          # counts the invisible ANSI bytes and shifts long tags' columns.
          padded = "##{tag.name}".ljust(24)
          tag_label = color ? padded.colorize(:yellow).to_s : padded
          puts "  #{tag_label} #{tag.count.to_s.rjust(4)}  #{bar}"
        end
      end

      puts ""
      render_paths(label.call("Recent:"), "(none)", stats.recent, color) { |row| row[:created_at] }
      puts ""
      render_paths(label.call("Most used:"), "(run `doma cd` to start tracking)", stats.most_used, color) { |row| row[:last_used_at] }
    end

    private def render_paths(heading : String, empty_note : String, rows, color : Bool, &)
      return puts("#{heading} #{empty_note}") if rows.empty?
      puts heading
      previous = nil
      timestamp = ""
      rows.each do |row|
        at = yield row
        if at != previous
          timestamp = Doma::TimeFormatter.absolute(at)
          previous = at
        end
        shown = Doma::TUI::Text.sanitize(row[:path])
        STDOUT << "  " << timestamp << "  "
        STDOUT.puts(color ? shown.colorize(:cyan) : shown)
      end
    end
  end
end
