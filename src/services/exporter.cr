require "json"
require "yaml"
require "../db/database"
require "../utils/validator"
require "../utils/tag_glob"
require "./git_detector"

module Doma
  # On-disk snapshot of the doma database. Lives in its own file so the
  # exporter, importer, and tests can all share a single source of truth for
  # the schema. The `version` field is what protects forward-compat — older
  # binaries refuse to load snapshots they can't fully understand.
  class Snapshot
    include JSON::Serializable
    include YAML::Serializable

    # v2 added the optional `expirations` field on Entry so TTL info
    # survives export/import round-trips. v1 snapshots are still
    # accepted: missing `expirations` simply means every tag is
    # permanent, which matches v1 semantics.
    SCHEMA_VERSION = 2

    property version : Int32
    property generated_at : Int64?
    property entries : Array(Entry)

    def initialize(@entries : Array(Entry), @version : Int32 = SCHEMA_VERSION, @generated_at : Int64? = Time.utc.to_unix)
    end

    class Entry
      include JSON::Serializable
      include YAML::Serializable

      property path : String
      property basename : String?
      property tags : Array(String) = [] of String
      # tag_name => expires_at (unix epoch seconds). Only emitted when
      # at least one tag has a TTL — keeps snapshots from common
      # permanent-only setups visually identical to v1.
      @[JSON::Field(emit_null: false)]
      @[YAML::Field(emit_null: false)]
      property expirations : Hash(String, Int64)? = nil
      # `origin` URL, written by `export --portable` so `import --clone` can
      # fetch the repo on a machine that doesn't have it. Optional and
      # additive — no schema bump: older binaries ignore the field.
      @[JSON::Field(emit_null: false)]
      @[YAML::Field(emit_null: false)]
      property remote : String? = nil

      def initialize(@path : String, @tags : Array(String), @basename : String? = nil, @expirations : Hash(String, Int64)? = nil, @remote : String? = nil)
      end
    end
  end

  module Exporter
    extend self

    enum Format
      Json
      Yaml
    end

    record Filter, includes : Array(String), excludes : Array(String) do
      def matches?(entry : Snapshot::Entry) : Bool
        TagGlob.satisfy?(entry.tags, includes, excludes)
      end
    end

    # Apply the selector to the complete set of live tags for each path.
    # Keep all its tags and deadlines together in the same SQLite read.
    private def each_entry(db : Doma::Database, filter : Filter?, &)
      matched = false
      each_snapshot_entry(db, filter.try(&.includes)) do |entry|
        next if filter && !filter.matches?(entry)
        matched = true
        yield entry
      end
      if filter && !matched
        raise NotFoundError.new("no directories match the export filters")
      end
    end

    private def each_snapshot_entry(db : Doma::Database, includes : Array(String)?, &)
      current = nil
      db.each_snapshot_row(includes, ordered_tags: false) do |(path, basename, tag, expires_at)|
        entry = current
        unless entry && entry.path == path
          yield order_tags(entry) if entry
          entry = Snapshot::Entry.new(path, [] of String, basename)
          current = entry
        end
        next unless tag
        entry.tags << tag
        if expires_at
          (entry.expirations ||= {} of String => Int64)[tag] = expires_at
        end
      end
      current.try { |entry| yield order_tags(entry) }
    end

    private def order_tags(entry : Snapshot::Entry) : Snapshot::Entry
      entry.expirations = Entry.sort_tags!(entry.tags, entry.expirations)
      entry
    end

    # `portable` makes the snapshot survive a different machine or user:
    # paths under the home directory are written `~/…` (which import has
    # always accepted) and git repos carry their `origin` URL.
    def build(db : Doma::Database, portable : Bool = false, filter : Filter? = nil) : Snapshot
      entries = [] of Snapshot::Entry
      each_entry(db, filter) { |entry| entries << entry }

      # Finish the read before running any potentially slow git probes.
      if portable
        home = Doma::Validator.canonicalize("~")
        home_prefix = "#{home}/"
        entries.each do |entry|
          path = entry.path
          entry.remote = Doma::GitDetector.origin_url(path)
          entry.path = path == home ? "~" : path.starts_with?(home_prefix) ? "~#{path.byte_slice(home.bytesize..)}" : path
        end
      end
      Snapshot.new(entries)
    end

    def write(db : Doma::Database, format : Format, io : IO, portable : Bool = false, filter : Filter? = nil)
      snapshot = build(db, portable, filter) if portable
      case format
      in Format::Json
        JSON.build(io) do |json|
          write_entries(db, json, snapshot, filter) { |entry| entry.to_json(json) }
          json.end_array
          json.end_object
        end
        io << '\n'
      in Format::Yaml
        YAML.build(io) do |yaml|
          write_entries(db, yaml, snapshot, filter) { |entry| emit_entry(yaml, entry) }
          yaml.end_sequence
          yaml.end_mapping
        end
      end
    end

    # Wait for the first match before emitting a header. A filtered miss
    # leaves stdout empty and aborts the atomic file write. An unfiltered
    # empty database still exports a valid snapshot with an empty array.
    private def write_entries(db, builder, snapshot, filter, &)
      if snapshot
        start_entries(builder)
        snapshot.entries.each { |entry| yield entry }
      else
        started = false
        each_entry(db, filter) do |entry|
          start_entries(builder) unless started
          started = true
          yield entry
        end
        start_entries(builder) unless started
      end
    end

    private def start_entries(json : JSON::Builder)
      json.start_object
      json.field "version", Snapshot::SCHEMA_VERSION
      json.field "generated_at", Time.utc.to_unix
      json.string "entries"
      json.start_array
    end

    private def start_entries(yaml : YAML::Builder)
      yaml.start_mapping
      yaml.scalar "version"
      yaml.scalar Snapshot::SCHEMA_VERSION
      yaml.scalar "generated_at"
      yaml.scalar Time.utc.to_unix
      yaml.scalar "entries"
      yaml.start_sequence
    end

    # Match String#to_yaml's quoting of numbers, nulls and booleans.
    private def emit_string(yaml : YAML::Builder, value : String)
      if YAML::Schema::Core.reserved_string?(value)
        yaml.scalar value, style: YAML::ScalarStyle::DOUBLE_QUOTED
      else
        yaml.scalar value
      end
    end

    private def emit_entry(yaml : YAML::Builder, entry : Snapshot::Entry)
      yaml.mapping do
        yaml.scalar "path"
        emit_string(yaml, entry.path)
        if base = entry.basename
          yaml.scalar "basename"
          emit_string(yaml, base)
        end
        yaml.scalar "tags"
        yaml.sequence { entry.tags.each { |tag| emit_string(yaml, tag) } }
        if deadlines = entry.expirations
          yaml.scalar "expirations"
          yaml.mapping do
            deadlines.each do |tag, expiry|
              emit_string(yaml, tag)
              yaml.scalar expiry
            end
          end
        end
        if remote = entry.remote
          yaml.scalar "remote"
          emit_string(yaml, remote)
        end
      end
    end
  end
end
