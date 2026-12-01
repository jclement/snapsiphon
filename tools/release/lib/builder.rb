# frozen_string_literal: true

# Archives the app and uploads it, without ever creating a second build for the
# same commit and version. A retry keeps the first attempt's build number, and
# Apple won't accept the same number twice.
require "json"
require_relative "context"
require_relative "leftovers"
require_relative "records"
require_relative "private_details"

module Release
  class Builder
    def initialize(ctx, repository, records, leftovers)
      @ctx = ctx
      @repository = repository
      @records = records
      @leftovers = leftovers
    end

    # The saved record for this version and commit, or a new one.
    def record_for(version, commit)
      saved = @records.load(version)
      return saved if saved&.usable_for?(commit)

      build = @ctx.now.utc.strftime("%Y%m%d%H%M") # For example, 202607221530.
      build = (saved.build.to_i + 1).to_s if saved && build.to_i <= saved.build.to_i
      @records.save(Records::Record.new(version: version, build: build, commit: commit, state: "new", finished: false))
    end

    def archive_path(record) = @ctx.path("build", "SnapSiphon-#{record.version}.xcarchive")

    def archive!(record)
      if File.directory?(archive_path(record)) && archive_problems(record).empty?
        return @ctx.say("✓ reusing the archive already made from this commit")
      end

      hash = @repository.short(record.commit)
      @ctx.say "▸ v#{record.version}  build #{record.build}  commit #{hash}"
      FileUtils.rm_rf(archive_path(record))
      raise Error, "xcodegen failed" unless @ctx.run("xcodegen", "generate", "--quiet")

      log = @ctx.path("build", "archive-#{record.version}.log")
      archived = @ctx.run_logged(log, *@ctx.heavy(*@leftovers.recorded(
        "archiving v#{record.version}",
        "xcodebuild", "-project", "SnapSiphon.xcodeproj", "-scheme", "SnapSiphon",
        "-destination", "generic/platform=iOS", "-archivePath", archive_path(record), "-allowProvisioningUpdates",
        "MARKETING_VERSION=#{record.version}", "CURRENT_PROJECT_VERSION=#{record.build}",
        "GIT_COMMIT_HASH=#{hash}", "archive"
      )))
      raise Error, failure("archive failed", log) unless archived

      problems = archive_problems(record)
      raise Error, "the archive isn't right, so it wasn't uploaded:\n  #{problems.join("\n  ")}" unless problems.empty?

      @ctx.say "✓ archived"
    end

    # `find_build` takes a record, and returns Apple's copy of that build or nil.
    def upload!(record, key, find_build:)
      return @ctx.say("✓ build #{record.build} from this commit is already uploaded") if record.uploaded?

      # A previous attempt may have reached Apple even though it reported a failure.
      if record.state == "uploading" && find_build.call(record)
        mark(record, "uploaded")
        return @ctx.say("✓ the last upload did reach Apple, so build #{record.build} will be reused")
      end

      archive!(record)
      @repository.unchanged!(record.commit)
      mark(record, "uploading")
      @ctx.say "▸ uploading to App Store Connect (TestFlight)…"
      log = @ctx.path("build", "upload-#{record.version}.log")
      uploaded = PrivateDetails.with_key_file(key) do |authentication|
        @ctx.run_logged(log, *@ctx.heavy(*@leftovers.recorded(
          "uploading v#{record.version}",
          "xcodebuild", "-exportArchive", "-archivePath", archive_path(record),
          "-exportOptionsPlist", @ctx.path("scripts", "ExportOptions.plist"), "-allowProvisioningUpdates", *authentication
        )), hide: [key[:key_id], key[:issuer_id]])
      end
      unless uploaded
        raise Error, failure("the upload FAILED, so nothing was tagged. Wait a few minutes, then run the same " \
                             "command again. It keeps this build number, so it can't create a duplicate", log)
      end

      mark(record, "uploaded")
      @ctx.say "✓ uploaded to App Store Connect"
    end

    def mark(record, state)
      record.state = state
      @records.save(record)
    end

    def finish(record)
      record.finished = true
      @records.save(record)
    end

    # What's wrong with the built app itself, not just the project settings.
    def archive_problems(record)
      app = File.join(archive_path(record), "Products/Applications/SnapSiphon.app")
      out, _, ok = @ctx.capture("plutil", "-convert", "json", "-o", "-", File.join(app, "Info.plist"))
      return ["the archive has no readable app Info.plist"] unless ok

      info = JSON.parse(out)
      expected = {
        "CFBundleIdentifier" => "ca.straybits.snapsiphon", "CFBundleShortVersionString" => record.version,
        "CFBundleVersion" => record.build, "SnapSiphonGitCommit" => @repository.short(record.commit),
        "UIDeviceFamily" => [1]
      }
      problems = expected.filter_map do |name, value|
        "#{name} is #{info[name].inspect}, not #{value.inspect}" unless info[name] == value
      end
      problems << "PrivacyInfo.xcprivacy is missing" unless File.exist?(File.join(app, "PrivacyInfo.xcprivacy"))
      problems << "a StoreKit test file is included" unless Dir[File.join(app, "**/*.storekit")].empty?
      problems
    end

    private

    def failure(summary, log)
      errors = File.exist?(log) ? File.readlines(log).grep(/error:/).first(5).map(&:strip) : []
      ["#{summary} (see #{log})", *errors].join("\n  ")
    end
  end
end
