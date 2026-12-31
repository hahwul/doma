require "./spec_helper"

describe Doma::RunCapture do
  it "preserves UTF-8 across block boundaries and scrubs invalid data like String#scrub" do
    spool = Doma::RunSpool.new(0)
    4.times do |i|
      data = ("x" * (65536 - i)) + "🍜" + "한글\n\0\xff\x80\t\""
      capture = Doma::RunCapture.new(spool)
      capture.write(data.to_slice)
      JSON.parse(capture.finish.to_json).as_s.should eq(data.scrub)
    end
  ensure
    spool.try &.close
  end

  it "keeps interleaved streams separate when only part of a stream fits in memory" do
    spool = Doma::RunSpool.new(65536)
    first = Doma::RunCapture.new(spool)
    second = Doma::RunCapture.new(spool)
    3.times do
      first << "a" * 65536
      second << "b" * 65536
    end
    first.finish
    second.finish
    JSON.parse(second.to_json).as_s.should eq("b" * (3 * 65536))
    JSON.parse(first.to_json).as_s.should eq("a" * (3 * 65536))
  ensure
    spool.try &.close
  end
end

describe Doma::RunCapture do
  it "replays an empty stream and a mix of complete and split blocks" do
    spool = Doma::RunSpool.new(0)
    capture = Doma::RunCapture.new(spool)
    empty = Doma::RunCapture.new(spool)
    data = "a" * 65536 + "b" * 65535 + "한" + "c" * 65532 + "🍜" + "\xff"
    IO.copy(IO::Memory.new(data), capture)
    JSON.parse(empty.finish.to_json).as_s.should eq("")
    JSON.parse(capture.finish.to_json).as_s.should eq(data.scrub)
  ensure
    spool.try &.close
  end
end
