require "json"
require "option_parser"
require "./sweep_args"
require "../../utils/duration"
require "../../utils/logger"
require "../../utils/time_formatter"

module Doma::CLI
  class PinCommand
    def run(args : Array(String))
      positional = [] of String
      includes = [] of String
      excludes = [] of String
      ttl = Doma::Duration::DEFAULT_TMP_SECONDS.to_i64
      dry_run = false
      json_mode = false

      parser = OptionParser.new do |p|
        p.banner = "Usage: doma pin <new-tag> -t TAG [-t TAG ...] [-x TAG ...] [--ttl DUR] [--dry-run] [--json]"
        p.on("-t TAG", "--tag=TAG", "Require a tag, glob or dynamic set (repeatable, AND)") do |t|
          includes.concat(Doma::Validator.split_tag_flag!(t))
        end
        p.on("-x TAG", "--exclude=TAG", "Exclude a tag, glob or dynamic set (repeatable)") do |t|
          excludes.concat(SweepArgs.exclusions!(t))
        end
        p.on("--ttl DUR", "Expire after DUR (default: 7d)") { |dur| ttl = Doma::Duration.parse_seconds!(dur) }
        p.on("-n", "--dry-run", "Preview matching paths without creating the tag") { dry_run = true }
        p.on("--json", "Print the tag, expiration and paths as JSON") { json_mode = true }
        p.on("-h", "--help", "Show help") do
          puts p
          puts "\nSave the current matches under a new temporary tag."
          puts "Example: doma pin retry/build -t @failed --ttl 1d"
          exit 0
        end
        p.unknown_args do |before, after|
          positional.concat(before)
          positional.concat(after)
        end
      end
      parser.parse(args)

      raise Doma::ValidationError.new("pin requires one new tag name") unless positional.size == 1
      name = Doma::Validator.tag!(positional.first)
      raise Doma::ValidationError.new("pin requires at least one selector (-t TAG)") if includes.empty?
      includes.each { |pattern| Doma::TagGlob.validate_selector!(pattern) unless pattern.starts_with?('@') }

      Doma::Database.open(preview: dry_run) do |db|
        if db.tag_exists?(name)
          raise Doma::ConflictError.new("tag already exists: #{name}")
        end
        entries = if SweepArgs.project_paths?(includes, excludes) && !Doma::TagGlob.pattern?(includes.first)
                    db.pin_targets(includes, excludes)
                  else
                    SweepArgs.select(db, includes, excludes, Doma::Database::SortBy::Path)
                  end
        if entries.empty?
          raise Doma::NotFoundError.new("no directories tagged #{SweepArgs.phrase(includes, excludes)}",
            hint: SweepArgs.miss_hint(includes, db))
        end

        deadline = dry_run ? Time.utc.to_unix + ttl : db.pin(name, entries, ttl)
        if json_mode
          JSON.build(STDOUT) do |json|
            json.object do
              json.field "tag", name
              json.field "expires_at", deadline
              json.field "dry_run", dry_run
              json.field "paths" do
                json.array { entries.each { |entry| json.string(entry.path) } }
              end
            end
          end
          puts
        else
          entries.each { |entry| Doma::Logger.info(entry.path) } if dry_run
          action = dry_run ? "[dry-run] would pin" : "pinned"
          noun = entries.size == 1 ? "directory" : "directories"
          Doma::Logger.info "#{action} #{entries.size} #{noun} as #{name} (expires #{Doma::TimeFormatter.absolute(deadline)})"
        end
      end
    end
  end
end
