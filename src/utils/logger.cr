require "colorize"
require "../tui/text"

# `color_enabled?` (and the `color` flags derived from it) is the only
# gate. Crystal's own default also turns Colorize off whenever STDERR
# isn't a TTY, which stripped stdout color on `doma list 2>/dev/null`.
Colorize.enabled = true

module Doma
  module Logger
    extend self

    class_property? quiet : Bool = false
    class_property? debug : Bool = false
    # `NO_COLOR` (https://no-color.org/) is honored by default; the runner
    # can flip this on/off via `--no-color` / `--color`. Per the spec, an
    # empty `NO_COLOR=` doesn't count.
    class_setter no_color : Bool = !ENV["NO_COLOR"]?.presence.nil?
    # `--color`: color even when stdout isn't a TTY (e.g. `| less -R`).
    @@force_color : Bool = false

    def force_color=(value : Bool)
      @@force_color = value
    end

    # Color is keyed off STDOUT for every call, because mixing colored
    # stderr with non-tty stdout in a pipeline tends to leak escape codes
    # into grep/jq. Stderr-bound writers pass `STDERR` so a redirected
    # stderr (`2>build.log`) stays plain too — the check Crystal's own
    # default did before `Colorize.enabled = true` above.
    def color_enabled?(io : IO = STDOUT) : Bool
      # TERM=dumb mirrors Crystal's own default; `--color` still forces it.
      !@@no_color && (@@force_color || (STDOUT.tty? && io.tty? && ENV["TERM"]? != "dumb"))
    end

    def info(msg : String)
      return if @@quiet
      STDOUT.puts visible(msg)
    end

    def success(msg : String)
      return if @@quiet
      text = "✓ #{visible(msg)}"
      STDOUT.puts(color_enabled? ? text.colorize(:green).to_s : text)
    end

    def warn(msg : String)
      text = "! #{visible(msg)}"
      STDERR.puts(color_enabled?(STDERR) ? text.colorize(:yellow).to_s : text)
    end

    def error(msg : String)
      text = "✗ #{visible(msg)}"
      STDERR.puts(color_enabled?(STDERR) ? text.colorize(:red).to_s : text)
    end

    def debug(msg : String)
      return unless @@debug
      text = "· #{visible(msg)}"
      STDERR.puts(color_enabled?(STDERR) ? text.colorize(:dark_gray).to_s : text)
    end

    # Indented follow-up under an error (a hint, a "did you mean").
    # Same scrub as the error line itself: hints often quote a path.
    def detail(msg : String)
      STDERR.puts "  #{visible(msg)}"
    end

    # One pre-split row under an error. Scrubbed on its own so a newline
    # inside that row cannot open a further row.
    def line(msg : String)
      STDERR.puts visible(msg)
    end

    # Directory names are not a trusted character set. A path containing
    # ESC or a newline would otherwise clear the screen or forge extra
    # log lines. Machine-readable output does not go through here.
    private def visible(msg : String) : String
      Doma::TUI::Text.sanitize(msg)
    end
  end
end
