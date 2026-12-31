module Doma
  # SQL string-building helpers shared by `Doma::Database` and the
  # services that issue ad-hoc statements through a transaction
  # connection. Centralized so the IN-list / multi-row-VALUES shape
  # doesn't drift between sibling call sites.
  module Sql
    extend self

    # SQLite defaults to 999 host parameters on older builds and 32766
    # on newer ones. Budget for the smaller limit, including fixed binds
    # and every column of a multi-row VALUES clause.
    MAX_BINDS = 999

    def each_batch(values : Array, *, per_row : Int32 = 1, fixed : Int32 = 0, &)
      unless fixed >= 0 && per_row > 0 && per_row <= MAX_BINDS - fixed
        raise ArgumentError.new("invalid SQLite parameter budget")
      end
      return if values.empty?
      size = (MAX_BINDS - fixed) // per_row
      if values.size <= size
        yield values
      else
        0.step(to: values.size - 1, by: size) { |offset| yield values[offset, size] }
      end
    end

    # Produce an IN-list or a multi-row VALUES tail.
    def placeholders_for(n : Int, group : String = "?") : String
      raise ArgumentError.new("negative placeholder count") if n < 0
      return "" if n.zero?
      return group if n == 1
      String.build((group.bytesize + 1) * n - 1) do |io|
        n.times do |index|
          io << ',' unless index.zero?
          io << group
        end
      end
    end
  end
end
