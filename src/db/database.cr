require "db"
require "file_utils"
require "sqlite3"
require "../models/entry"
require "../utils/config"
require "../utils/errors"
require "../utils/sql"
require "../utils/suggester"
require "../utils/tag_glob"
require "../utils/validator"
require "./migrations"

# crystal-sqlite3 opens every transaction with a plain deferred `BEGIN`.
# All of doma's transactions read then write, so under WAL a concurrent
# commit between the two makes the lock upgrade fail with SQLITE_BUSY
# immediately — `busy_timeout` never applies to that case. Taking the
# write lock up front lets concurrent `doma add`/`rm` wait their turn.
class SQLite3::Connection
  def perform_begin_transaction
    prepared.exec "BEGIN IMMEDIATE"
  end
end

module Doma
  # Thin wrapper over the SQLite handle. All multi-statement writes run inside
  # a transaction so a partial failure can never leave dangling tag rows or
  # half-applied imports.
  #
  # The class is split across `db/database/` for readability — connection
  # lifecycle lives here; the rest is grouped by concern into reopened-class
  # partials that all merge back into this one type:
  #   sql_fragments — shared SQL string constants (TTL predicates, joins)
  #   mutations     — add / remove / move / rename / clear
  #   maintenance   — dead-path detection, prune, orphan cleanup
  #   queries       — list / search / stats and the row-mapping helpers
  class Database
    getter db : DB::Database

    def self.open(path : String? = nil) : Database
      configured = Doma::Config.db_path
      target = path || configured
      Doma::Config.ensure_home! if target == configured

      # Catch obvious misconfigurations up front so the user gets a
      # clean ConfigError instead of an empty-message
      # `DB::ConnectionRefused` from the SQLite layer.
      info = File.info?(target)
      if info.try(&.directory?)
        raise Doma::ConfigError.new("DOMA_DB points at a directory, not a file: #{target}")
      end

      # Doma is a read/write tool — every command path can mutate state
      # (even `cd`, which bumps `last_used_at`). On a non-writable file
      # SQLite happily opens the connection and then segfaults during
      # statement finalization once a write is attempted, so we surface
      # the failure here while we still have a clean stack.
      if info
        unless File::Info.writable?(target)
          raise Doma::ConfigError.new("database file is not writable: #{target}")
        end
        # A non-SQLite file only surfaces as an opaque
        # `DB::ConnectionRefused`, which the retry loop below would
        # mistake for lock contention and spin on for ~2.5s.
        unless sqlite_file?(target, info.size)
          raise Doma::ConfigError.new("not a SQLite database: #{target}")
        end
        # WAL must create `-wal`/`-shm` next to the file; in a read-only
        # directory that fails as the same opaque ConnectionRefused.
        # Already-present sidecars are fine. SQLite follows symlinks, so
        # the sidecars live next to the real file, not the link.
        real = File.realpath(target)
        parent = File.dirname(real)
        unless File::Info.writable?(parent) || (File.exists?("#{real}-wal") && File.exists?("#{real}-shm"))
          raise Doma::ConfigError.new("database directory is not writable (WAL needs it): #{parent}")
        end
      else
        parent = File.dirname(target)
        exists = Dir.exists?(parent)
        if exists && !File::Info.writable?(parent)
          raise Doma::ConfigError.new("cannot create database in non-writable directory: #{parent}")
        end
        # Same opaque-error trap for a missing parent (`DOMA_DB` /
        # `db_path` pointing into a directory that doesn't exist yet).
        unless exists
          begin
            FileUtils.mkdir_p(parent)
          rescue File::AlreadyExistsError
            # Lost the check-then-create race to a concurrent first run.
          rescue ex
            raise Doma::ConfigError.new("cannot create database directory (#{parent}): #{ex.message}")
          end
        end
      end

      # DSN-encoded pragmas apply on every pool connection (setting them
      # once via `db.exec PRAGMA …` only affects whichever connection ran
      # the exec). The trio matters:
      #   - foreign_keys=on   →  CASCADE actually fires on directory delete
      #   - journal_mode=wal  →  readers don't block the writer, and the
      #                          writer doesn't block readers — important
      #                          when the user has doma open in several
      #                          shells at once
      #   - busy_timeout      →  on lock contention, sleep-retry for up to
      #                          5s instead of failing immediately
      #
      # Retry the initial open: when several `doma` processes hit a
      # brand-new database simultaneously, the per-connection
      # `PRAGMA journal_mode=wal` runs *before* `busy_timeout` takes
      # effect, so a contended WAL bootstrap surfaces as
      # `DB::ConnectionRefused` instead of silently waiting. Once the
      # first process has set up the WAL files, subsequent opens are
      # fine — a short backoff loop is enough to ride that out.
      migrate(open_with_retry(target))
    rescue ex : File::Error
      # The stat checks above raise on EACCES (non-traversable parent)
      # before any of them can produce a clean message.
      raise Doma::ConfigError.new("cannot access database path (#{target}): #{ex.message}")
    end

    # Block form: open the database, yield it, and always close it — the
    # stdlib `File.open`-style idiom that replaces the hand-rolled
    # `db = open; begin … ensure db.close end` boilerplate at call sites.
    # Returns whatever the block returns.
    def self.open(path : String? = nil, *, preview : Bool = false, &)
      db = preview ? open_preview(path || Doma::Config.db_path) : open(path)
      begin
        yield db
      ensure
        db.close
      end
    end

    def self.open_memory : Database
      migrate(DB.open("sqlite3://%3Amemory%3A?foreign_keys=on&max_pool_size=1"))
    end

    # Preview against the live database without changing its journal mode
    # or upgrading its schema. Only legacy files need an in-memory copy.
    private def self.open_preview(path : String) : Database
      return open_memory unless info = File.info?(path)
      raise Doma::ConfigError.new("DOMA_DB points at a directory, not a file: #{path}") if info.directory?
      return open_memory if info.size.zero?
      raise Doma::ConfigError.new("not a SQLite database: #{path}") unless sqlite_file?(path, info.size)

      source = DB.open("sqlite3://#{encoded_path(path)}?busy_timeout=5000&max_pool_size=1")
      source.exec("PRAGMA query_only=ON")
      version = source.scalar("PRAGMA user_version").as(Int64)
      return new(source) if version == Migrations::CURRENT_VERSION

      # SQLite's backup API includes changes in the WAL. Copying the
      # database file directly would miss them.
      copy = DB.open("sqlite3://%3Amemory%3A?foreign_keys=on&max_pool_size=1")
      source.using_connection do |from|
        copy.using_connection do |to|
          from.as(SQLite3::Connection).dump(to.as(SQLite3::Connection))
        end
      end
      source.close
      source = nil
      Migrations.run(copy)
      new(copy)
    rescue ex
      source.try &.close
      copy.try &.close
      raise ex if ex.is_a?(Doma::Error)
      raise Doma::ConfigError.new("cannot preview database (#{path}): #{ex.message}")
    end

    private def self.encoded_path(path : String) : String
      URI.encode_www_form(path).gsub("%2F", "/")
    end

    private def self.migrate(raw : DB::Database) : Database
      Migrations.run(raw)
      new(raw)
    rescue ex
      raw.close
      raise ex
    end

    # An empty file is fine — SQLite initializes it on first write.
    private def self.sqlite_file?(path : String, size : Int64) : Bool
      return true if size.zero?
      return false if size < 16
      File.open(path, &.read_string(16)) == "SQLite format 3\0"
    end

    private OPEN_MAX_ATTEMPTS = 25
    private OPEN_BACKOFF      = 100.milliseconds

    private def self.open_with_retry(target : String) : DB::Database
      attempt = 0
      loop do
        attempt += 1
        begin
          # crystal-sqlite3 URI-decodes the filename (`#`/`?` cut it, `+`
          # becomes a space), so encode it; `/` stays literal.
          return DB.open("sqlite3://#{encoded_path(target)}?foreign_keys=on&journal_mode=wal&busy_timeout=5000")
        rescue ex : DB::ConnectionRefused
          raise wrap_open_error(target, ex) if attempt >= OPEN_MAX_ATTEMPTS
          sleep OPEN_BACKOFF
        rescue ex
          raise wrap_open_error(target, ex)
        end
      end
    end

    private def self.wrap_open_error(target : String, ex : Exception) : Doma::Error
      message = ex.message.presence || ex.class.name
      Doma::Error.new("cannot open database (#{target}): #{message}")
    end

    def initialize(@db : DB::Database)
    end

    def close
      @db.close
    end
  end
end

require "./database/sql_fragments"
require "./database/mutations"
require "./database/maintenance"
require "./database/queries"
