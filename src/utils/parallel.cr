module Doma
  # Bounded-concurrency fan-out over a collection.
  #
  # doma's `status` and `run --parallel` both sweep a tagged directory
  # set by forking one subprocess per directory. That concurrency is a
  # *real* wall-clock win even though doma is built single-threaded (no
  # `-Dpreview_mt`): `Process.run` yields the fiber while the child runs,
  # so N children overlap on the one thread Crystal gives us and the
  # sweep finishes in roughly max(child) instead of sum(child) time.
  #
  # What does NOT belong here is fanning fibers over *blocking* syscalls
  # — `Dir.exists?`, `File.read`, SQLite driver calls. Those never yield,
  # so the fibers would serialize on the single thread anyway and you'd
  # pay channel + fiber overhead for zero overlap. Reach for this only
  # when each unit of work waits on async I/O (a subprocess or a socket).
  #
  # Workers claim indices from a shared counter, so at
  # most `jobs` fibers run at once — a 500-repo sweep never forks 500
  # children simultaneously and saturates the box. `jobs` is clamped to
  # `1..items.size`, so a 0-core helper return or an oversized `--jobs`
  # can't stall or over-subscribe.
  module Parallel
    extend self

    # Default concurrency for a sweep: one fiber per core, floored at 1 so
    # a helper that reports 0 cores can never yield an empty pool (which
    # would stall). Shared by `run --parallel` and `status`, both of which
    # default `--jobs` to it. IO-bound sweeps (git fetch, npm install) will
    # often want a different number — that's what `--jobs` overrides.
    def default_jobs : Int32
      {System.cpu_count.to_i, 1}.max
    end

    # Runs `block` over every item with at most `jobs` concurrent fibers,
    # returning results in INPUT order regardless of which item finishes
    # first. Use when the caller renders or tallies *after* the whole
    # sweep (e.g. `status`, which prints a path-sorted table once every
    # probe is in).
    #
    # If `block` raises for some item the exception is re-raised here
    # after the pool drains — workers always signal completion through an
    # `ensure`, so one raising item can never hang the sweep waiting on a
    # `done` that never arrives. When several items raise, the lowest
    # index wins, matching a sequential `map`'s fail-at-first behavior.
    def map(items : Indexable(T), jobs : Int32, &block : T -> U) : Array(U) forall T, U
      size = items.size
      return [] of U if size == 0

      slots = Array(U?).new(size, nil)
      each_index(size, jobs) { |i| slots[i] = block.call(items[i]) }

      # Every slot was written before its `done` signal, so the cast is
      # total; it only re-narrows `U?` back to `U` (and stays correct even
      # when `U` is itself nilable).
      Array(U).new(size) { |i| slots[i].as(U) }
    end

    # Each worker owns a distinct slot. The array must stay the same
    # size throughout and can be partially updated if the block raises.
    def map!(items : Array(T), jobs : Int32, &block : T -> T) : Array(T) forall T
      each_index(items.size, jobs) { |i| items[i] = block.call(items[i]) }
      items
    end

    private def each_index(size : Int32, jobs : Int32, &block : Int32 ->) : Nil
      return if size.zero?
      cap = jobs.clamp(1, size)
      if cap == 1
        # Match the worker pool: drain the input, then raise the first error.
        first_error = nil
        size.times do |index|
          block.call(index)
        rescue ex
          first_error ||= ex
        end
        first_error.try { |error| raise error }
        return
      end
      cursor = Atomic(Int64).new(0_i64)
      # Each worker claims increasing indices, so only its first error
      # can win. Send one completion per worker, even on failure.
      done = Channel(Tuple(Int64, Exception)?).new(cap)
      cap.times do
        spawn do
          failure = nil
          begin
            loop do
              i = cursor.add(1_i64)
              break if i >= size
              begin
                block.call(i.to_i)
              rescue ex
                failure ||= {i, ex}
              end
            end
          ensure
            done.send(failure)
          end
        end
      end

      earliest = nil
      cap.times do
        if error = done.receive
          prior = earliest
          earliest = error if !prior || error[0] < prior[0]
        end
      end
      if failed = earliest
        raise failed[1]
      end
    end

    # Runs `work` over every item with at most `jobs` concurrent fibers
    # and yields each `{item, result}` to the block on the CALLING fiber
    # as it finishes — COMPLETION order, streamed while the rest of the
    # sweep is still running. Use when the caller wants live progress
    # (e.g. `run --parallel` printing a ✓/✗ marker per directory the
    # moment that command returns, rather than a silent wait then a wall
    # of markers at the end).
    #
    # Yielding on the calling fiber means the consumer can safely touch
    # caller-local state (a failure counter, ordered output) without any
    # cross-fiber sharing. As with `map`, a raising `work` is surfaced
    # here rather than killing a worker and hanging the reaper.
    def each_completed(items : Indexable(T), jobs : Int32, work : T -> U, &) : Nil forall T, U
      size = items.size
      return if size == 0

      cap = jobs.clamp(1, size)
      if cap == 1
        items.each { |item| yield item, work.call(item) }
        return
      end
      cursor = Atomic(Int64).new(0_i64)
      # Carries {index, result, error}; exactly one of result/error is
      # set. Index lets the consumer recover the originating item even
      # when items aren't unique. Bound completed work by the number
      # of workers even if the consumer blocks on a slow pipe.
      results = Channel({Int32, U?, Exception?}).new(cap)

      cap.times do
        spawn do
          until results.closed?
            index = cursor.add(1_i64)
            break if index >= size
            i = index.to_i
            message = begin
              {i, work.call(items[i]), nil}
            rescue ex
              {i, nil, ex}
            end
            begin
              results.send(message)
            rescue Channel::ClosedError
              break
            end
          end
        end
      end

      begin
        size.times do
          i, result, error = results.receive
          raise error if error
          yield items[i], result.as(U)
        end
      ensure
        # Release blocked senders on a worker failure or early return.
        results.close
      end
    end
  end
end
