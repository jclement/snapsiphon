# frozen_string_literal: true

# Runs the release commands that don't use Fastlane. Use the mise tasks (see
# RELEASING.md). `listing` and `store` upload with Fastlane, so they start from
# fastlane/Fastfile instead.
require_relative "lib/commands"
require_relative "lib/guard"

module Release
  module CLI
    USAGE = "usage: mise run release [X.Y.Z] [--no-upload]\n" \
            "       With no version, choose a patch, minor or major release.\n" \
            "       --no-upload only makes the archive. It doesn't upload, tag or push."

    module_function

    def run(ctx, arguments)
      command, *rest = arguments
      case command
      when "testflight" then testflight(ctx, rest)
      when "check" then no_more!(rest) && check(ctx)
      when "status" then no_more!(rest) && Status.new(ctx).run
      when "submit" then no_more!(rest) && Submit.new(ctx).run
      when "scan" then no_more!(rest) && scan(ctx)
      when "fingerprint" then no_more!(rest) && ctx.say(screenshots(ctx).fingerprint)
      when "screenshots-done" then screenshots(ctx).save_lock(rest.fetch(0))
      else raise Error, "unknown command '#{command}'"
      end
    end

    # No command accepts an option that could skip a question or check.
    def no_more!(rest)
      raise Error, "unexpected option '#{rest.first}'" unless rest.empty?

      true
    end

    def testflight(ctx, arguments)
      return ctx.say(USAGE) if arguments.intersect?(%w[-h --help])

      options, versions = arguments.partition { |argument| argument.start_with?("-") }
      unknown = options - ["--no-upload"]
      raise Error, "unknown option: #{unknown.first}" unless unknown.empty?
      raise Error, "specify only one version" if versions.size > 1

      TestFlight.new(ctx).run(version: versions.first, upload: options.empty?)
    end

    def check(ctx)
      checks = Checks.new(ctx, Listing.new(ctx.root))
      checks.show
      raise Error, "not ready to release" unless checks.passed?
    end

    def scan(ctx)
      scan = PrivateScan.new(ctx)
      found = scan.problems
      scan.notes.each { |note| ctx.say "! NOTE  #{note}" }
      raise Error, "private details found:\n  #{found.join("\n  ")}" unless found.empty?

      ctx.say "✓ no private details found in the files, staged changes or unpushed commits"
    end

    def screenshots(ctx) = Screenshots.new(ctx, Listing.new(ctx.root).locale)
  end
end

if $PROGRAM_NAME == __FILE__
  ctx = Release::Context.new(root: File.expand_path("../..", __dir__))
  exit(Release.guard(ctx) { Release::CLI.run(ctx, ARGV) })
end
