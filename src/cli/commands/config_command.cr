require "option_parser"
require "yaml"
require "../../utils/config"
require "../../utils/errors"
require "../../utils/logger"
require "../../utils/suggester"

module Doma::CLI
  # `doma config <get|set|unset|list|edit|path>` — surface the
  # ~/.config/doma/config.yml settings to the CLI so users don't have to
  # grep the source for available keys or hand-edit YAML.
  class ConfigCommand
    # Schema-light registry. Each entry knows how to coerce a string value
    # to its target type and how to render the current value back out.
    # Keeping this explicit (rather than reflective) makes the allow-list
    # for `set` obvious at a glance.
    KEYS = [
      "db_path",
      "selector",
      "auto_tag.basename",
      "auto_tag.git",
      "auto_tag.project",
    ]

    # Also referenced by `setup completion`, so the action list in the
    # generated completion scripts can't drift from the dispatcher below.
    ACTIONS = %w[get set unset list edit path]

    # Derived from the enum so a new mode is accepted by `config set`
    # the moment it exists.
    SELECTOR_VALUES = Doma::Settings::SelectorMode.values.map(&.to_s.downcase)

    def run(args : Array(String))
      action = args.shift?
      case action
      when nil, "-h", "--help", "help"
        print_help
      when "get"
        cmd_get(args)
      when "set"
        cmd_set(args)
      when "unset"
        cmd_unset(args)
      when "list", "ls"
        cmd_list(args)
      when "edit"
        cmd_edit(args)
      when "path"
        cmd_path(args)
      else
        Doma::Logger.error "unknown config action '#{action}'"
        if suggestion = Doma::Suggester.suggest(action, ACTIONS)
          STDERR.puts "  Did you mean '#{suggestion}'?"
        end
        STDERR.puts "Run 'doma config --help' to see actions."
        exit 1
      end
    end

    private def print_help
      puts "Usage: doma config <action> [args]"
      puts ""
      puts "Actions:"
      puts "  get <key>            Print current value (default if unset)"
      puts "  set <key> <value>    Persist value to config.yml"
      puts "  unset <key>          Remove the key (revert to default)"
      puts "  list                 Show all settings with their source"
      puts "  edit                 Open config.yml in $EDITOR / $VISUAL"
      puts "  path                 Print the resolved config path"
      puts ""
      puts "Keys:"
      KEYS.each { |k| puts "  #{k}" }
      puts ""
      puts "Note: `set`/`unset` rewrite config.yml and do not preserve"
      puts "comments. Use `doma config edit` for hand-edits with comments."
    end

    # ------------------------------------------------------------------
    # Actions
    # ------------------------------------------------------------------

    private def cmd_get(args : Array(String))
      key = require_arg(args, "key", "doma config get <key>")
      reject_extra!(args)
      validate_key!(key)
      puts effective_value(load_file, key)
    end

    private def cmd_set(args : Array(String))
      key = require_arg(args, "key", "doma config set <key> <value>")
      raw = require_arg(args, "value", "doma config set <key> <value>")
      reject_extra!(args)
      validate_key!(key)
      coerced = coerce(key, raw)

      update_file(key, coerced)
      Doma::Logger.success "set #{key} = #{coerced}"
    end

    private def cmd_unset(args : Array(String))
      key = require_arg(args, "key", "doma config unset <key>")
      reject_extra!(args)
      validate_key!(key)
      settings, repaired = load_for_write(key)
      if (!settings[key].nil? || repaired) && update_file(key, nil)
        Doma::Logger.success "unset #{key}"
      else
        Doma::Logger.info "#{key} was not set (already default)"
      end
    end

    private def cmd_list(args : Array(String))
      parse_no_flags(args, "Usage: doma config list")

      settings = load_file
      width = KEYS.max_of(&.size)
      KEYS.each do |key|
        source = setting_source(settings, key)
        marker = source == "default" ? " " : "*"
        value = effective_value(settings, key)
        value = "(empty)" if value.empty?
        puts "#{marker} #{key.ljust(width)}  #{value.ljust(8)}  (#{source})"
      end
      puts ""
      puts "* = customized (config file #{Doma::Config.config_path})"
    end

    private def cmd_edit(args : Array(String))
      parse_no_flags(args, "Usage: doma config edit")

      Doma::Config.ensure_home!
      path = Doma::Config.config_path
      # Seed an empty file so $EDITOR doesn't open a non-existent path
      # (Vim/etc handle it, but seeding makes intent obvious).
      unless File.exists?(path)
        write_or_config_error(path) do
          Dir.mkdir_p(File.dirname(path))
          File.write(path, "")
        end
      end

      # `.presence`: a set-but-empty VISUAL must not hide a valid EDITOR.
      editor = ENV["VISUAL"]?.presence || ENV["EDITOR"]?.presence
      if editor.nil? || editor.strip.empty?
        raise Doma::ConfigError.new(
          "no editor configured: set $VISUAL or $EDITOR (e.g. `export EDITOR=nano`)"
        )
      end
      # Editors with arguments ("code --wait") are common; with a space in
      # the command Crystal won't append "${@}" itself and raises instead.
      status = Process.run(%(#{editor} "${@}"), [path], shell: true, input: STDIN, output: STDOUT, error: STDERR)
      exit(status.exit_code? || 128 + (status.exit_signal?.try(&.value) || 0)) unless status.success?

      # Validate the post-edit file so users learn about syntax errors
      # immediately instead of on the next `doma <cmd>`.
      begin
        Doma::Settings.load(path)
        Doma::Logger.success "saved #{path}"
      rescue ex : Doma::ConfigError
        Doma::Logger.error ex.message || "invalid config"
        STDERR.puts "  Run `doma config edit` again to fix."
        exit 5
      end
    end

    private def cmd_path(args : Array(String))
      parse_no_flags(args, "Usage: doma config path")
      puts Doma::Config.config_path
    end

    # ------------------------------------------------------------------
    # Validation / coercion
    # ------------------------------------------------------------------

    private def validate_key!(key : String)
      return if KEYS.includes?(key)
      hint = if suggestion = Doma::Suggester.suggest(key, KEYS)
               "did you mean '#{suggestion}'?"
             else
               "valid keys: #{KEYS.join(", ")}"
             end
      raise Doma::ValidationError.new("unknown config key '#{key}'", hint)
    end

    # Coerce a raw CLI string into the value type the schema expects.
    private def coerce(key : String, raw : String) : String | Bool
      case key
      when "db_path"
        if raw.blank?
          raise Doma::ValidationError.new(
            "db_path cannot be empty",
            "use `doma config unset db_path` to revert to the default"
          )
        end
        raw
      when "selector"
        v = raw.downcase
        unless SELECTOR_VALUES.includes?(v)
          raise Doma::ValidationError.new(
            "invalid value for selector: '#{raw}'",
            "allowed: #{SELECTOR_VALUES.join(", ")}"
          )
        end
        v
      when "auto_tag.basename", "auto_tag.git", "auto_tag.project"
        parse_bool(key, raw)
      else
        raise Doma::ValidationError.new("unsupported key '#{key}'")
      end
    end

    private def parse_bool(key : String, raw : String) : Bool
      case raw.downcase
      when "true", "yes", "y", "1", "on"  then true
      when "false", "no", "n", "0", "off" then false
      else
        raise Doma::ValidationError.new(
          "invalid bool for #{key}: '#{raw}'",
          "allowed: true, false (also yes/no, on/off, 1/0)"
        )
      end
    end

    # ------------------------------------------------------------------
    # File I/O
    # ------------------------------------------------------------------

    # Read the file fresh — `Settings.current` may be cached from before
    # the most recent set. `Settings.load` raises the same ConfigError
    # shapes every other command sees for a malformed file.
    private def load_file : Doma::Settings
      Doma::Settings.load(Doma::Config.config_path)
    end

    # `set`/`unset` must be able to fix the very key that breaks the
    # strict load (`selector: bogus`), so on failure retry with that key
    # dropped. Returns whether that repair happened; any other breakage
    # re-raises the original error.
    private def load_for_write(key : String, path : String = Doma::Config.config_path) : {Doma::Settings, Bool}
      {Doma::Settings.load(path), false}
    rescue ex : Doma::ConfigError
      begin
        node = Doma::Settings.config_document(File.read(path), path)
        raise ex unless node
        root = YAML::Any.new(YAML::ParseContext.new, node).as_h
        head, _, tail = key.partition('.')
        parent = tail.empty? ? root : root[YAML::Any.new(head)]?.try(&.as_h?)
        raise ex unless parent && parent.delete(YAML::Any.new(tail.empty? ? head : tail))
        {Doma::Settings.from_yaml(root.to_yaml), true}
      rescue
        raise ex
      end
    end

    private def update_file(key : String, value : String | Bool | Nil) : Bool
      Doma::Config.ensure_home!
      path = Doma::Config.config_path
      # Write through a symlinked config (dotfiles) instead of replacing
      # the link, and make sure a custom DOMA_CONFIG's directory exists.
      path = File.realpath(path) if File.symlink?(path) && File.exists?(path)
      write_or_config_error(path) do
        Dir.mkdir_p(File.dirname(path))
        # Lock a stable file because the config itself is replaced by rename.
        File.open("#{path}.lock", "a", perm: 0o600) do |lock|
          lock.flock_exclusive
          settings, repaired = load_for_write(key, path)
          next false if value.nil? && settings[key].nil? && !repaired

          settings[key] = value
          write_file(path, settings)
          true
        end
      end
    end

    private def write_file(path : String, settings : Doma::Settings)
      # Write atomically so a crash mid-write doesn't truncate the file.
      tmp = "#{path}.#{Process.pid}.tmp"
      begin
        File.write(tmp, settings.to_yaml)
        File.rename(tmp, path)
      ensure
        File.delete?(tmp)
      end
      # Invalidate the memoized Settings so later reads see the new values.
      Doma::Settings.current = nil
    end

    private def effective_value(settings : Doma::Settings, key : String) : String
      case key
      when "db_path"           then Doma::Config.db_path(settings)
      when "selector"          then settings.selector.to_s.downcase
      when "auto_tag.basename" then settings.auto_tag.basename.to_s
      when "auto_tag.git"      then settings.auto_tag.git.to_s
      when "auto_tag.project"  then settings.auto_tag.project.to_s
      else                          ""
      end
    end

    private def setting_source(settings : Doma::Settings, key : String) : String
      if key == "db_path"
        return "environment" if ENV["DOMA_DB"]?.presence
        return settings.db_path.presence ? "file" : "default"
      end
      settings[key].nil? ? "default" : "file"
    end

    # ------------------------------------------------------------------
    # Misc
    # ------------------------------------------------------------------

    # The flagless actions still reject unknown options (OptionParser
    # raises) and answer `-h`.
    private def parse_no_flags(args : Array(String), banner : String)
      OptionParser.parse(args) do |p|
        p.banner = banner
        p.on("-h", "--help", "Show help") do
          puts p
          exit 0
        end
      end
      reject_extra!(args)
    end

    # Read-only stores (Nix/home-manager symlinks) or a DOMA_CONFIG in an
    # unwritable dir: a clean ConfigError (exit 5), not an internal error.
    private def write_or_config_error(path : String, &)
      yield
    rescue ex : IO::Error
      raise Doma::ConfigError.new("cannot write config (#{path}): #{ex.message}")
    end

    # Unquoted `set db_path ~/my dir/x.db` must not persist a truncated path.
    private def reject_extra!(args : Array(String))
      raise Doma::ValidationError.new("unexpected argument '#{args.first}'") unless args.empty?
    end

    private def require_arg(args : Array(String), name : String, usage : String) : String
      args.shift? || raise Doma::ValidationError.new("missing #{name}", "Usage: #{usage}")
    end
  end
end
