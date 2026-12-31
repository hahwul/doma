require "option_parser"
require "json"
require "../../db/database"
require "../../utils/errors"
require "../../utils/logger"

module Doma::CLI
  class TagsCommand
    def run(args : Array(String))
      json_mode = false
      names_only = false
      null_sep = false
      tree_mode = false
      show_all = false

      parser = OptionParser.new do |p|
        p.banner = "Usage: doma tags [--tree] [--all] [--json] [--names] [-0]"
        p.on("--tree", "Group tags hierarchically by '/' segments") { tree_mode = true }
        p.on("--all", "Include name tags (a tag on one directory that equals its basename)") { show_all = true }
        p.on("--json", "Output as JSON") { json_mode = true }
        p.on("--names", "Print tag names only") { names_only = true }
        # Same pattern as `doma list -0`: `-0` implies `--names` for
        # short pipeline invocations like `doma tags -0 | xargs -0 ...`.
        p.on("-0", "--print0", "Print tag names, NUL-separated (xargs -0)") do
          names_only = true
          null_sep = true
        end
        p.on("-h", "--help", "Show help") do
          puts p
          exit 0
        end
        # `doma tags work` used to list every tag as if `work` filtered it.
        p.unknown_args do |before, after|
          extra = before + after
          unless extra.empty?
            raise Doma::ValidationError.new("tags takes no positional arguments: #{extra.join(' ')}",
              hint: "to see what carries a tag: doma list -t #{extra.first}")
          end
        end
      end
      parser.parse(args)

      # --tree / --json / --names are three different output formats; with
      # more than one set the later check silently won and the others were
      # dropped (e.g. `tags --tree --json` ignored --tree). Reject the
      # combination, mirroring `list` and `import`'s mutually-exclusive
      # flags. `-0` is the NUL variant of --names, not a separate mode.
      modes = [] of String
      modes << "--tree" if tree_mode
      modes << "--json" if json_mode
      modes << "--names" if names_only
      if modes.size > 1
        raise Doma::ValidationError.new(
          "#{modes.join(" / ")} are mutually exclusive (pick one output format)"
        )
      end

      Doma::Database.open do |db|
        if names_only
          sep = null_sep ? '\0' : '\n'
          db.each_active_tag_name { |name| STDOUT << name << sep }
          return
        end
        if json_mode
          JSON.build(STDOUT) do |json|
            json.array do
              db.each_tag_summary do |tag|
                json.object do
                  json.field "name", tag.name
                  json.field "count", tag.count
                end
              end
            end
          end
          puts
          return
        end
        tree = TreeNode.new if tree_mode
        hidden = 0
        any = false
        db.each_tag_summary(check_name: !show_all) do |tag, is_name|
          any = true
          if is_name
            hidden += 1
          elsif root = tree
            root.add(tag)
          else
            STDOUT << tag.name << '\t' << tag.count << '\n'
          end
        end
        unless any
          STDERR.puts "no tags registered"
          return
        end

        tree.try { |root| render_tree(root) }
        if hidden > 0 && !Doma::Logger.quiet?
          STDERR.puts "(#{hidden} name #{hidden == 1 ? "tag" : "tags"} hidden: one directory each, same as its basename; --all shows them)"
        end
      end
    end

    # Tag names act as paths: `work/proj/frontend` and `work/proj/backend`
    # nest under `work/proj/` which nests under `work/`. The previous
    # implementation only split once (`split('/', 2)`), so deeper
    # hierarchies were rendered half-flat. This recurses to the full
    # depth and aggregates counts at every internal node.
    private class TreeNode
      getter children : Hash(String, TreeNode)?

      def child(segment : String)
        (@children ||= {} of String => TreeNode)[segment] ||= TreeNode.new
      end

      getter leaves = [] of Doma::Database::TagSummary

      getter total_count = 0_i64

      def add(tag : Doma::Database::TagSummary)
        node = self
        # Each leaf only needs its last segment. Siblings arrive in
        # name order from each_tag_summary, even with nested groups.
        start = 0
        while slash = tag.name.byte_index('/', start)
          segment = tag.name.byte_slice(start, slash - start)
          node = node.child(segment)
          node.increment(tag.count)
          start = slash + 1
        end
        leaf = start.zero? ? tag : Doma::Database::TagSummary.new(tag.name.byte_slice(start), tag.count)
        node.leaves << leaf
      end

      protected def increment(count : Int64)
        @total_count += count
      end
    end

    private def render_tree(root : TreeNode)
      color = Doma::Logger.color_enabled?
      flat = root.leaves
      sorted_groups = root.children.try(&.keys.sort!) || [] of String
      sorted_groups.each_with_index do |prefix, idx|
        node = root.children.not_nil![prefix]
        header = color ? "#{prefix}/".colorize(:cyan).bold.to_s : "#{prefix}/"
        puts "#{header}\t#{node.total_count}"
        render_subtree(node, "  ", color)
        # Blank line between top-level groups so the eye lands on each
        # cluster instead of one continuous wall.
        puts "" if idx < sorted_groups.size - 1
      end

      puts "" unless sorted_groups.empty? || flat.empty?
      flat.each { |t| STDOUT << t.name << '\t' << t.count << '\n' }
    end

    private def render_subtree(node : TreeNode, indent : String, color : Bool)
      # Render in stable order: subgroups (alphabetical) first, then
      # leaves. The connector for the very last sibling switches from
      # `├─` to `└─` and the indent for that branch drops the vertical
      # bar, matching standard `tree(1)` output.
      group_keys = node.children.try(&.keys.sort!) || [] of String
      leaves = node.leaves
      total_siblings = group_keys.size + leaves.size

      idx = 0
      group_keys.each do |key|
        idx += 1
        last = idx == total_siblings
        connector = last ? "└─" : "├─"
        child = node.children.not_nil![key]
        header = color ? "#{key}/".colorize(:cyan).to_s : "#{key}/"
        puts "#{indent}#{connector} #{header}\t#{child.total_count}"
        render_subtree(child, indent + (last ? "   " : "│  "), color)
      end

      leaves.each do |leaf|
        idx += 1
        last = idx == total_siblings
        connector = last ? "└─" : "├─"
        # Show only the final segment in the tree; the parent path is
        # already implied by the indentation.
        tail = leaf.name
        STDOUT << indent << connector << ' '
        STDOUT << (color ? tail.colorize(:yellow) : tail) << '\t' << leaf.count << '\n'
      end
    end
  end
end
