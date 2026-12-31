require "./spec_helper"

# These specs avoid wall-clock timing (flaky under CI load). Crystal's
# single-threaded fiber scheduler is cooperative and FIFO, so `Fiber.yield`
# gives us *deterministic* interleaving to assert ordering and the
# concurrency cap without ever calling `sleep`.
describe Doma::Parallel do
  describe ".map" do
    it "returns [] for empty input" do
      Doma::Parallel.map([] of Int32, 4) { |i| i * 2 }.should eq([] of Int32)
    end

    it "maps every item and preserves input order" do
      Doma::Parallel.map([1, 2, 3, 4, 5], 2) { |i| i * 10 }.should eq([10, 20, 30, 40, 50])
    end

    it "preserves input order even when later items finish first" do
      # Earlier indices yield more times, so they complete LAST; the
      # result must still come back in input order, not completion order.
      result = Doma::Parallel.map([0, 1, 2, 3, 4], 5) do |i|
        (5 - i).times { Fiber.yield }
        i * 10
      end
      result.should eq([0, 10, 20, 30, 40])
    end

    it "keeps nils when the result type is nilable (no compact)" do
      result = Doma::Parallel.map([1, 2, 3, 4], 2) do |i|
        i.even? ? i : nil
      end
      result.should eq([nil, 2, nil, 4])
    end

    it "never runs more than `jobs` blocks at once" do
      active = 0
      max_active = 0
      Doma::Parallel.map(Array.new(12) { |i| i }, 3) do |i|
        active += 1
        max_active = {max_active, active}.max
        Fiber.yield # force a reschedule so peers pile up if the cap is broken
        active -= 1
        i
      end
      max_active.should eq(3)
    end

    it "clamps jobs to 1..size" do
      Doma::Parallel.map([1, 2, 3], 99) { |i| i }.should eq([1, 2, 3])
      Doma::Parallel.map([1, 2, 3], 0) { |i| i }.should eq([1, 2, 3])
      Doma::Parallel.map([1, 2, 3], -5) { |i| i }.should eq([1, 2, 3])
    end

    it "drains the pool and reports the earliest index even if it fails last" do
      seen = [] of Int32
      expect_raises(Exception, "first") do
        Doma::Parallel.map((0...1000).to_a, 3) do |i|
          seen << i
          if i.zero?
            Fiber.yield
            raise "first"
          end
          raise "later" if i.odd?
          i
        end
      end
      seen.sort.should eq((0...1000).to_a)
    end

    it "re-raises the lowest-index error and does not hang" do
      ex = expect_raises(Exception, "boom-2") do
        Doma::Parallel.map([0, 1, 2, 3, 4], 4) do |i|
          raise "boom-#{i}" if i == 2 || i == 4
          i
        end
      end
      ex.message.should eq("boom-2")
    end
  end

  describe ".each_completed" do
    it "yields nothing for empty input" do
      count = 0
      Doma::Parallel.each_completed([] of Int32, 4, ->(x : Int32) { x }) { |_, _| count += 1 }
      count.should eq(0)
    end

    it "visits every item exactly once with its result" do
      seen = [] of Int32
      Doma::Parallel.each_completed([10, 20, 30], 2, ->(x : Int32) { x * 2 }) do |item, result|
        result.should eq(item * 2)
        seen << item
      end
      seen.sort.should eq([10, 20, 30])
    end

    it "yields on the calling fiber so caller-local state is safe to mutate" do
      total = 0
      Doma::Parallel.each_completed([1, 2, 3, 4], 3, ->(x : Int32) { x }) do |_item, result|
        total += result # no cross-fiber sharing: this runs on the reaper fiber
      end
      total.should eq(10)
    end

    it "re-raises a work failure without hanging" do
      ex = expect_raises(Exception, "kaboom") do
        Doma::Parallel.each_completed([1, 2, 3], 3, ->(x : Int32) {
          raise "kaboom" if x == 2
          x
        }) { |_item, _result| }
      end
      ex.message.should eq("kaboom")
    end
  end
end

describe "Bounded sweep storage" do
  it "updates distinct slots in place even if the first worker finishes last" do
    rows = [1, 2, 3, 4]
    mapped = Doma::Parallel.map!(rows, 2) do |i|
      Fiber.yield if i == 1
      i * 10
    end
    mapped.same?(rows).should be_true
    mapped.should eq([10, 20, 30, 40])
    Doma::Parallel.map!([] of Int32, 0) { |i| i }.should be_empty
  end

  it "limits work ahead of a slow consumer and releases workers after a break" do
    started = 0
    Doma::Parallel.each_completed((1..1000).to_a, 2, ->(i : Int32) {
      started += 1
      i
    }) do |_, _|
      Fiber.yield
      # One delivered, at most two buffered and one pending per worker.
      started.should be <= 5
      break
    end
    at_break = started
    5.times { Fiber.yield }
    started.should eq(at_break)
  end

  it "propagates a consumer exception even with producers waiting to send" do
    expect_raises(Exception, "consumer stopped") do
      Doma::Parallel.each_completed((1..1000).to_a, 3, ->(i : Int32) { i }) do |_, _|
        raise "consumer stopped"
      end
    end
    Fiber.yield
  end
end

describe Doma::Parallel do
  it "drains serial maps on error and reports the earliest failure" do
    seen = [] of Int32
    expect_raises(Exception, "failure 1") do
      Doma::Parallel.map([1, 2, 3], 1) do |i|
        seen << i
        raise "failure #{i}" if i.odd?
        i
      end
    end
    seen.should eq([1, 2, 3])
  end

  it "stops serial completion work when the consumer breaks" do
    seen = [] of Int32
    Doma::Parallel.each_completed([1, 2, 3], 1, ->(i : Int32) { seen << i; i }) do |_, _|
      break
    end
    seen.should eq([1])
  end
end
