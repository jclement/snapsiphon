# frozen_string_literal: true

# Looks for keys and review details in everything git could publish: working
# files, staged files, and commits that aren't on origin yet. In working and
# staged files, it also looks for server details. Reports only where it found a
# problem and what kind, never the text itself.
#
# This file is public, so it can't name a private server. Names come from a file
# inside .git, which can't be committed and is shared by every worktree.
require "json"
require_relative "context"

module Release
  class PrivateScan
    SECRET_FIELDS = "secret_access_key|access_key_id|first_name|last_name|phone_number|email_address|" \
                    "folder|spare_folder_[12]|issuer_id|key_id"
    # A value made of "…", "<" or "." is an example, not a real value.
    REAL = '(?![<.…\s"]|")[^"]{2,}'

    ANYWHERE = {
      "an Apple private key" => /-----BEGIN (?:EC )?PRIVATE KEY-----(?:\\n|\s)*[A-Za-z0-9+\/]{40,}/,
      "an age secret key" => /AGE-SECRET-KEY-1[0-9A-Z]{50,}/i,
      "a filled-in private field" => /"(?:#{SECRET_FIELDS})"\s*:\s*"#{REAL}"/,
      "a filled-in review storage key" => /(?:Secret access key|Access key ID|Key prefix \(folder\)|Spare folders):[ \t]*(?![<\s]|leave blank)\S{6,}/
    }.freeze
    # Contact details are checked only in release files. Elsewhere, such as the
    # export notes, public addresses are expected.
    RELEASE_FILES = %r{\A(?:fastlane/|RELEASING\.md\z|docs/app-store/)}
    CONTACT = {
      "an email address" => /(?<![\w.+-])(?!support@straybits\.ca|crypt(?:-supp8)?@bis\.doc\.gov|enc@nsa\.gov)[\w.+-]+@[\w-]+\.[a-z]{2,}/i,
      "a phone number" => /(?<![\w.-])(?:\+\d{1,3}[ .-]?)?\(?\d{3}\)?[ .-]\d{3}[ .-]\d{4}(?![\w-])|\+\d{10,14}\b/
    }.freeze
    # A path on a server. Web addresses that contain /docker/ are fine.
    SERVER_PATH = %r{(?<![\w./:-])/docker/\w}
    LOCAL_FILE = "snapsiphon-release/private-patterns.txt"
    SHORTEST_PATTERN = 4 # Anything shorter would match ordinary words.
    FORBIDDEN_PATHS = %r{(?:\A|/)(?:review_information/|AuthKey[^/]*\z|[^/]+\.p8\z|\.env(?:\.[^/]*)?\z)}

    def initialize(ctx) = @ctx = ctx

    def problems = (working_files + staged_files + unpushed_commits).uniq

    # Things to mention that aren't problems.
    def notes
      return [] unless local_patterns.empty?

      ["private server names weren't checked: .git/#{LOCAL_FILE} is missing or has no names in it. See RELEASING.md"]
    end

    # Server details in a working or staged file, or in its name.
    def scan_server(text, path)
      text = clean(text)
      names = local_patterns.any? { |pattern| pattern.match?(clean(path)) } ? ["#{path}: the file name has a private server name"] : []
      return names if text.include?("\0")

      found = { "a server path" => [SERVER_PATH], "a private server name" => local_patterns }.filter_map do |kind, patterns|
        match = patterns.filter_map { |pattern| pattern.match(text) }.min_by { |item| item.begin(0) }
        "#{path}:#{match.pre_match.count("\n") + 1}: looks like #{kind}" if match
      end
      names + found
    end

    # Problems in one piece of text. Doesn't include the text.
    def scan(text, path)
      found = FORBIDDEN_PATHS.match?(path) ? ["#{path}: this kind of file must not be committed"] : []
      text = clean(text)
      return found if text.include?("\0")

      patterns = RELEASE_FILES.match?(path) ? ANYWHERE.merge(CONTACT) : ANYWHERE
      patterns.each do |kind, pattern|
        match = pattern.match(text)
        found << "#{path}:#{match.pre_match.count("\n") + 1}: looks like #{kind}" if match
      end
      found
    end

    private

    def clean(text) = text.dup.force_encoding("UTF-8").scrub("")
    def scan_file(text, path) = scan(text, path) + scan_server(text, path)

    # One plain-text name per line, in any mix of capitals. Lines starting with #
    # are comments. Errors give the line number, never what's on the line.
    def local_patterns
      @local_patterns ||= begin
        folder = git("rev-parse", "--path-format=absolute", "--git-common-dir").strip
        file = File.join(folder, LOCAL_FILE)
        lines = File.exist?(file) ? clean(File.binread(file)).lines.map(&:strip) : []
        lines.each_with_index.filter_map do |line, index|
          next if line.empty? || line.start_with?("#")
          raise Error, ".git/#{LOCAL_FILE} line #{index + 1} is too short" if line.length < SHORTEST_PATTERN

          Regexp.new(Regexp.escape(line), Regexp::IGNORECASE)
        end
      end
    rescue SystemCallError
      raise Error, ".git/#{LOCAL_FILE} can't be read", cause: nil
    end

    def working_files
      list("ls-files", "-z", "--cached", "--others", "--exclude-standard").flat_map do |path|
        full = @ctx.path(path)
        File.file?(full) && !File.symlink?(full) ? scan_file(File.binread(full), path) : []
      end
    end

    # A staged file can be different from the one on disk.
    def staged_files
      list("diff", "--cached", "--name-only", "-z", "--diff-filter=d").flat_map do |path|
        scan_file(git("show", ":#{path}"), path).map { |problem| "#{problem} (staged)" }
      end
    end

    # A push publishes every commit, so deleting a secret in a later one isn't enough.
    def unpushed_commits
      _, _, known = @ctx.capture("git", "show-ref", "--verify", "--quiet", "refs/remotes/origin/main")
      return [] unless known

      git("rev-list", "origin/main..HEAD").split.flat_map do |commit|
        list("diff-tree", "--root", "-m", "--no-commit-id", "--name-only", "-r", "-z", "--diff-filter=d", commit)
          .uniq.flat_map do |path|
            scan(git("show", "#{commit}:#{path}"), path).map { |problem| "#{problem} (in unpushed commit #{commit[0, 7]})" }
          end
      end
    end

    def list(*arguments) = git(*arguments).split("\0")

    def git(*arguments)
      out, _, ok = @ctx.capture("git", *arguments)
      raise Error, "couldn't check the files for private details (git #{arguments.first} failed)" unless ok

      out
    end
  end
end
