# frozen_string_literal: true

# The release commands. Each one does its checks before it changes anything.
require_relative "app_store"
require_relative "builder"
require_relative "checks"
require_relative "leftovers"
require_relative "listing_upload"
require_relative "lock"
require_relative "private_details"
require_relative "records"
require_relative "repository"
require_relative "review_notes"
require_relative "versions"

module Release
  # What the commands share. Tests replace `api_factory`, `uploader` and `checks`.
  class Command
    def initialize(ctx, api_factory: nil, uploader: nil, checks: nil, fetcher: nil)
      @ctx = ctx
      @api_factory = api_factory || ->(key, mode) { AppleAPI.new(key, mode: mode) }
      @uploader = uploader
      @fetcher = fetcher
      @listing = Listing.new(ctx.root)
      @checks = checks || Checks.new(ctx, @listing)
      @repository = Repository.new(ctx)
      @folder = File.join(@repository.common_dir, "snapsiphon-release")
      @records = Records.new(@folder)
      @leftovers = Leftovers.new(@folder)
      @builder = Builder.new(ctx, @repository, @records, @leftovers)
    end

    private

    # Every command that changes anything does all its work inside this. It runs
    # in the lane's own process for Fastlane, so that process holds the lock.
    # The lock must come first: see leftovers.rb.
    def exclusively
      Lock.hold(@folder) do
        @leftovers.check!
        yield
      end
    end

    def store(key, mode) = AppStore.new(@api_factory.call(key, mode), @listing)

    def listing_upload(store, key)
      options = @fetcher ? { fetcher: @fetcher } : {}
      ListingUpload.new(@ctx, @listing, store, uploader: ->(settings) { @uploader.call(key, settings) }, **options)
    end

    def test!
      @ctx.say "▸ running the full test gate (mise run check)…"
      passed = @ctx.run(*@ctx.heavy(*@leftovers.recorded("running the tests", "mise", "run", "check")))
      raise Error, "the tests failed, so nothing was built or uploaded" unless passed
    end

    # An unfinished release of this exact commit must be finished first.
    # Otherwise the same commit could be uploaded twice.
    def unfinished_version(requested, commit)
      record = @records.unfinished(commit)
      return nil unless record
      if requested && requested != record.version
        raise Error, "v#{record.version} (build #{record.build}) from this commit isn't finished. " \
                     "Run the same command with #{record.version} to finish it"
      end

      @ctx.say "▸ picking up v#{record.version} (build #{record.build}) where it stopped"
      record.version
    end

    def new_version(requested)
      latest = @repository.latest_version
      version = requested || Versions.choose(@ctx, latest)
      Versions.validate!(version, latest)
      version
    end
  end

  # ---- mise run release ----
  class TestFlight < Command
    def run(version: nil, upload: true) = exclusively { release(version, upload) }

    private

    def release(version, upload)
      @repository.ready!
      commit = @repository.head
      private_check!
      resumed = unfinished_version(version, commit)
      version = resumed || new_version(version)
      Versions.validate!(version, @repository.latest_version(except: version)) if resumed

      test!
      @repository.unchanged!(commit)
      record = @builder.record_for(version, commit)
      return archive_only(record) unless upload

      key = record.uploaded? ? nil : PrivateDetails.apple_key(@ctx)
      @builder.upload!(record, key, find_build: ->(found) { store(key, :read).build(found.version, found.build) })
      @repository.tag_and_push!(version: version, build: record.build, commit: commit)
      @builder.finish(record)
      @ctx.say "✅ v#{version} released (build #{record.build}); archive at #{@builder.archive_path(record)}"
    end

    # Pushing publishes these commits, so look for private details first.
    def private_check!
      scan = PrivateScan.new(@ctx)
      found = scan.problems
      scan.notes.each { |note| @ctx.say "! NOTE  #{note}" }
      raise Error, "private details found:\n  #{found.join("\n  ")}" unless found.empty?
    end

    # A tag must mean the build was uploaded, so this doesn't create one.
    def archive_only(record)
      @builder.archive!(record)
      @ctx.say "✅ archived only. Nothing was uploaded, tagged or pushed: #{@builder.archive_path(record)}"
    end
  end

  # ---- mise run release:status ----
  class Status < Command
    def run
      store = store(PrivateDetails.apple_key(@ctx), :read)
      @ctx.say "App:              #{store.name}"
      match = store.primary_locale == @listing.locale ? "matches" : "DOES NOT MATCH"
      @ctx.say "Primary language: #{store.primary_locale} (#{match} fastlane/release.json)"
      show_versions(store)
      show_builds(store)
      show_purchases(store.purchases)
      @ctx.say
      @ctx.say "Nothing was changed."
    end

    private

    def show_versions(store)
      @ctx.say "Versions:"
      store.versions.first(10).each { |v| @ctx.say "  #{v.number}  #{v.state}  release: #{v.release_type || 'not set'}" }
    end

    def show_builds(store)
      @ctx.say "Recent builds:"
      store.builds.each do |build|
        encryption = build.encryption.nil? ? "encryption question not answered" : "non-exempt encryption: #{build.encryption}"
        @ctx.say "  #{build.version} (#{build.number})  #{build.state}#{' EXPIRED' if build.expired}  " \
                 "#{build.uploaded}  #{encryption}"
      end
    end

    def show_purchases(purchases)
      return @ctx.say "Purchases: none" if purchases.empty?

      @ctx.say "Leftover purchases (the app is free, and no command changes, submits or deletes these):"
      purchases.each { |purchase| @ctx.say "  #{purchase.name}  #{purchase.product}  #{purchase.state}" }
    end
  end

  # ---- mise run release:listing ----
  class UploadListing < Command
    def run = exclusively { upload_listing }

    private

    def upload_listing
      @ctx.require_terminal!("release:listing")
      @checks.require!
      key = PrivateDetails.apple_key(@ctx)
      upload = listing_upload(store(key, :prepare), key)
      plan = upload.plan
      upload.show(plan)
      return unless upload.anything?(plan)

      @ctx.confirm!("Upload these changes? This doesn't upload a build or submit anything.")
      upload.upload!(plan)
    end
  end

  # ---- mise run release:store ----
  # Never submits. Its client mode, :prepare, can't send submission requests.
  class PrepareStore < Command
    PROCESSING_CHECKS = 120
    PROCESSING_PAUSE = 30

    def run(version: nil) = exclusively { prepare(version) }

    private

    def prepare(version)
      @ctx.require_terminal!("release:store")
      @checks.require!
      @repository.ready!
      commit = @repository.head
      version = choose_version(version, commit)
      test!
      @repository.unchanged!(commit)

      # Read and check both 1Password items now, not after a long build.
      key = PrivateDetails.apple_key(@ctx)
      review = ReviewNotes.attributes(@ctx.root, PrivateDetails.review(@ctx))
      store = store(key, :prepare)
      store.check_locale!
      record = choose_build_record(store, version, commit)
      upload = listing_upload(store, key)
      plan = upload.plan(number: version)
      # A new version starts with a copy of the last one's review details.
      review_version = plan.version || store.versions.first
      review_before = fingerprint(store, review_version)
      show(upload, plan, record, review_change(store, review_version, review, review_before))
      @ctx.confirm!("Prepare version #{version} in App Store Connect? This doesn't submit it.")

      @builder.upload!(record, key, find_build: ->(found) { store.build(found.version, found.build) })
      upload.upload!(plan)
      # If this run created the version, it may not have the last one's details.
      save_review(store, version, review, plan.version ? [review_before] : [review_before, nil])
      select_build(store, version, record)
      @repository.tag_and_push!(version: version, build: record.build, commit: commit)
      @builder.finish(record)
      @ctx.say "✅ version #{version} (build #{record.build}) is ready to check in App Store Connect. " \
               "It has NOT been submitted. When you're ready, run: mise run release:submit"
    end

    def choose_version(requested, commit)
      resumed = unfinished_version(requested, commit)
      if resumed
        Versions.validate!(resumed, @repository.latest_version(except: resumed))
        return resumed
      end

      # A build already sent to TestFlight from this commit can be used as it is.
      latest = @repository.latest_version
      candidate = requested || latest
      tag = @repository.tag(candidate)
      return candidate if tag && tag.commit == commit

      new_version(requested)
    end

    # Reuses a build only when there's proof it came from this exact commit.
    def choose_build_record(store, version, commit)
      saved = @records.load(version)
      tag = @repository.tag(version)
      return tagged_record(store, tag, commit) if tag && !(saved&.usable_for?(commit) && saved.uploaded?)

      # Builds for this version with no record here could be from any commit.
      if (saved.nil? || saved.state == "new") && !store.builds(version: version).empty?
        raise Error, "App Store Connect already has a build for #{version}, and there's nothing here to show which " \
                     "commit it came from. Choose a newer version"
      end
      @builder.record_for(version, commit)
    end

    # The release command's tag says which build it uploaded from which commit.
    def tagged_record(store, tag, commit)
      unless tag.commit == commit && tag.build && @repository.remote_tag_commit(tag.version) == commit
        raise Error, "v#{tag.version} is already tagged, but not for this commit on origin. Choose a newer version"
      end
      unless store.build(tag.version, tag.build)
        raise Error, "v#{tag.version} is tagged, but App Store Connect doesn't have build #{tag.build}. If it was " \
                     "just uploaded, wait a few minutes. Otherwise choose a newer version"
      end

      @records.save(Records::Record.new(version: tag.version, build: tag.build, commit: commit,
                                        state: "uploaded", finished: true))
    end

    def show(upload, plan, record, review_change)
      upload.show(plan)
      @ctx.say
      reused = record.uploaded? ? "already uploaded, will be reused" : "will be built and uploaded"
      @ctx.say "Build: #{record.build} from commit #{@repository.short(record.commit)} (#{reused})"
      @ctx.say "App Review contact and notes: #{review_change}"
      @ctx.say "Release after approval: manual"
    end

    # The details are private, so this says only whether they'd change.
    def review_change(store, version, review, before)
      return "no changes" if review_matches?(store, version, review)

      before ? "WILL BE REPLACED (not shown or backed up: they're private)" : "none there now, will be added"
    end

    def review_matches?(store, version, review)
      current = store.review_detail(version)
      !current.nil? && review.all? { |name, value| current[:attributes][name] == value }
    end

    # Detects edits made in App Store Connect while this was running, without
    # keeping a copy. Contains only what this command replaces. nil means there's
    # nothing there.
    def fingerprint(store, version)
      current = version && store.review_detail(version)
      return nil unless current

      fields = current[:attributes].slice("contactFirstName", "contactLastName", "contactPhone", "contactEmail", "notes")
      fields.values.all? { |value| value.to_s.empty? } ? nil : Digest::SHA256.hexdigest(JSON.generate(fields))
    end

    # `expected` lists the fingerprints that mean nobody has edited the details.
    def save_review(store, number, review, expected)
      version = editable!(store, number)
      return if review_matches?(store, version, review)
      unless expected.include?(fingerprint(store, version))
        raise Error, "the review details changed in App Store Connect after you confirmed, so they weren't replaced. " \
                     "Check them there, then run this again"
      end

      store.save_review_detail(version, store.review_detail(version), review)
      @ctx.say "✓ review contact and notes saved"
    end

    def select_build(store, number, record)
      build = wait_for_build(store, record)
      version = editable!(store, number)
      if build.encryption.nil?
        @ctx.say "! Apple needs an export compliance answer for this build. Jeff must answer it in App Store Connect: " \
                 "TestFlight > iOS builds > #{build.number}. See docs/app-store/encryption-decision.md"
      end
      store.choose_build(version, build) unless version.build_id == build.id
      @ctx.say "✓ build #{build.number} chosen for version #{number}"
    end

    def wait_for_build(store, record)
      PROCESSING_CHECKS.times do |attempt|
        build = store.build(record.version, record.build)
        return build if build&.state == "VALID" && !build.expired
        reject!(record, build) if build && (build.expired || %w[FAILED INVALID].include?(build.state))

        @ctx.say "▸ waiting for Apple to process build #{record.build}…" if (attempt % 10).zero?
        @ctx.pause(PROCESSING_PAUSE)
      end
      raise Error, "Apple is still processing build #{record.build}. Run the same command again later; it will reuse this build"
    end

    def reject!(record, build)
      state = build.expired ? "expired" : build.state
      if record.finished
        raise Error, "Apple marked build #{record.build} #{state}, and v#{record.version} is already tagged. Choose a newer version"
      end

      @builder.mark(record, "rejected")
      raise Error, "Apple marked build #{record.build} #{state}. Check Apple's email. Fix the problem, then run this " \
                   "again to make a new build"
    end

    def editable!(store, number)
      version = store.editable_version
      return version if version&.number == number

      raise Error, "App Store Connect's editable version isn't #{number}. Check it there, then run this again"
    end
  end

  # ---- mise run release:submit ----
  class Submit < Command
    SUBMITTABLE = (AppStore::EDITABLE + %w[READY_FOR_REVIEW]).freeze
    BUSY = %w[WAITING_FOR_REVIEW IN_REVIEW UNRESOLVED_ISSUES CANCELING COMPLETING].freeze
    Target = Struct.new(:version, :build, :tag, :drafts, :problems, keyword_init: true) do
      # Everything a submission may contain: the app version and nothing else.
      def items = [["appStoreVersions", version.id]]
    end

    def run = exclusively { check_and_submit }

    private

    def check_and_submit
      @ctx.require_terminal!("release:submit")
      @repository.fetch_tags!
      store = store(PrivateDetails.apple_key(@ctx), :submit)
      target = examine(store)
      show(store, target)
      unless target.problems.empty?
        raise Error, "this can't be submitted yet:\n  #{target.problems.join("\n  ")}"
      end

      confirm_manual_items!
      number = target.version.number
      typed = @ctx.ask("This sends SnapSiphon to App Review. Type the version number to submit it: ")
      raise Error, "that doesn't match #{number}, so nothing was submitted" unless typed == number
      unless examine(store) == target
        raise Error, "something changed in App Store Connect or git after the summary was shown. Nothing was submitted; run this again"
      end

      send!(store, target)
    end

    def examine(store)
      store.check_locale!
      version = store.versions.find { |item| SUBMITTABLE.include?(item.state) }
      raise Error, "App Store Connect has no version to submit. Run mise run release:store first" unless version

      build = store.builds(version: version.number, limit: 200).find { |item| item.id == version.build_id }
      drafts = store.submissions("READY_FOR_REVIEW").to_h { |draft| [draft["id"], store.submission_items(draft["id"]).sort] }
      target = Target.new(version: version, build: build, tag: @repository.tag(version.number), drafts: drafts)
      target.problems = build_problems(target) + review_problems(store, version) + draft_problems(store, target)
      target
    end

    def build_problems(target)
      version = target.version
      found = []
      found << "release type is #{version.release_type || 'not set'}, not MANUAL; run release:store" unless version.release_type == "MANUAL"
      return found << "no build is chosen; run release:store" unless target.build

      build = target.build
      found << "build #{build.number} is #{build.expired ? 'expired' : build.state}" if build.expired || build.state != "VALID"
      if build.encryption.nil?
        found << "Apple needs an export compliance answer. Jeff must answer it in App Store Connect: TestFlight > " \
                 "iOS builds > #{build.number}. This tool won't answer it"
      end
      found + tag_problems(target.tag, build)
    end

    # The tag proves which public commit this build came from.
    def tag_problems(tag, build)
      return ["v#{build.version} isn't tagged, so the build's commit can't be confirmed; run release:store"] unless tag

      found = []
      found << "tag v#{tag.version} is for build #{tag.build || 'unknown'}, not #{build.number}" unless tag.build == build.number
      found << "tag v#{tag.version} on origin isn't the same commit" unless @repository.remote_tag_commit(tag.version) == tag.commit
      found
    end

    # Never includes any of the details themselves.
    def review_problems(store, version)
      details = (store.review_detail(version) || {})[:attributes] || {}
      names = %w[contactFirstName contactLastName contactPhone contactEmail notes]
      missing = names.select { |name| details[name].to_s.strip.empty? }
      found = missing.empty? ? [] : ["the review details are missing: #{missing.join(', ')}"]
      found << "the review notes still have a placeholder" if details["notes"].to_s.match?(ReviewNotes::PLACEHOLDER)
      found
    end

    def draft_problems(store, target)
      found = store.submissions(*BUSY).map do |submission|
        "another submission is #{submission.dig('attributes', 'state')}; finish it in App Store Connect"
      end
      found << "there's more than one draft submission; remove the extra ones in App Store Connect" if target.drafts.size > 1
      unless target.drafts.values.all? { |items| (items - target.items).empty? }
        found << "the draft submission has something else in it; remove that in App Store Connect"
      end
      # It's in a draft somewhere, so it must be the one that will be submitted.
      if target.version.state == "READY_FOR_REVIEW" && !(target.items - target.drafts.values.flatten(1)).empty?
        found << "the version is marked ready for review but isn't in the draft; check it in App Store Connect"
      end
      found
    end

    def show(store, target)
      @ctx.say
      @ctx.say "READY TO SUBMIT TO APP REVIEW"
      @ctx.say "  App:          #{store.name}"
      @ctx.say "  Version:      #{target.version.number} (#{target.version.state})"
      @ctx.say "  Build:        #{target.build&.number || 'none chosen'}"
      @ctx.say "  Commit:       #{target.tag&.commit || 'unknown'}"
      @ctx.say "  Release type: #{target.version.release_type || 'not set'}"
      @ctx.say "  Submitting:   only this app version"
      @ctx.say
      @ctx.say "Only you can confirm these:"
      @listing.config["manualItems"].each { |item| @ctx.say "  [ ] #{item}" }
      @ctx.say
    end

    def confirm_manual_items!
      @listing.config["manualItems"].each do |item|
        next if @ctx.ask("Done: #{item}? Type yes or no: ") == "yes"

        raise Error, "not submitted, because this isn't done: #{item}"
      end
    end

    def send!(store, target)
      draft = target.drafts.keys.first || store.create_submission
      store.add_version(draft, target.version.id) if target.drafts.fetch(draft, []).empty?
      # Last check: the draft must have exactly what was shown.
      unless store.submission_items(draft).sort == target.items.sort
        raise Error, "the draft doesn't match what was shown, so it wasn't submitted. Check it in App Store Connect"
      end

      store.submit(draft)
      @ctx.say "✅ version #{target.version.number} is submitted. After approval, release it yourself in App Store Connect."
    end
  end
end
