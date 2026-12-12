require "./spec_helper"

# The placeholder builder is tiny but it's the seam every batch statement
# (IN-lists and multi-row VALUES) threads through, so a drift here would
# corrupt SQL across sibling call sites. Lock the exact shapes in.
describe Doma::Sql do
  describe ".placeholders_for" do
    it "builds a flat `?,?,?` list by default" do
      Doma::Sql.placeholders_for(1).should eq("?")
      Doma::Sql.placeholders_for(3).should eq("?,?,?")
    end

    it "builds a parenthesized multi-row VALUES tail with an explicit group" do
      Doma::Sql.placeholders_for(2, "(?, ?)").should eq("(?, ?),(?, ?)")
    end

    it "returns an empty string for a zero count" do
      Doma::Sql.placeholders_for(0).should eq("")
    end

    it "emits exactly n groups" do
      Doma::Sql.placeholders_for(4).split(",").size.should eq(4)
      Doma::Sql.placeholders_for(4, "(?, ?)").scan(/\(\?, \?\)/).size.should eq(4)
    end
  end

  describe ".each_batch" do
    it "accounts for fixed parameters and each column without losing the tail" do
      values = (1..1000).to_a
      batches = [] of Array(Int32)
      Doma::Sql.each_batch(values, per_row: 3, fixed: 1) { |batch| batches << batch }
      batches.map(&.size).should eq([332, 332, 332, 4])
      batches.flatten.should eq(values)
    end

    it "skips empty inputs and rejects budgets that cannot fit one row" do
      Doma::Sql.each_batch([] of Int32) { fail "unexpected empty batch" }
      expect_raises(ArgumentError) do
        Doma::Sql.each_batch([1], fixed: Doma::Sql::MAX_BINDS) { }
      end
    end
  end
end
