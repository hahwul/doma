require "./spec_helper"

describe Doma::LastRun do
  it "round-trips the failed paths and reads a missing or corrupt file as empty" do
    with_temp_db do |_db|
      Doma::LastRun.failed.should eq([] of String)
      Doma::LastRun.save(["/a", "/b"])
      Doma::LastRun.failed.should eq(["/a", "/b"])
      File.write(Doma::LastRun.path, "not json")
      Doma::LastRun.failed.should eq([] of String)
    end
  end
end

describe Doma::LastRun do
  it "deduplicates retries and discards partial invalid input" do
    with_temp_db do |_db|
      Doma::LastRun.save(["/a", "/a", "/b"])
      Doma::LastRun.failed_set.should eq(Set{"/a", "/b"})
      File.write(Doma::LastRun.path, %(["/a",1]))
      Doma::LastRun.failed_set.should be_empty
    end
  end
end
