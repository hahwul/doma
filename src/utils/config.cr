require "file_utils"
require "yaml"
require "./errors"
require "./validator"

module Doma
  # Static path helpers (env-aware). The `Settings` struct below holds the
  # parsed user config (~/.config/doma/config.yml).
  module Config
    extend self

    DEFAULT_DIR = "~/.config/doma"

    # `home: true` is what teaches `File.expand_path` to actually substitute
    # `~` for `$HOME`. Without it, `~/.config/doma` is taken literally and
    # creates a `~` directory inside the cwd — a real bug we shipped earlier.
    #
    # `.presence` treats a set-but-blank `DOMA_HOME=""` as unset: without it
    # the empty string is truthy and `File.expand_path("")` resolves to the
    # cwd, silently scattering the db/config into whatever directory the
    # command happened to run from. Same guard `db_path` already carries.
    def home : String
      Validator.expand_home(ENV["DOMA_HOME"]?.presence || DEFAULT_DIR)
    end

    def config_path : String
      # Blank `DOMA_CONFIG=""` is treated as unset (see `home`); otherwise it
      # would resolve to the cwd and be used as the config *file* path.
      explicit = ENV["DOMA_CONFIG"]?.presence
      return Validator.expand_home(explicit) if explicit
      File.join(home, "config.yml")
    end

    def db_path(settings : Settings? = nil) : String
      # A blank value on either source (`DOMA_DB=""`, `db_path: ""` in
      # config.yml, or `config set db_path ""`) used to be truthy and
      # resolve to the cwd via `File.expand_path("")`, breaking every
      # subsequent command with "DOMA_DB points at a directory". Treat
      # blanks as unset on both sources.
      if env = ENV["DOMA_DB"]?.presence
        return Validator.expand_home(env)
      end
      if cfg = (settings || Settings.current).db_path.try(&.presence)
        # A relative `db_path` is relative to the config file, not the
        # cwd — otherwise every directory silently gets its own empty db.
        cfg = File.join(File.dirname(config_path), cfg) unless Validator.cwd_independent?(cfg)
        return Validator.expand_home(cfg)
      end
      File.join(home, "doma.db")
    end

    # Make sure the home directory exists, translating the common
    # misconfiguration ("$DOMA_HOME points at a regular file") into a
    # ConfigError with a clear message instead of letting the
    # `mkdir_p`'s raw "Unable to create directory" leak as an internal
    # error.
    def ensure_home!
      target = home
      if File.file?(target)
        raise ConfigError.new(
          "DOMA_HOME points at a file, not a directory: #{target}"
        )
      end
      FileUtils.mkdir_p(target, mode: 0o700)
    rescue ex : ConfigError
      raise ex
    rescue ex
      # `mkdir_p` checks then creates, so concurrent first runs race: the
      # loser gets EEXIST for a directory that is there by now.
      return if ex.is_a?(File::AlreadyExistsError) && Dir.exists?(home)
      raise ConfigError.new("cannot create DOMA_HOME (#{target}): #{ex.message}")
    end
  end

  # Persisted user preferences. Values are nil when unset so `config list`
  # can tell "user explicitly chose this" from "fall back to built-in
  # default", and `config set/unset` can round-trip through `to_yaml`
  # (which skips nils). The plain getters apply the defaults.
  class Settings
    include YAML::Serializable
    include YAML::Serializable::Strict

    enum SelectorMode
      Auto    # interactive picker if STDIN is a TTY, else first
      Builtin # force the interactive picker
      First   # always pick the first match (scriptable)
    end

    # Parses through the enum itself so a bad value keeps the
    # "Unknown enum … value" error `format_parse_error` translates; a
    # bare `SelectorMode?` union only says "Couldn't parse".
    module SelectorConverter
      def self.from_yaml(ctx : YAML::ParseContext, node : YAML::Nodes::Node) : SelectorMode
        SelectorMode.new(ctx, node)
      end

      def self.to_yaml(value : SelectorMode, yaml : YAML::Nodes::Builder)
        value.to_yaml(yaml)
      end
    end

    property db_path : String? = nil
    @[YAML::Field(converter: Doma::Settings::SelectorConverter)]
    setter selector : SelectorMode? = nil
    setter auto_tag : AutoTag? = nil

    def selector : SelectorMode
      @selector || SelectorMode::Auto
    end

    # Read-only view when unset: write through `self["auto_tag.git"] =`,
    # not this fresh default object.
    def auto_tag : AutoTag
      @auto_tag || AutoTag.new
    end

    class AutoTag
      include YAML::Serializable
      include YAML::Serializable::Strict

      setter basename : Bool? = nil
      setter git : Bool? = nil
      setter project : Bool? = nil

      def basename : Bool
        !!@basename
      end

      def git : Bool
        !!@git
      end

      def project : Bool
        !!@project
      end

      def initialize
      end
    end

    def initialize
    end

    # Dotted-key access for `doma config`: nil means unset. Keys are
    # validated by the caller against `ConfigCommand::KEYS`.
    def [](key : String) : (String | Bool)?
      case key
      when "db_path"           then @db_path
      when "selector"          then @selector.try(&.to_s.downcase)
      when "auto_tag.basename" then @auto_tag.try { |a| a.@basename }
      when "auto_tag.git"      then @auto_tag.try { |a| a.@git }
      when "auto_tag.project"  then @auto_tag.try { |a| a.@project }
      end
    end

    # Pass nil to unset. Values arrive already coerced by `ConfigCommand`.
    def []=(key : String, value : (String | Bool)?)
      case key
      when "db_path"  then @db_path = value.as(String?)
      when "selector" then @selector = value.as(String?).try { |v| SelectorMode.parse(v) }
      when "auto_tag.basename", "auto_tag.git", "auto_tag.project"
        tag = @auto_tag || AutoTag.new
        case key
        when "auto_tag.git"     then tag.git = value.as(Bool?)
        when "auto_tag.project" then tag.project = value.as(Bool?)
        else                         tag.basename = value.as(Bool?)
        end
        # Drop the parent map once its last child is unset.
        @auto_tag = tag.@basename.nil? && tag.@git.nil? && tag.@project.nil? ? nil : tag
      end
    end

    @@current : Settings? = nil

    def self.current : Settings
      @@current ||= load(Doma::Config.config_path)
    end

    # Test/spec hook. Pass nil to fall back to disk lookup again.
    def self.current=(value : Settings?)
      @@current = value
    end

    def self.load(path : String) : Settings
      return new unless File.exists?(path)
      # `File.exists?` is true for directories too — `DOMA_CONFIG`
      # pointing at one would otherwise surface as a raw EISDIR
      # "internal error" from the read below.
      unless File.file?(path)
        raise ConfigError.new("config path is not a file: #{path}")
      end
      node = config_document(File.read(path), path)
      node ? new(YAML::ParseContext.new, node) : new
    rescue ex : YAML::ParseException
      raise ConfigError.new(format_parse_error(path, ex))
    rescue ex : YAML::Error
      raise ConfigError.new("invalid config (#{path}): #{ex.message}")
    rescue ex : IO::Error
      # Permission denied and friends — same actionable shape as a
      # parse failure instead of leaking an internal error.
      raise ConfigError.new("cannot read config (#{path}): #{ex.message}")
    end

    # Validate the whole stream before callers read or repair its settings.
    def self.config_document(content : String, path : String) : YAML::Nodes::Node?
      documents = YAML::Nodes.parse_all(content)
      if documents.size > 1
        raise ConfigError.new("invalid config (#{path}): expected one YAML document")
      end
      documents.first?.try(&.nodes.first)
    end

    # Wrap the raw YAML parser message in something a user can act on.
    # The library message already includes `at line N, column M`, but
    # "Unknown yaml attribute" reads as jargon — translate to plain
    # English and append the list of valid keys so the user can self-fix.
    private def self.format_parse_error(path : String, ex : YAML::ParseException) : String
      raw = ex.message || ex.class.name
      location = "line #{ex.line_number}"
      location += ", column #{ex.column_number}" if ex.column_number > 0

      detail =
        case raw
        when /Unknown yaml attribute: (\S+)/
          key = $1
          "unknown key '#{key}' (known: #{VALID_KEYS.join(", ")})"
        when /Unknown enum (?:[\w:]+::)?(\w+) value: "([^"]+)"/
          short_name = $1
          value = $2
          allowed = ENUM_VALUES[short_name]?
          allowed ? "invalid value '#{value}' (allowed: #{allowed.join(", ")})" : "invalid enum value '#{value}'"
        when /Expected (\w+), not (?:[\w:]+::)?(\w+)/
          "expected #{$1}, got #{$2.downcase}"
        when /Couldn't parse \((?:[\w:]+::)?(\w+) \| Nil\)/
          # A nilable field given the wrong shape (`auto_tag: 5`).
          "invalid value (expected #{EXPECTED_SHAPES[$1]? || $1.downcase})"
        else
          raw
        end

      "invalid config (#{path}, #{location}): #{detail}"
    end

    # Keep these aligned with the @[YAML::Field] declarations above —
    # surfaced in error messages so users can self-correct typos in their
    # config without grepping source.
    VALID_KEYS  = %w[db_path selector auto_tag]
    ENUM_VALUES = {
      "SelectorMode" => SelectorMode.values.map(&.to_s.downcase),
    }
    EXPECTED_SHAPES = {
      "AutoTag" => "basename / git / project, each true or false",
      "Bool"    => "true or false",
      "String"  => "a string",
    }
  end
end
