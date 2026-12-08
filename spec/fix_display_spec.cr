require "./spec_helper"
require "json"

# Human-readable output must not replay control bytes that arrived via a
# directory name. Machine-readable output keeps the path unchanged.

private DISP_BIN = File.expand_path("../bin/doma", __DIR__)

private def disp(args : Array(String), home : String)
  out_io = IO::Memory.new
  err_io = IO::Memory.new
  status = Process.run(DISP_BIN, args, env: {"DOMA_HOME" => home}, output: out_io, error: err_io)
  {out: out_io.to_s, err: err_io.to_s, status: status}
end

describe "human output strips directory control bytes" do
  it "scrubs ESC and newlines from list/info/add, and keeps them in --paths and --json" do
    pending! "binary not built" unless File.exists?(DISP_BIN)
    home = File.tempname("doma-disp")
    parent = File.join(home, "proj")
    FileUtils.mkdir_p(parent)
    esc_dir = File.join(parent, "bad\u001b[2Jname")
    nl_dir = File.join(parent, "nl\ndir")
    Dir.mkdir(esc_dir)
    Dir.mkdir(nl_dir)
    begin
      added = disp(["add", esc_dir, nl_dir, "-t", "odd"], home)
      added[:status].success?.should be_true
      added[:out].includes?('\u001b').should be_false
      added[:out].lines.size.should eq(2)

      listed = disp(["list"], home)
      listed[:status].success?.should be_true
      listed[:out].includes?('\u001b').should be_false
      listed[:out].should contain("bad?[2Jname")
      listed[:out].should contain("nl?dir")
      listed[:out].lines.size.should eq(2)

      info = disp(["info", esc_dir], home)
      info[:out].includes?('\u001b').should be_false
      info[:out].should contain("bad?[2Jname")
      info[:err].includes?('\u001b').should be_false

      # The "not registered" hint quotes the path the user typed.
      missed = disp(["rm", "#{esc_dir}-nope"], home)
      missed[:err].includes?('\u001b').should be_false
      missed[:err].should contain("bad?[2Jname")

      paths = disp(["list", "--paths"], home)
      paths[:out].should contain(File.realpath(esc_dir))
      paths[:out].should contain(File.realpath(nl_dir))

      parsed = JSON.parse(disp(["list", "--json"], home)[:out]).as_a.map(&.["path"].as_s)
      parsed.should contain(File.realpath(esc_dir))
      parsed.should contain(File.realpath(nl_dir))
    ensure
      FileUtils.rm_rf(home)
    end
  end

  it "aligns doctor values whether or not the row has a marker" do
    pending! "binary not built" unless File.exists?(DISP_BIN)
    home = File.tempname("doma-doctor-align")
    FileUtils.mkdir_p(home)
    begin
      out = disp(["doctor"], home)[:out]
      config_path = File.join(home, "config.yml")
      # Key sits after the 2-space indent, the 1-column marker, and a space.
      home_line = out.lines.find { |line| line.size >= 8 && line[4, 4] == "home" }.not_nil!
      config_line = out.lines.find { |line| line.size >= 10 && line[4, 6] == "config" }.not_nil!
      home_line.index(home).should eq(config_line.index(config_path))
    ensure
      FileUtils.rm_rf(home)
    end
  end
end
