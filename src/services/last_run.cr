require "json"
require "../utils/atomic_file"
require "../utils/config"
require "../utils/logger"

module Doma
  # Failed paths from the most recent `doma run`, read back as the
  # `@failed` set. Last writer wins — two concurrent sweeps just race for
  # whose failures are remembered.
  module LastRun
    extend self

    def path : String
      File.join(Config.home, "last_run.json")
    end

    # Bookkeeping must never fail the sweep it records.
    def save(failed : Array(String) | Set(String)) : Nil
      Config.ensure_home!
      AtomicFile.write(path) { |file| failed.to_json(file) }
    rescue ex
      Logger.debug "could not record last run: #{ex.message}"
    end

    def failed_set : Set(String)
      File.open(path) { |file| Set(String).from_json(file) }
    rescue
      Set(String).new
    end

    def failed : Array(String)
      File.open(path) { |file| Array(String).from_json(file) }
    rescue
      [] of String
    end
  end
end
