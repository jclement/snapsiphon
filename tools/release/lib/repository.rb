# frozen_string_literal: true

# Everything the release commands ask git, or change with it.
require_relative "context"
require_relative "versions"

module Release
  class Repository
    Tag = Struct.new(:version, :commit, :build, keyword_init: true)

    FETCH_FAILED = "couldn't fetch main and the tags from origin. Check your connection, and that no tag here " \
                   "is different from the one on origin (git fetch --tags shows the reason)"

    def initialize(ctx) = @ctx = ctx

    def head = git!("rev-parse", "HEAD")
    def short(commit) = git!("rev-parse", "--short", commit)
    def branch = git!("branch", "--show-current")
    def clean? = git!("status", "--porcelain").empty?
    def common_dir = git!("rev-parse", "--path-format=absolute", "--git-common-dir")

    def fetch_tags!
      _, _, ok = git("fetch", "--quiet", "--tags", "origin")
      raise Error, FETCH_FAILED unless ok
    end

    # Every reason a release can't start here. Reads from origin, changes no branch.
    def problems
      found = []
      found << "releases must run from main (currently '#{branch}')" unless branch == "main"
      found << "working tree is dirty; commit your changes first" unless clean?
      _, _, has_origin = git("remote", "get-url", "origin")
      return found << "git remote 'origin' is not configured" unless has_origin

      _, _, fetched = git("fetch", "--quiet", "--tags", "origin")
      return found << FETCH_FAILED unless fetched

      _, _, has_main = git("show-ref", "--verify", "--quiet", "refs/remotes/origin/main")
      _, _, up_to_date = git("merge-base", "--is-ancestor", "origin/main", "HEAD") if has_main
      found << "local main is behind or has diverged from origin/main; update it first" if has_main && !up_to_date
      found
    end

    def ready!
      found = problems
      raise Error, found.join("\n  ") unless found.empty?
    end

    # Nothing may change while a long build or upload is running.
    def unchanged!(commit)
      return if head == commit && branch == "main" && clean?

      raise Error, "the repository changed while this was running. Nothing was tagged. Run it again from a clean main"
    end

    # ---- Tags ----

    # Newest stable vX.Y.Z tag, without the "v". `except` ignores an unfinished
    # release's own tag, so that release can be picked up again.
    def latest_version(except: nil)
      tags = git!("tag", "--list").lines.map(&:strip)
      versions = tags.filter_map { |tag| tag.delete_prefix("v") if tag.match?(/\Av\d+\.\d+\.\d+\z/) } - [except]
      versions.max_by { |version| Versions.parts(version) } || raise(Error, "no stable vX.Y.Z release tag found")
    end

    # The local tag, with the build number the release script saved in its message.
    def tag(version)
      _, _, exists = git("show-ref", "--verify", "--quiet", "refs/tags/v#{version}")
      return nil unless exists

      message = git!("tag", "--list", "--format=%(contents)", "v#{version}")
      Tag.new(version: version, commit: git!("rev-parse", "v#{version}^{commit}"), build: message[/\(build (\d+),/, 1])
    end

    # The commit that origin's tag points at, or nil if origin doesn't have the tag.
    def remote_tag_commit(version)
      name = "refs/tags/v#{version}"
      lines = git!("ls-remote", "origin", name, "#{name}^{}").lines.map(&:split)
      found = lines.find { |_, ref| ref.end_with?("^{}") } || lines.first
      found&.first
    end

    # Call this only after the build has uploaded. Safe to repeat: it reuses a
    # tag for the same commit and build, and refuses any other.
    def tag_and_push!(version:, build:, commit:)
      unchanged!(commit)
      existing = tag(version)
      if existing && (existing.commit != commit || existing.build != build)
        raise Error, "tag v#{version} already exists for a different commit or build"
      end
      unless existing
        git!("tag", "-a", "v#{version}", "-m", "SnapSiphon #{version} (build #{build}, #{short(commit)})", commit)
      end
      # Atomic: origin gets both main and the tag, or neither.
      _, error, pushed = git("push", "--atomic", "origin", "#{commit}:refs/heads/main", "refs/tags/v#{version}")
      return if pushed

      raise Error, "the build is uploaded and tagged here, but the push failed. " \
                   "Fix the problem below, then run the same command again to finish.\n  #{error.strip}"
    end

    private

    def git(*arguments) = @ctx.capture("git", *arguments)

    def git!(*arguments)
      out, error, ok = git(*arguments)
      raise Error, "git #{arguments.first} failed: #{error.strip}" unless ok

      out.strip
    end
  end
end
