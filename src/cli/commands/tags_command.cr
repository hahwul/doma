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
        tags = db.all_tags
        if tags.empty?
          STDERR.puts "no tags registered"
          return
        end

        # The machine forms above keep every tag (completion reads
        # --names); the human views drop name tags, which alias a single
        # path and crowd out the tags that actually group directories.
        hidden = 0
        unless show_all
          names = db.name_tags
          shown = tags.reject { |t| names.includes?(t.name) }
          hidden = tags.size - shown.size
          tags = shown
        end

        if tree_mode
          render_tree(tags)
        else
          tags.each { |t| puts "#{t.name}\t#{t.count}" }
        end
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
      getter children = {} of String => TreeNode
      getter leaves = [] of Doma::Database::TagSummary

      # Sum of every leaf below this node, regardless of depth. Used for
      # the bracketed group-total in the rendered header.
      def total_count : Int64
        sub = @children.each_value.sum(&.total_count)
        sub + @leaves.sum(&.count)
      end
    end

    private def render_tree(tags : Array(Doma::Database::TagSummary))
      color = Doma::Logger.color_enabled?
      root = TreeNode.new
      flat = [] of Doma::Database::TagSummary

      tags.each do |t|
        if t.name.includes?('/')
          # Walk/create the parent segments; the last segment is the leaf.
          # A bare `work` can coexist with `work/proj` — leaves and
          # children render as siblings.
          node = root
          t.name.split('/')[0...-1].each { |seg| node = node.children[seg] ||= TreeNode.new }
          node.leaves << t
        else
          flat << t
        end
      end

      sorted_groups = root.children.keys.sort!
      sorted_groups.each_with_index do |prefix, idx|
        node = root.children[prefix]
        header = color ? "#{prefix}/".colorize(:cyan).bold.to_s : "#{prefix}/"
        puts "#{header}\t#{node.total_count}"
        render_subtree(node, "  ", color)
        # Blank line between top-level groups so the eye lands on each
        # cluster instead of one continuous wall.
        puts "" if idx < sorted_groups.size - 1
      end

      puts "" unless root.children.empty? || flat.empty?
      flat.each { |t| puts "#{t.name}\t#{t.count}" }
    end

    private def render_subtree(node : TreeNode, indent : String, color : Bool)
      # Render in stable order: subgroups (alphabetical) first, then
      # leaves. The connector for the very last sibling switches from
      # `├─` to `└─` and the indent for that branch drops the vertical
      # bar, matching standard `tree(1)` output.
      group_keys = node.children.keys.sort!
      leaves = node.leaves.sort_by(&.name)
      total_siblings = group_keys.size + leaves.size

      idx = 0
      group_keys.each do |key|
        idx += 1
        last = idx == total_siblings
        connector = last ? "└─" : "├─"
        child = node.children[key]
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
        tail = leaf.name.split('/').last
        tail_str = color ? tail.colorize(:yellow).to_s : tail
        puts "#{indent}#{connector} #{tail_str}\t#{leaf.count}"
      end
    end
  end
end
