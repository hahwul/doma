# Benchmark harness for doma's hot paths. Run with:
#
#   crystal run --release bench/bench.cr
#
# Seeds an in-memory-ish temp DB with realistic-ish sizes, then times the
# operations users hit on every command. Print only — no assertions —
# because the goal is to track regressions, not gate CI.

require "file_utils"
require "../src/doma"

SCALE_DIRECTORIES  = 1000
SCALE_TAGS         =   60
SCALE_TAGS_PER_DIR =    3

def with_seeded_db(&)
  dir = File.tempname("doma-bench")
  FileUtils.mkdir_p(dir)
  db_path = File.join(dir, "doma.db")
  db = Doma::Database.open(db_path)
  begin
    seed(db)
    yield db
  ensure
    db.close
    FileUtils.rm_rf(dir)
  end
end

def seed(db : Doma::Database)
  rng = Random.new(42)
  tag_pool = Array(String).new(SCALE_TAGS) { |i| "tag-#{i}" }
  SCALE_DIRECTORIES.times do |i|
    tags = Array(String).new(SCALE_TAGS_PER_DIR) { tag_pool[rng.rand(tag_pool.size)] }
    db.add("/tmp/doma-bench/dir-#{i}", tags.uniq!, validate_path: false)
  end
end

def time(label : String, runs : Int32 = 3, &)
  durations = Array(Time::Span).new(runs)
  result = nil
  runs.times do
    elapsed = Time.measure { result = yield }
    durations << elapsed
  end
  best = durations.min
  worst = durations.max
  median = durations.sort![durations.size // 2]
  puts "  %-32s best=%-9s median=%-9s worst=%-9s" % [
    label,
    fmt(best),
    fmt(median),
    fmt(worst),
  ]
end

def fmt(span : Time::Span) : String
  ms = span.total_milliseconds
  case
  when ms < 1   then "%.2fms" % ms
  when ms < 100 then "%.1fms" % ms
  else               "%.0fms" % ms
  end
end

puts "doma bench — #{SCALE_DIRECTORIES} dirs × #{SCALE_TAGS} tags (#{SCALE_TAGS_PER_DIR} per dir)"
puts ""

with_seeded_db do |db|
  puts "Listing operations:"
  time("directories() — no filter") { db.directories.size }
  time("directories('tag-3')") { db.directories("tag-3").size }
  time("directories(sort: Recent)") { db.directories(sort: Doma::Database::SortBy::Recent).size }
  time("search('dir-9')") { db.search("dir-9").size }
  time("search('dir-9', tag: 'tag-3')") { db.search("dir-9", tag: "tag-3").size }
  ids = db.directories.map(&.id)
  time("tag_expirations_bulk") { db.tag_expirations_bulk(ids) }

  puts ""
  puts "Aggregate operations:"
  time("export snapshot") { Doma::Exporter.build(db).entries.size }
  time("pin targets") { db.pin_targets(["tag-3"], [] of String).size }
  time("first and count") { db.first_and_count(Doma::Database::SortBy::Recent) }
  time("all_tags") { db.all_tags.size }
  time("stats(top=10, recent=5, used=5)") { db.stats }
  time("dead_paths") { db.dead_paths.size }
  time("tag_names") { db.tag_names.size }

  puts ""
  puts "Interactive finder:"
  entries = db.directories(sort: Doma::Database::SortBy::Recent)
  ["", "tag:tag-3", "dir", "dir9", "xyz", "path:tmp dir9"].each do |query|
    parsed = Doma::TUI::Query.parse(query)
    time("filter(#{query.inspect})", runs: 21) { Doma::TUI::Query.filter(entries, parsed).size }
  end
end

# Keep input construction outside the allocation sample. Fetch one
# visible row as the picker does, retaining the result through measurement.
def sample_allocations(label : String, &)
  GC.collect
  before = GC.stats.total_bytes
  elapsed = Time.measure { yield }
  bytes = GC.stats.total_bytes - before
  puts "  #{label}  #{fmt(elapsed)}  #{bytes} bytes allocated"
end

puts
puts "Large catalog (100,000 paths)"
paths = Array.new(100_000) { |i| "/work/projects/prefix/checkout-#{i + 100000}/src" }
rows = paths.map_with_index { |path, i| Doma::Entry.new(i.to_i64, "abc", path, "src", ["ruby"]) }
sample_allocations("Rank and display a match") do
  matches = Doma::TUI::Query::Results.new(rows, "work path:src")
  raise "unexpected picker results" unless matches.size == rows.size && !matches[10].positions.empty?
end
sample_allocations("Suggest a similar path") do
  guess = Doma::Suggester.suggest("/work/projects/prefix/checkout-12345x/src", paths)
  raise "unexpected suggestion" unless guess == "/work/projects/prefix/checkout-123450/src"
end
