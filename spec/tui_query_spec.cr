require "./spec_helper"

private def entry(path : String, tags : Array(String) = [] of String, short_id : String = "abc1234", id : Int64 = 1_i64)
  Doma::Entry.new(id, short_id, path, File.basename(path), tags)
end

describe Doma::TUI::Query do
  describe ".parse" do
    it "parses a tag: token into an include filter" do
      parsed = Doma::TUI::Query.parse("tag:crystal")
      parsed.tag_includes.should eq(["crystal"])
      parsed.terms.should be_empty
    end

    it "ANDs repeated tag: tokens" do
      parsed = Doma::TUI::Query.parse("tag:a tag:b")
      parsed.tag_includes.should eq(["a", "b"])
    end

    it "splits tag: filters from free fuzzy terms" do
      parsed = Doma::TUI::Query.parse("tag:crystal api")
      parsed.tag_includes.should eq(["crystal"])
      parsed.terms.map(&.text).should eq(["api"])
    end

    it "parses -tag: and !tag: as exclusions" do
      parsed = Doma::TUI::Query.parse("-tag:foo !tag:bar")
      parsed.tag_excludes.should eq(["foo", "bar"])
    end

    it "parses id: (lowercased) and path: terms" do
      parsed = Doma::TUI::Query.parse("id:0DC path:src")
      parsed.id_prefixes.should eq(["0dc"])
      parsed.terms.size.should eq(1)
      parsed.terms.first.path_only.should be_true
    end

    it "treats a bare tag: / unknown prefix as ignorable / a free term" do
      parsed = Doma::TUI::Query.parse("tag: foo:bar baz")
      parsed.tag_includes.should be_empty
      parsed.terms.map(&.text).should eq(["foo:bar", "baz"])
    end

    it "reports an all-empty parse as empty" do
      parsed = Doma::TUI::Query.parse("   ")
      parsed.tag_includes.should be_empty
      parsed.tag_excludes.should be_empty
      parsed.id_prefixes.should be_empty
      parsed.terms.should be_empty
    end
  end

  describe ".filter" do
    entries = [
      entry("/p/doma", ["crystal", "cli"], "aaa0001", 1_i64),
      entry("/p/domain-api", ["crystal", "web"], "bbb0002", 2_i64),
      entry("/p/notes", ["personal"], "ccc0003", 3_i64),
    ]

    it "returns every entry (score 0) for an empty query, preserving order" do
      result = Doma::TUI::Query.filter(entries, Doma::TUI::Query.parse(""))
      result.size.should eq(3)
      result.all? { |s| s.score == 0 }.should be_true
      result.map(&.entry.path).should eq(["/p/doma", "/p/domain-api", "/p/notes"])
    end

    it "gates by an include tag (glob via TagGlob)" do
      result = Doma::TUI::Query.filter(entries, Doma::TUI::Query.parse("tag:crystal"))
      result.map(&.entry.path).sort!.should eq(["/p/doma", "/p/domain-api"])
    end

    it "drops entries matching an exclude tag" do
      result = Doma::TUI::Query.filter(entries, Doma::TUI::Query.parse("tag:crystal -tag:web"))
      result.map(&.entry.path).should eq(["/p/doma"])
    end

    it "gates by short-id prefix" do
      result = Doma::TUI::Query.filter(entries, Doma::TUI::Query.parse("id:bbb"))
      result.map(&.entry.path).should eq(["/p/domain-api"])
    end

    it "ANDs fuzzy terms and drops non-matches" do
      result = Doma::TUI::Query.filter(entries, Doma::TUI::Query.parse("doma"))
      # Both /p/doma and /p/domain-api fuzzy-match 'doma'; notes does not.
      paths = result.map(&.entry.path)
      paths.should contain("/p/doma")
      paths.should contain("/p/domain-api")
      paths.should_not contain("/p/notes")
    end

    it "ranks the basename match first" do
      result = Doma::TUI::Query.filter(entries, Doma::TUI::Query.parse("doma"))
      result.first.entry.path.should eq("/p/doma")
    end

    it "merges overlapping terms on the displayed NFC path and honors path: scoring" do
      paths = [entry("/p/글"), entry("/p/한글".unicode_normalize(:nfd))]
      result = Doma::TUI::Query.filter(paths, Doma::TUI::Query.parse("글 path:한글"))
      result.size.should eq(1)
      result.first.positions.should eq([3, 4])
      result.first.score.should eq(88)
    end

    it "preserves input order and separate highlights when fuzzy scores tie" do
      paths = [entry("/z/a"), entry("/p/ba"), entry("/b/a")]
      result = Doma::TUI::Query.filter(paths, Doma::TUI::Query.parse("a"))
      result.map(&.entry.path).should eq(["/z/a", "/b/a", "/p/ba"])
      result.map(&.positions).should eq([[3], [3], [4]])
    end

    it "combines a tag gate with a fuzzy term" do
      result = Doma::TUI::Query.filter(entries, Doma::TUI::Query.parse("tag:web api"))
      result.map(&.entry.path).should eq(["/p/domain-api"])
    end
  end
