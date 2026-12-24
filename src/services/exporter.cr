require "json"
require "yaml"
require "../db/database"
require "../utils/validator"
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

    private def each_entry(db : Doma::Database, &)
      current = nil
      db.each_snapshot_row do |(path, basename, tag, expires_at)|
        entry = current
        unless entry && entry.path == path
          yield entry if entry
          entry = Snapshot::Entry.new(path, [] of String, basename)
          current = entry
        end
        next unless tag
        entry.tags << tag
        if expires_at
          (entry.expirations ||= {} of String => Int64)[tag] = expires_at
        end
      end
      current.try { |entry| yield entry }
    end

    # `portable` makes the snapshot survive a different machine or user:
    # paths under the home directory are written `~/…` (which import has
    # always accepted) and git repos carry their `origin` URL.
    def build(db : Doma::Database, portable : Bool = false) : Snapshot
      entries = [] of Snapshot::Entry
      each_entry(db) { |entry| entries << entry }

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

    def write(db : Doma::Database, format : Format, io : IO, portable : Bool = false)
      case format
      in Format::Json
        if portable
          build(db, portable).to_json(io)
        else
          # Keep only the current directory while reading one SQLite
          # snapshot. Use the same entry serializer as portable exports.
          JSON.build(io) do |json|
            json.object do
              json.field "version", Snapshot::SCHEMA_VERSION
              json.field "generated_at", Time.utc.to_unix
              json.field "entries" do
                json.array { each_entry(db, &.to_json(json)) }
              end
            end
          end
        end
        io << '\n'
      in Format::Yaml
        write_yaml(db, io, portable)
      end
    end

    # Object#to_yaml builds a node tree for the entire document. Limit
    # that tree to one entry, keeping the standard field and quoting rules.
    private def write_yaml(db : Doma::Database, io : IO, portable : Bool)
      snapshot = build(db, portable) if portable
      YAML.build(io) do |yaml|
        yaml.mapping do
          yaml.scalar "version"
          yaml.scalar Snapshot::SCHEMA_VERSION
          yaml.scalar "generated_at"
          yaml.scalar Time.utc.to_unix
          yaml.scalar "entries"
          yaml.sequence do
            if snapshot
              snapshot.entries.each { |entry| emit_entry(yaml, entry) }
            else
              each_entry(db) { |entry| emit_entry(yaml, entry) }
            end
          end
        end
      end
    end

    private def emit_entry(yaml : YAML::Builder, entry : Snapshot::Entry)
      nodes = YAML::Nodes::Builder.new
      entry.to_yaml(nodes)
      nodes.document.nodes.first.to_yaml(yaml)
    end
  end
end
