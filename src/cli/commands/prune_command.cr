require "option_parser"
require "../../db/database"
require "../../services/trash"
require "../../utils/errors"
require "../../utils/logger"
require "../../utils/runtime"

module Doma::CLI
  # Bulk-cleanup operations. Conceptually distinct from `rm <path>`:
  # `rm` is a *targeted* delete on a path the user named, while `prune`
  # sweeps the database for entries that match a class-level condition
  # (path missing on disk, tag past its TTL). Splitting them keeps the
  # safer single-target form free of bulk-only flags and makes the
  # destructive class-level forms self-announcing.
  class PruneCommand
    def run(args : Array(String))
      mode : Symbol? = nil
      hard = false

      parser = OptionParser.new do |p|
        p.banner = "Usage: doma prune (--gone | --expired) [--hard]"
        p.on("--gone", "Remove every entry whose path no longer exists on disk") do
          raise Doma::ValidationError.new("--gone and --expired cannot be combined") if mode && mode != :gone
          mode = :gone
        end
        p.on("--expired", "Remove every tag whose TTL has elapsed") do
          raise Doma::ValidationError.new("--gone and --expired cannot be combined") if mode && mode != :expired
          mode = :expired
        end
        # Mirrors `rm --hard`. With it, --gone skips the trash snapshot
        # and deletes entries permanently; without it, dead entries are
        # recoverable via `doma trash restore <id>` for 7 days.
        # `--expired` only removes (path, tag) bindings (the path
        # itself stays), so it has nothing meaningful to snapshot —
        # `--hard` is silently a no-op there.
        p.on("--hard", "Skip the trash; delete permanently") { hard = true }
        p.on("-h", "--help", "Show help") do
          puts p
          exit 0
        end
        # prune is a class-level sweep; a stray path (`prune --gone ~/x`)
        # must not silently widen into "every dead entry".
        p.unknown_args do |before, after|
          extra = before + after
          unless extra.empty?
            raise Doma::ValidationError.new("prune takes no positional arguments: #{extra.join(' ')} (use `doma rm <path>` for one entry)")
          end
        end
      end
      parser.parse(args)

      raise Doma::ValidationError.new("prune requires --gone or --expired") unless mode

      # `--hard` (only meaningful with `--gone`) skips the trash and
      # deletes permanently — typing it at a terminal is explicit
      # consent, but an unattended run (cron, a pipe, a wrapper script)
      # can't otherwise signal consent. Same rule as `rm --hard` and
      # `trash empty`.
      if mode == :gone && hard && Doma::Runtime.non_interactive_without_consent?
        Doma::Logger.error "--hard requires --yes (or DOMA_YES=1) when stdin is not a TTY"
        exit 1
      end

      case mode
      when :gone    then run_gone(hard)
      when :expired then run_expired
      end
    end

    private def run_gone(hard : Bool)
      Doma::Database.open do |db|
        dead = db.missing_targets
        removed = if hard
                    db.remove_selected!(dead, missing_only: true) { }
                  else
                    Doma::Trash.remove!(db, dead, missing_only: true)
                  end
        return if Doma::Logger.quiet?
        if removed.empty?
          Doma::Logger.info "no missing paths to prune"
          return
        end

        removed.each { |e| Doma::Logger.info "  #{e.path}" }
        if hard
          Doma::Logger.success "pruned #{removed.size} missing path(s) (permanent)"
          return
        end
        hint = if removed.size == 1
                 "restore with `doma trash restore #{removed.first.short_id[0..6]}`"
               else
                 "restore each with `doma trash restore <id>`; ids in `doma trash list`"
               end
        Doma::Logger.success "trashed #{removed.size} missing path(s) (#{hint})"
      end
    end

    private def run_expired
      Doma::Database.open do |db|
        return db.prune_expired_silently! if Doma::Logger.quiet?
        removed = db.prune_expired!
        if removed.empty?
          Doma::Logger.info "no expired tags to prune"
        else
          # Mirror `prune --gone` — list what got removed before the
          # summary so the user can audit. One line per (path, tag)
          # pair; tags shown with the `#` sigil for parity with `list`.
          removed.each { |r| Doma::Logger.info "  #{r.path}\t##{r.tag}" }
          Doma::Logger.success "pruned #{removed.size} expired tag association(s)"
        end
      end
    end
  end
end
