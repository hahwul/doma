require "../utils/validator"

module Doma
  # Pulls metadata from a `.git/config` file without spawning git itself.
  # Returns an empty result when the path isn't a git working tree, when the
  # config can't be read, or when the remote URL is shaped in a way we can't
  # confidently parse — never raises, since auto-tagging is best-effort.
  module GitDetector
    extend self

    record Info,
      git : Bool,
      host : String?,
      repo : String? do
      # Tags worth attaching when --git-tag is on. Host + repo: enough
      # selectivity to be useful as a filter. Owner is intentionally
      # excluded because in practice it tends to be either the user
      # themselves (noisy) or one of several orgs (causing tag explosion).
      # A bare `git` tag would land on every git repo and add zero
      # filtering signal — `auto_tag.git=true` users would just see
      # `#git` everywhere — so it's left off.
      def to_tags : Array(String)
        tags = [] of String
        host.try { |name| tags << name }
        repo.try { |name| tags << name unless name == host }
        tags
      end
    end

    EMPTY = Info.new(false, nil, nil)

    def detect(path : String) : Info
      git_dir = locate_git_dir(Doma::Validator.expand_home(path))
      return EMPTY unless git_dir
      url = read_origin_url(git_dir)
      return Info.new(true, nil, nil) unless url
      parsed = parse_remote(url)
      Info.new(true, parsed[:host], parsed[:repo])
    rescue IO::Error
      # An unreadable `.git` file / `config` / `commondir` anywhere along
      # the walk-up (permission-restricted parent repos included) must not
      # take down `add` — with `auto_tag.git: true` every add passes
      # through here. Empty result keeps the documented never-raises
      # contract.
      EMPTY
    end

    # The `origin` URL of the primary checkout rooted *at* `path`, for
    # portable snapshots — what `import --clone` will fetch, so it is
    # deliberately narrow:
    #   - no walk-up: a plain subdirectory must not claim its parent's
    #     remote, or the whole parent would be cloned into it
    #   - `.git` must be a directory: a linked worktree or submodule (a
    #     `.git` *file*) is part of another repo, and re-cloning it would
    #     produce an unrelated full clone on the default branch
    #   - a relative local remote means nothing elsewhere
    # Secrets never leave: http(s) userinfo is dropped whole (tokens sit in
    # the user slot there), other schemes lose only the password.
    def origin_url(path : String) : String?
      git_dir = File.join(path, ".git")
      return unless Dir.exists?(git_dir)
      url = read_origin_url(git_dir)
      # Git recognizes URLs and SCP-style remotes by a colon before the
      # first slash. Otherwise, only absolute local paths are portable.
      return unless url && (url.starts_with?('/') || url.matches?(/\A[^\/:]+:/))
      return url unless url.includes?('@')
      url.sub(%r{\A(https?://)[^/@]+@}i, "\\1")
        .sub(%r{\A([a-z][a-z0-9+.-]*://[^/@:]+):[^/@]*@}i, "\\1@")
    rescue IO::Error
      nil
    end

    # Walks up from `start` looking for a directory containing a `.git` entry
    # (either a directory or a worktree gitdir file). Stops at the filesystem
    # root.
    private def locate_git_dir(start : String) : String?
      current = start
      loop do
        candidate = File.join(current, ".git")
        info = File.info?(candidate)
        return candidate if info.try(&.directory?)
        if info.try(&.file?)
          # `.git` file points at a real gitdir (worktrees, submodules).
          File.each_line(candidate) do |line|
            next unless line.starts_with?("gitdir:")
            ref = line.byte_slice("gitdir:".bytesize..).strip
            ref = File.expand_path(ref, current) unless ref.starts_with?('/')
            return ref if Dir.exists?(ref)
            break
          end
        end
        parent = File.dirname(current)
        return if parent == current
        current = parent
      end
    end

    # Resolve the `config` file that holds the remote URL. A primary
    # checkout keeps it right inside `.git/`, but a linked worktree's
    # gitdir (`.git/worktrees/<name>`) and a submodule's gitdir hold no
    # `config` of their own — the shared one lives in the common dir,
    # pointed at by a `commondir` file (typically `../..`). Without
    # following it, `--git-tag` silently produced no host/repo tags for
    # every worktree and submodule. Returns nil when no readable config
    # is found on either path.
    private def config_path_for(git_dir : String) : String?
      direct = File.join(git_dir, "config")
      return direct if File.file?(direct)

      commondir_file = File.join(git_dir, "commondir")
      if File.file?(commondir_file)
        ref = File.read(commondir_file).strip
        unless ref.empty?
          common = ref.starts_with?('/') ? ref : File.expand_path(ref, git_dir)
          shared = File.join(common, "config")
          return shared if File.file?(shared)
        end
      end

      nil
    end

    private def read_origin_url(git_dir : String) : String?
      cfg = config_path_for(git_dir)
      return unless cfg
      in_origin = false
      File.each_line(cfg) do |line|
        next unless in_origin || line.includes?('[')
        stripped = line.strip
        if stripped.starts_with?('[')
          in_origin = stripped.matches?(/\A\[(?i:remote)[ \t]+"origin"\][ \t]*(?:[#;].*)?\z/)
          next
        end
        next unless in_origin
        # Exact key (not `urlx`), and git allows the value quoted.
        key, separator, raw = stripped.partition('=')
        next if separator.empty? || key.strip.downcase != "url"

        if value = config_value(raw)
          return value unless value.empty?
        end
      end
      nil
    end

    # A comment starts outside double quotes. Strip whitespace around the
    # value before decoding quotes and escapes so quoted spaces survive.
    private def config_value(raw : String) : String?
      return raw.strip unless raw.matches?(/["#;\\]/)
      match = raw.match(/\A((?:[^"#;\\]|"(?:[^"\\]|\\[ntb"\\])*"|\\[ntb"\\])*)(?=[#;]|\z)/)
      return unless match

      match[1].strip.gsub(/"|\\[ntb"\\]/) do |token|
        case token
        when %(")   then ""
        when %q(\n) then "\n"
        when %q(\t) then "\t"
        when %q(\b) then "\b"
        else             token[1..]
        end
      end
    end

    # Handles the three forms commonly seen in `.git/config`:
    #   https://github.com/owner/repo.git
    #   git@github.com:owner/repo.git
    #   ssh://git@github.com/owner/repo
    private def parse_remote(url : String) : NamedTuple(host: String?, repo: String?)
      stripped = url.strip.rstrip('/').rchop(".git")

      # Host excludes any `:port` so ssh://host:2222 and git@host: tag alike.
      if m = stripped.match(/\A[a-z]+:\/\/(?:[^@\/]+@)?([^\/:]+)(?::\d+)?\/(?:.*\/)?([^\/]+)\z/i)
        return {host: host_label(m[1]), repo: m[2]}
      end
      # scp-like, with or without `user@` (`github.com:o/r`).
      if m = stripped.match(/\A(?:[^@\/]+@)?([^:\/]+):(?!(?:\/\/|:))(?:.*\/)?([^\/]+)\z/)
        return {host: host_label(m[1]), repo: m[2]}
      end
      {host: nil, repo: nil}
    end

    # Map raw hostnames to short, friendly labels. Unknown hosts pass through
    # unchanged so users on self-hosted Forgejo/Gitea/etc still get a tag.
    private HOSTS = {
      "github.com" => "github", "gitlab.com" => "gitlab",
      "bitbucket.org" => "bitbucket", "codeberg.org" => "codeberg",
    }
    private SUFFIXES = HOSTS.map { |domain, label| {".#{domain}", label} }

    private def host_label(host : String) : String
      h = host.downcase
      HOSTS[h]?.try { |label| return label }
      SUFFIXES.each { |suffix, label| return label if h.ends_with?(suffix) }
      h
    end
  end
end
