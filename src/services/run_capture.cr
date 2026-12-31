require "json"

module Doma
  # A sweep owns one spill file, regardless of the number of children or
  # streams. Each stream keeps its own ordered list of extents. The file is
  # unlinked on creation so SIGPIPE and forced exits leave no logs behind.
  class RunSpool
    alias Chunk = String | Tuple(Int64, Int32)

    @file : File?
    @written = 0_i64
    @lock = Mutex.new

    def initialize(@remaining = 1024 * 1024)
    end

    def store(data : Bytes) : Chunk
      @lock.synchronize do
        if data.size <= @remaining
          @remaining -= data.size
          return String.new(data)
        end
        file = @file ||= open_spill
        offset = @written
        file.write(data)
        @written += data.size
        {offset, data.size}
      end
    end

    private def open_spill : File
      file = File.tempfile("doma-run", ".tmp")
      File.delete(file.path)
      file.sync = true
      file
    rescue ex
      file.try &.close
      raise ex
    end

    # Replay starts only once every worker has finished writing.
    def load(chunk : Chunk) : String
      return chunk if chunk.is_a?(String)
      file = @file || raise IO::Error.new("missing run capture")
      offset, size = chunk
      file.seek(offset)
      file.read_string(size)
    end

    def close
      @file.try &.close
    end
  end

  class RunCapture < IO
    private BLOCK_SIZE = 64 * 1024

    @pending : IO::Memory?
    @chunks = [] of RunSpool::Chunk
    @failure : IO::Error?

    def initialize(@spool : RunSpool)
    end

    def read(slice : Bytes) : Int32
      raise IO::Error.new("write-only capture")
    end

    def write(slice : Bytes) : Nil
      return if @failure
      return if slice.empty?
      pending = @pending ||= IO::Memory.new
      until slice.empty?
        count = Math.min(slice.size, BLOCK_SIZE - pending.size)
        pending.write(slice[0, count])
        slice = slice[count..]
        store_block(pending) if pending.size == BLOCK_SIZE
      end
    rescue ex : IO::Error
      # Keep draining both pipes until Process.run reaps the child, even
      # if the temporary filesystem runs out of space.
      @failure = ex
    end

    private def store_block(pending)
      data = pending.to_slice
      # Keep the last possible UTF-8 lead byte and its continuation
      # bytes together so per-block scrub never splits a valid character.
      if data.last < 0x80
        @chunks << @spool.store(data)
        pending.clear
        return
      end
      split = data.size - 1
      while split > data.size - 4 && (data[split] & 0xc0) == 0x80
        split -= 1
      end
      @chunks << @spool.store(data[0, split])
      tail = data[split..]
      pending.clear
      pending.write(tail)
    end

    def finish
      if failure = @failure
        raise failure
      end
      if pending = @pending
        @chunks << @spool.store(pending.to_slice) unless pending.empty?
        @pending = nil
      end
      self
    end

    def to_json(json : JSON::Builder) : Nil
      json.string do |io|
        @chunks.each do |chunk|
          text = @spool.load(chunk)
          io << (text.ascii_only? ? text : text.scrub)
        end
      end
    end
  end
end
