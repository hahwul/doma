require "json"
require "../utils/atomic_file"

module Doma::Trash
  # The trash lock serializes changes to JSONL. A small sidecar records the
  # transition, and a token changes in the SAME transaction as the directory
  # rows. This distinguishes rollback from commit even after SIGKILL.
  private struct Journal
    include JSON::Serializable

    getter previous : String
    getter token : String
    getter offset : Int64?
    getter restored : Entry?
    getter count : Int32

    def initialize(@previous, @offset = nil, @restored = nil, @count = 0)
      @token = Random::Secure.hex(16)
    end

    def self.path
      File.join(Config.home, "trash.pending")
    end

    # One marker per trash store, including when multiple homes share a
    # DOMA_DB. Initialize it before starting the first directory transaction
    # so recovery can distinguish a rollback from a different database.
    def self.current(db : Database) : String
      db.db.exec("CREATE TABLE IF NOT EXISTS trash_commits (home TEXT PRIMARY KEY, token TEXT NOT NULL)")
      home = File.realpath(Config.home)
      db.db.exec("INSERT OR IGNORE INTO trash_commits VALUES (?, ?)", home, Random::Secure.hex(16))
      db.db.query_one("SELECT token FROM trash_commits WHERE home = ?", home, as: String)
    end

    def prepare(cnn : DB::Connection)
      result = cnn.exec("UPDATE trash_commits SET token = ? WHERE home = ? AND token = ?",
        token, File.realpath(Config.home), previous)
      raise ConflictError.new("trash state changed") unless result.rows_affected == 1
      AtomicFile.write(Journal.path) do |io|
        to_json(io)
        io.flush
        io.fsync
      end
    end

    def committed?(db : Database) : Bool
      if db.db.query_one?("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'trash_commits'", as: Int32)
        current = db.db.query_one?("SELECT token FROM trash_commits WHERE home = ?", File.realpath(Config.home), as: String)
        return true if current == token
        return false if current == previous
      end
      raise ConfigError.new("pending trash operation belongs to another database or home")
    end
  end

  # Idempotent across another interruption between file repair and unlink.
  # Never inspect an arbitrary database path from the sidecar.
  private def recover!(db : Database)
    journal = Journal.from_json(File.read(Journal.path))
    if journal.committed?(db)
      if entry = journal.restored
        remaining = read_all
        if remaining.size == journal.count
          index = remaining.rindex(entry) || raise ConfigError.new("pending restore no longer matches trash")
          remaining.delete_at(index)
          rewrite!(remaining)
        elsif remaining.size != journal.count - 1
          raise ConfigError.new("trash changed during pending restore")
        end
      end
    elsif offset = journal.offset
      File.open(file_path, "r+") do |io|
        raise ConfigError.new("trash shorter than pending operation") if io.size < offset
        io.truncate(offset)
        io.fsync
      end
    end
    File.delete(Journal.path)
  rescue ex : JSON::Error | DB::Error | SQLite3::Exception | IO::Error
    raise ConfigError.new("cannot recover pending trash operation: #{ex.message}")
  end
end
