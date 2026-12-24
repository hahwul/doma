require "./spec_helper"

private def entry(path : String, tags = [] of String)
  Doma::Entry.new(1_i64, "abc1234", path, File.basename(path), tags)
end

describe "Doma::TUI::Query.contains" do
  entries = [
    entry("/Users/hahwul/Projects/doma", %w[cli crystal]),
    entry("/Users/hahwul/Projects/hwaro", %w[crystal ssg]),
    entry("/tmp/scratch"),
  ]

  it "returns everything for an empty query" do
    Doma::TUI::Query.contains(entries, "").should eq(entries)
  end

  it "matches against the path" do
    Doma::TUI::Query.contains(entries, "doma").map(&.path).should eq(["/Users/hahwul/Projects/doma"])
  end

  it "matches against the #tag list" do
    Doma::TUI::Query.contains(entries, "ssg").map(&.path).should eq(["/Users/hahwul/Projects/hwaro"])
    Doma::TUI::Query.contains(entries, "#cli").map(&.path).should eq(["/Users/hahwul/Projects/doma"])
  end

  it "preserves substring matches across rendered tag boundaries" do
    Doma::TUI::Query.contains(entries, "LI #crys").should eq([entries.first])
  end

  it "is case-insensitive" do
    Doma::TUI::Query.contains(entries, "DOMA").size.should eq(1)
    Doma::TUI::Query.contains(entries, "Crystal").size.should eq(2)
  end

  it "tolerates untagged entries and no hits" do
    Doma::TUI::Query.contains(entries, "scratch").map(&.path).should eq(["/tmp/scratch"])
    Doma::TUI::Query.contains(entries, "totally-nonexistent").should be_empty
  end

  it "keeps input order" do
    rows = [entry("/match-z"), entry("/match-a"), entry("/match-m")]
    Doma::TUI::Query.contains(rows, "match").map(&.path).should eq(["/match-z", "/match-a", "/match-m"])
  end
end

describe Doma::TUI::Text do
  describe ".sanitize" do
    it "passes plain ASCII and unicode through unchanged" do
      Doma::TUI::Text.sanitize("/Users/me/projects/한국어").should eq("/Users/me/projects/한국어")
      Doma::TUI::Text.sanitize("").should eq("")
    end

    it "replaces ESC and other control bytes with '?'" do
      # `\e[31mRED\e[0m` would otherwise render as a red label and could
      # be used to spoof which row is highlighted.
      Doma::TUI::Text.sanitize("foo\e[31mbar").should eq("foo?[31mbar")
      Doma::TUI::Text.sanitize("a\u0007b").should eq("a?b") # BEL
      Doma::TUI::Text.sanitize("a\u007fb").should eq("a?b") # DEL
    end

    it "preserves tab — terminals render it as a column gap, not an injection" do
      Doma::TUI::Text.sanitize("a\tb").should eq("a\tb")
    end
  end

  it "counts wide chars as two columns" do
    Doma::TUI::Text.display_width("ab한글").should eq(6)
  end

  it "reserves path space before assigning columns to a tag hint" do
    Doma::TUI::Text.tag_hint_width("#longtag", 12).should eq(3)
    Doma::TUI::Text.tag_hint_width("#longtag", 80).should eq(8)
  end

  it "leaves room to type in the narrow tag prompt" do
    prompt = Doma::TUI::Text.tag_prompt(24)
    Doma::TUI::Text.display_width(prompt).should be <= 19
    Doma::TUI::Text.tag_prompt(80).should contain("space-separated")
  end

  it "tail_fit keeps the end that fits by columns" do
    Doma::TUI::Text.tail_fit("ab한글", 4).should eq("한글")
    Doma::TUI::Text.tail_fit("ab한글", 3).should eq("글")
  end
end

describe Doma::TUI::Text do
  it "keeps the visible tag prefix without rendering the whole list" do
    tags = Array.new(1000, &.to_s)
    hint = Doma::TUI::Text.tag_hint(tags, 24)
    hint.should start_with("#0 #1 #2")
    hint.bytesize.should be < 20
    Doma::TUI::Text.tag_hint_width(hint, 24).should eq(8)
  end

  it "keeps combining marks and handles a suffix with no available cells" do
    Doma::TUI::Text.tail_fit("한e\u0301", 1).should eq("e\u0301")
    Doma::TUI::Text.tail_fit("한", 0).should eq("")
    Doma::TUI::Text.tail_fit("", 4).should eq("")
  end
end

describe Doma::TUI::Query do
  it "distinguishes tag prefixes, path hashes and untagged rows" do
    rows = [entry("/one", ["DevOps"]), entry("/#dev"), entry("/three", ["nodev"]), entry("/four")]
    Doma::TUI::Query.contains(rows, "#DEV").should eq(rows.first(2))
    Doma::TUI::Query.contains(rows, "#").should eq(rows.first(3))
  end
end
