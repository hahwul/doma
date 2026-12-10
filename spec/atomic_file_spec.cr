require "./spec_helper"
require "../src/utils/atomic_file"

describe Doma::AtomicFile do
  it "replaces a file with private permissions and removes the temporary file" do
    dir = File.tempname("doma-atomic")
    Dir.mkdir(dir, 0o700)
    path = File.join(dir, "out.json")
    File.write(path, "old")

    Doma::AtomicFile.write(path) do |file|
      File.dirname(file.path).should eq(dir)
      file.info.permissions.value.should eq(0o600)
      file << "new"
      File.read(path).should eq("old")
    end

    File.read(path).should eq("new")
    File.info(path).permissions.value.should eq(0o600)
    Dir.children(dir).should eq(["out.json"])
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  it "keeps the previous file and cleans up when writing fails" do
    dir = File.tempname("doma-atomic")
    Dir.mkdir(dir, 0o700)
    path = File.join(dir, "out.json")
    File.write(path, "old")

    expect_raises(IO::Error, "snapshot failed") do
      Doma::AtomicFile.write(path) do |file|
        file << "incomplete"
        raise IO::Error.new("snapshot failed")
      end
    end

    File.read(path).should eq("old")
    Dir.children(dir).should eq(["out.json"])
  ensure
    FileUtils.rm_rf(dir) if dir
  end
end
