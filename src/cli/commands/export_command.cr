require "option_parser"
require "../../utils/atomic_file"
require "../../db/database"
require "../../services/exporter"
require "../../utils/errors"
require "../../utils/logger"
require "../../utils/validator"

module Doma::CLI
  class ExportCommand
    def run(args : Array(String))
      format = Doma::Exporter::Format::Json
      output : String? = nil
      json_set = false
      yaml_set = false
      portable = false
      tags = [] of String
      excludes = [] of String

      parser = OptionParser.new do |p|
        p.banner = "Usage: doma export [-t TAG ...] [-x TAG ...] [--json | --yaml] [--portable] [-o FILE]"
        p.on("-t TAG", "--tag=TAG", "Require a tag or glob (repeatable, AND). Keep all active tags on matching paths") do |t|
          tags.concat(Doma::Validator.split_tag_flag!(t))
        end
        p.on("-x TAG", "--exclude=TAG", "Skip paths matching any excluded tag or glob (repeatable)") do |t|
          excludes.concat(Doma::Validator.split_tag_flag!(t, "-x"))
        end
        p.on("--json", "Output as JSON (default)") { format = Doma::Exporter::Format::Json; json_set = true }
        p.on("--yaml", "Output as YAML") { format = Doma::Exporter::Format::Yaml; yaml_set = true }
        p.on("--portable", "For another machine: ~/-relative paths, plus each repo's origin URL for `import --clone`") { portable = true }
        p.on("-o FILE", "--output=FILE", "Write to FILE instead of stdout") { |f| output = f }
        p.on("-h", "--help", "Show help") do
          puts p
          exit 0
        end
        # `doma export FILE` (mirroring `import FILE`) used to drop FILE
        # and dump to stdout with exit 0 — a backup that was never written.
        p.unknown_args do |before, after|
          stray = before + after
          unless stray.empty?
            raise Doma::ValidationError.new("unexpected argument '#{stray.first}' (use -o FILE to write to a file)")
          end
        end
      end
      # OptionParser would use the next filter as the filename, e.g.
      # `-o --exclude=private` would write every directory to disk.
      args.each_cons_pair do |flag, value|
        next unless flag == "-o" || flag == "--output"
        if value.starts_with?('-') && value != "-"
          raise Doma::ValidationError.new("#{flag} requires a file, got '#{value}'",
            hint: "use --output=FILE for a filename starting with '-'")
        end
      end
      parser.parse(args)

      # --json and --yaml are two output formats; with both set the later
      # flag silently won and the other was dropped. Reject the combination,
      # mirroring `list` and `tags`'s mutually-exclusive output formats so a
      # script that expected YAML can't quietly receive JSON instead.
      if json_set && yaml_set
        raise Doma::ValidationError.new(
          "--json and --yaml are mutually exclusive (pick one output format)"
        )
      end

      unless tags.empty? && excludes.empty?
        (tags + excludes).each do |pattern|
          if pattern.starts_with?('@')
            raise Doma::ValidationError.new("export accepts tags and globs only, got '#{pattern}'")
          end
          Doma::TagGlob.validate_selector!(pattern)
        end
        filter = Doma::Exporter::Filter.new(tags, excludes)
      end

      Doma::Database.open do |db|
        if raw = output
          expanded = Doma::Validator.expand_home(raw)
          stream = case expanded
                   when "/dev/stdout", "/dev/fd/1", "/proc/self/fd/1" then STDOUT
                   when "/dev/stderr", "/dev/fd/2", "/proc/self/fd/2" then STDERR
                   end
          path = Doma::Validator.canonicalize(expanded)
          validate_output_path!(path, output_info: stream.try(&.info))
          if stream
            # Use the open descriptor even if a shell redirected it to a file.
            io_error { Doma::Exporter.write(db, format, stream, portable, filter) }
          elsif File.exists?(path) && !File.file?(path)
            # A device or pipe can't take a temp file
            # beside it or be renamed over: write straight through, and
            # keep the success line out of what may be the data stream.
            io_error { File.open(path, "w") { |f| Doma::Exporter.write(db, format, f, portable, filter) } }
          else
            io_error do
              Doma::AtomicFile.write(path) { |file| Doma::Exporter.write(db, format, file, portable, filter) }
            end
            Doma::Logger.success "exported to #{path}"
          end
        else
          validate_database_overlap!("/dev/stdout", STDOUT.info)
          Doma::Exporter.write(db, format, STDOUT, portable, filter)
        end
      end
    end

    # Catch the obviously-bad output paths up front with a clean
    # ValidationError, so the user gets "output path is a directory"
    # instead of the raw rename/open error the runtime would surface.
    private def validate_output_path!(path : String, *, output_info : File::Info? = nil)
      if Doma::Validator.directory?(path)
        raise Doma::ValidationError.new("output path is a directory: #{path}")
      end
      parent = File.dirname(path)
      unless Doma::Validator.directory?(parent)
        raise Doma::ValidationError.new("output directory does not exist: #{parent}")
      end

      validate_database_overlap!(path, output_info || File.info?(path))
    end

    private def validate_database_overlap!(path : String, output_info : File::Info?)
      database = Doma::Validator.canonicalize(Doma::Config.db_path)
      # Compare the files too, since a case-insensitive filesystem can
      # resolve a differently spelled path to the same database file.
      {database, "#{database}-wal", "#{database}-shm", "#{database}-journal"}.each do |protected_path|
        if path == protected_path || (output_info && File.info?(protected_path).try(&.same_file?(output_info)))
          raise Doma::ValidationError.new("output path overlaps the active database: #{path}")
        end
      end
    end

    # Translates IO failures into a friendly Doma::Error so the runner's
    # generic rescue (which prints "internal error:") never sees them.
    private def io_error(&)
      yield
    rescue ex : IO::Error
      raise Doma::Error.new("export failed: #{ex.message}")
    end
  end
end