end

describe Doma::TUI::Query::Results do
  it "keeps recency on clear and distinguishes an empty match set" do
    rows = [entry("/z"), entry("/b")]
    all = Doma::TUI::Query::Results.new(rows, "")
    all.map(&.entry.path).should eq(["/z", "/b"])
    all[2]?.should be_nil
    Doma::TUI::Query::Results.new(rows, "missing").should be_empty
  end

  it "drops partial hits between rows without sharing completed highlights" do
    rows = [entry("/x/ac"), entry("/x/abc"), entry("/x/ab"), entry("/x/abxc")]
    result = Doma::TUI::Query::Results.new(rows, "ab path:bc")
    result.map(&.entry.path).should eq(["/x/abc", "/x/abxc"])
    result.map(&.positions).should eq([[3, 4, 5], [3, 4, 6]])
  end

  it "checks all short ID prefixes regardless of case" do
    rows = [entry("/one", short_id: "AbC1234"), entry("/two", short_id: "aba1234")]
    result = Doma::TUI::Query::Results.new(rows, "id:a id:ABC")
    result.map(&.entry.path).should eq(["/one"])
  end
end

describe "Picker filters without fuzzy terms" do
  it "maps noncontiguous matches in recency order and creates highlights on demand" do
    rows = [entry("/ignored"), entry("/last", ["work/api"]), entry("/hidden", %w[work/api archived]), entry("/first", ["work/ui"])]
    query = "tag:work/* -tag:archived id:ABC"
    result = Doma::TUI::Query::Results.new(rows, query)
    result.map(&.entry.path).should eq(%w[/last /first])
    result.to_a.should eq(Doma::TUI::Query.filter(rows, Doma::TUI::Query.parse(query)))
    result[0].positions << 1
    result[0].positions.should be_empty
    result[2]?.should be_nil
    Doma::TUI::Query::Results.new(rows, "tag:no-match").should be_empty
  end
end

describe Doma::TUI::Query do
  it "compacts repeated highlights without sharing buffers between rows" do
    rows = [entry("/ABC한"), entry("/abx"), entry("/abc한")]
    hits = Doma::TUI::Query.filter(rows, Doma::TUI::Query.parse("aBc 한 abc path:bc"))
    hits.map(&.positions).should eq([[1, 2, 3, 4], [1, 2, 3, 4]])
    hits.first.positions.clear
    hits.last.positions.should eq([1, 2, 3, 4])
  end

  it "preserves the complete input for whitespace and empty gates" do
    rows = [entry("/z"), entry("/a")]
    Doma::TUI::Query::Results.new(rows, " tag:   id:  ").map(&.entry).should eq(rows)
  end
end

describe Doma::TUI::Query::Results do
  it "renders the same ranks and positions on demand as an eager pass" do
    rows = Array.new(200) { |i| entry("/한/#{i}/e\u0301-aBa", [i.even? ? "dev" : "ops"]) }
    ["ab", "tag:dev é path:a", "한 b a", "path:1", "missing"].each do |query|
      visible = Doma::TUI::Query::Results.new(rows, query)
      expected = Doma::TUI::Query.filter(rows, Doma::TUI::Query.parse(query))
      visible.to_a.should eq(expected)
      next if visible.empty?
      visible[0].positions.clear
      visible[0].should eq(expected[0])
    end
  end
end
