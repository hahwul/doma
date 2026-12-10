module Doma::AtomicFile
  def self.write(path : String, &)
    temporary = File.tempfile(".doma-", ".tmp", dir: File.dirname(path))
    begin
      yield temporary
    ensure
      temporary.close
    end
    File.rename(temporary.path, path)
  rescue ex
    File.delete?(temporary.path) if temporary
    raise ex
  end
end
