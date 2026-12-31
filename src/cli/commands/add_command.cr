require "option_parser"
require "../../db/database"
require "../../services/git_detector"
require "../../services/project"
require "../../services/trash"
require "../../utils/config"
require "../../utils/duration"
require "../../utils/errors"
require "../../utils/logger"
require "../../utils/short_id_resolver"
require "../../utils/time_formatter"
require "../../utils/validator"

module Doma::CLI
  class AddCommand
    private record JsonRow, input : String, result : Registration | String, hint : String? = nil do
      def write(json, dry_run, expires_at)
        json.object do
          json.field "input", input
          item = result
          if item.is_a?(String)
            json.field "error", item
            hint.try { |text| json.field "hint", text }
          else
            json.field "path", item.path
            item.short_id.try { |id| json.field "short_id", id }
            json.field "tags", item.tags
            json.field "derived_tags", item.derived
            json.field "dry_run", true if dry_run
            json.field "unchanged", item.unchanged?
            unless dry_run
              json.field "dry_run", false
              expires_at.try { |deadline| json.field "expires_at", deadline }
            end
          end
        end
      end
    end

    # Bound writer lock duration and the number of pending results.
    private WRITE_BATCH = 64

    private class Registration
      getter path : String, user_tags : Array(String), derived : Array(String), tags : Array(String)
      property short_id : String?
      property? unchanged = false

      def initialize(@path, @user_tags, @derived)
        @tags = @derived.empty? ? @user_tags : @user_tags + @derived
      end
    end

    def run(args : Array(String))
      raw_tags = [] of String
      auto_basename : Bool? = nil
      auto_git : Bool? = nil
      auto_project : Bool? = nil
      recursive = false
      dry_run = false
      json_mode = false
      expires_at : Int64? = nil
      positional = [] of String

      parser = OptionParser.new do |p|
        p.banner = "Usage: doma add [<path> ...] [-r] [-t TAG ...] [--ttl DUR | --tmp] [--auto-tag] [--git-tag] [--project-tag] [--dry-run] [--json]"
        p.on("-t TAG", "--tag=TAG", "Add a tag (repeatable, comma-separated allowed)") do |t|
          # Reject `-t ''`/`-t ','` up front rather than letting the empty
          # string slide through `Validator.tags!` and print a misleading
          # "added (no tags)". `split_tag_flag!` also pre-splits `-t a,b`,
          # so the parts reach `tags!` already clean.
          Doma::Validator.split_tag_flag!(t).each { |part| raw_tags << part }
        end
        # `--ttl DUR` and `--tmp` are mutually exclusive in spirit; if
        # both are passed the last one wins, which is the same lenient
        # behavior we use for other repeated flags.
        p.on("--ttl DUR", "Tag expires after DUR (e.g. 30m, 1h, 7d, 2w)") do |dur|
          expires_at = Doma::Duration.expires_at_for(dur)
        end
        p.on("--tmp", "Tag expires in 7d (alias for --ttl 7d)") do
          expires_at = Doma::Duration.default_tmp_expires_at
        end
        p.on("--auto-tag", "Use the directory basename as a tag") { auto_basename = true }
        p.on("--no-auto-tag", "Disable basename auto-tag (override config)") { auto_basename = false }
        p.on("--git-tag", "Detect a git remote and add host/repo tags") { auto_git = true }
        p.on("--no-git-tag", "Disable git auto-tag (override config)") { auto_git = false }
        p.on("--project-tag", "Tag by project type from marker files (shard.yml → crystal, ...)") { auto_project = true }
        p.on("--no-project-tag", "Disable project-type auto-tag (override config)") { auto_project = false }
        p.on("-r", "--recursive", "Register every git repo under each <path> instead of <path> itself") { recursive = true }
        p.on("-n", "--dry-run", "Show what would happen without writing") { dry_run = true }
        p.on("--json", "Output as JSON (one object per path)") { json_mode = true }
        p.on("-h", "--help", "Show help") do
          puts p
          exit 0
        end
        p.unknown_args do |before, after|
          positional.concat(before)
          positional.concat(after)
        end
      end
      parser.parse(args)

      # Default to the current directory when no path is given. This is
      # the typical "I'm in the dir I want to tag" flow — `cd ~/proj &&
      # doma add -t crystal` with no path argument should Just Work.
      positional << "." if positional.empty?

      auto_tag = Doma::Settings.current.auto_tag
      # `!!` collapses `Bool?` into a real `Bool` after the nil check —
      # Crystal's type inference doesn't always narrow through ternaries on
      # ivars/closures, and the nilable type leaks into method signatures
      # otherwise.
      use_basename : Bool = auto_basename.nil? ? auto_tag.basename : !!auto_basename
      use_git : Bool = auto_git.nil? ? auto_tag.git : !!auto_git
      use_project : Bool = auto_project.nil? ? auto_tag.project : !!auto_project

      # `-r` swaps each root for the repos under it, then the batch runs as
      # if those paths had been typed. Every root is scanned before
      # anything is written, so a bad or repo-less root (likely a typo)
      # stops the whole bulk add instead of half-applying it.
      if recursive
        positional = positional.flat_map do |root|
          abs = Doma::Validator.path!(root)
          found = begin
            Doma::Project.repos(abs)
          rescue ex : File::Error
            raise Doma::ValidationError.new("cannot scan #{abs}: #{ex.message}")
          end
          raise Doma::NotFoundError.new("no git repos under #{abs}") if found.empty?
          Doma::Logger.info "found #{found.size} git #{found.size == 1 ? "repo" : "repos"} under #{abs}" unless json_mode
          found
        end.uniq!
      end

      ttl_label = expires_at.try { |e| "expires #{Doma::TimeFormatter.absolute(e)}" } unless json_mode || Doma::Logger.quiet?

      # `auto_git == true` only when the user passed `--git-tag` explicitly;
      # config-driven on stays nil → !!auto_git just collapses to a Bool.
      # We track the explicit form separately so we can warn under -v when
      # the flag had no effect (non-git directory) — staying silent for
      # config-on auto-tagging, which is meant to be magic.
      git_explicit = auto_git == true

      # Validate lazily to preserve the path-first error for each input.
      # Successful validation is shared across the entire batch.
      plain_summary = nil
      no_derived = [] of String
      validated = nil
      with_registry(dry_run) do |db|
        results = Array(JsonRow).new(json_mode ? positional.size : 0)
        failures = 0
        positional.each_slice(WRITE_BATCH, reuse: true) do |paths|
          # Do filesystem checks, Git probes and trash lookups before
          # taking the SQLite writer lock. Retain input order on errors.
          batch = paths.map do |path|
            short_id_redirect_hint(db, path)
            abs = Doma::Validator.path!(path)
            user_tags = validated ||= Doma::Validator.tags!(raw_tags)
            derived = if use_basename || use_git || use_project
                        auto = derive_tags(abs, use_basename, use_git, git_explicit, use_project)
                        auto.reject! { |name| user_tags.includes?(name) } unless user_tags.empty?
                        auto
                      else
                        no_derived
                      end
            Registration.new(abs, user_tags, derived)
          rescue ex : Doma::ValidationError
            ex
          end

          apply_batch(db, batch, expires_at, dry_run) if db && batch.any?(Registration)

          # Only report successful writes after the transaction commits.
          batch.each_with_index do |item, index|
            path = paths[index]
            if item.is_a?(Doma::ValidationError)
              failures += 1
              report_error(path, item, positional.size, json_mode ? results : nil)
            elsif json_mode
              results << JsonRow.new(path, item)
            elsif !Doma::Logger.quiet?
              summary = if item.derived.empty?
                          plain_summary ||= summarize(item.user_tags, item.derived, ttl_label)
                        else
                          summarize(item.user_tags, item.derived, ttl_label)
                        end
              if dry_run
                action = item.unchanged? ? "no change:" : "would add"
                Doma::Logger.info "[dry-run] #{action} #{item.path} #{summary}"
              elsif item.unchanged?
                Doma::Logger.info "· no change: #{item.path} #{summary}"
              else
                Doma::Logger.success "added #{item.path} #{summary} (id: #{item.short_id})"
              end
            end
          end
        end
        if json_mode
          JSON.build(STDOUT) do |json|
            json.array { results.each { |row| row.write(json, dry_run, expires_at) } }
          end
          puts
        end
        exit 2 if failures > 0
      end
    end

    # With no registry, every valid preview is a new registration.
    # Avoid bootstrapping a temporary schema just to return no matches.
    private def with_registry(preview : Bool, &)
      if preview && !File.exists?(Doma::Config.db_path)
        yield nil
      else
        Doma::Database.open(preview: preview) { |db| yield db }
      end
    end

    private def apply_batch(db, batch, expires_at, dry_run)
      if dry_run
        batch.each do |item|
          next unless item.is_a?(Registration)
          item.unchanged = unchanged?(db.find_entry(item.path), item.user_tags, item.derived, expires_at)
        end
        return
      end

      db.transaction do |cnn|
        tag_ids = {} of String => Int64 if batch.size > 1
        batch.each do |item|
          next unless item.is_a?(Registration)
          # Repeated paths in the batch see earlier writes. A concurrent
          # writer cannot invalidate the no-op check before we commit.
          prev = db.find_entry(item.path, connection: cnn)
          item.unchanged = unchanged?(prev, item.user_tags, item.derived, expires_at)
          now = Time.utc.to_unix
          if prev
            id = prev.id
            item.short_id = prev.short_id
            basename = File.basename(item.path)
            cnn.exec("UPDATE directories SET basename = ? WHERE id = ?", basename, id) if prev.basename != basename
          else
            id, short_id = db.insert_directory_tx(cnn, item.path, now)
            item.short_id = short_id
          end
          unless item.unchanged?
            db.attach_tags_tx(cnn, id, item.tags, now, tag_ids: tag_ids) do |tag|
              expires_at unless item.derived.includes?(tag)
            end
          end
        end
        true
      end || raise Doma::Error.new("could not commit registrations")
    end

    private def unchanged?(prev : Doma::Entry?, user_tags, derived, expires_at) : Bool
      return false unless prev
      return false if user_tags.size + derived.size > prev.tags.size
      prev_tags = prev.tags.size <= 8 || user_tags.size + derived.size <= 2 ? prev.tags : prev.tags.to_set
      prev_exp = prev.expirations
      user_tags.all? { |t| prev_tags.includes?(t) && prev_exp.try(&.[t]?) == expires_at } &&
        derived.all? { |t| prev_tags.includes?(t) && !prev_exp.try(&.has_key?(t)) }
    end

    # The TTL label sits on the user tags only; derived tags are permanent.
    # e.g. "tags: review (expires …), proj, crystal".
    private def summarize(user_tags : Array(String), derived : Array(String), ttl_label : String?) : String
      return "(no tags)" if user_tags.empty? && derived.empty?
      String.build do |io|
        io << "tags: "
        unless user_tags.empty?
          user_tags.join(io, ", ")
          io << " (" << ttl_label << ')' if ttl_label
          io << ", " unless derived.empty?
        end
        derived.join(io, ", ")
      end
    end

    private def report_error(path, ex, batch_size, results)
      message = format_failure(path, ex, batch_size)
      if results
        results << JsonRow.new(path, message, ex.hint)
      else
        Doma::Logger.error message
        ex.hint.try { |hint| Doma::Logger.detail(hint) }
      end
    end

    # Pre-validation steer for inputs that look like a `list`-style
    # short_id (4–16 hex, no path separators). When the token resolves
    # against the active DB or sits in the trash, we know with high
    # confidence the user meant a different verb than `add` — point
    # them at the correct command instead of canonicalizing
    # `<cwd>/<id>` and failing with "not a directory". Pure no-op for
    # everyday path inputs.
    private def short_id_redirect_hint(db : Doma::Database?, raw : String)
      return unless Doma::ShortIdResolver.looks_like?(raw)
      return if File.exists?(raw)

      if active = db.try { |registry| Doma::ShortIdResolver.resolve(registry, raw) }
        raise Doma::ValidationError.new(
          "looks like a short_id, not a path: #{raw}",
          "already registered as #{active}. " \
          "To re-tag, run: doma add #{active} -t <tag>"
        )
      end
      return unless File.exists?(Doma::Trash.file_path)
      if entry = Doma::Trash.find_by_short_id(raw.downcase)
        raise Doma::ValidationError.new(
          "looks like a short_id, not a path: #{raw}",
          Doma::Trash.restore_hint(entry)
        )
      end
    end

    # Avoid `<input>: not a directory: <input>` duplication. The
    # validator already names the path in its "not a directory: …"
    # / "path exceeds …" messages; prepending the input again is
    # noise. For multi-path batches we still want the input prefix
    # on errors that *don't* already mention it (e.g. tag-validation
    # failures), so the user can tell which path failed.
    private def format_failure(path : String, ex : Exception, batch_size : Int32) : String
      message = ex.message.to_s
      return message if batch_size <= 1
      return message if message.ends_with?(": #{path}")
      "#{path}: #{message}"
    end

    private def derive_tags(abs : String, use_basename : Bool, use_git : Bool, git_explicit : Bool, use_project : Bool) : Array(String)
      sources = [] of String
      sources << File.basename(abs) if use_basename
      sources.concat(Doma::Project.types(abs)) if use_project
      if use_git
        info = Doma::GitDetector.detect(abs)
        if info.git
          sources.concat(info.to_tags)
        elsif git_explicit
          # The user asked for git tags out loud — surface the no-op in
          # `-v` so they aren't left wondering why the flag did nothing.
          # Stay silent for config-driven auto-tag: that path is meant
          # to be unobtrusive on non-git directories.
          Doma::Logger.debug "--git-tag had no effect: #{abs} is not a git working tree"
        end
      end
      sources.compact_map { |raw| Doma::Validator.sanitize_tag(raw) }.uniq!
    end
  end
end
