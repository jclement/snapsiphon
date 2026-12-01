# frozen_string_literal: true

require_relative "support"

module Release
  class StoreTest < ReleaseTest
    def prepare(version = "1.0.0", answers: ["yes"], **options)
      run_command(PrepareStore, version: version, answers: answers, **options)
    end

    def refused(message, version = "1.0.0", **options)
      refute prepare(version, **options), "should have been refused: #{message}"
      assert_shown message
      assert_empty uploaded
      assert_empty @apple.changes
      assert_empty @uploads
      assert_empty local_tags + remote_tags
    end

    def assert_prepared(version = "1.0.0")
      assert_equal 1, uploaded.size, "there must be exactly one build"
      build = uploaded.first.split.last
      edited = @apple.versions.find { |item| item[:number] == version }
      assert_equal "b#{build}", edited[:build]
      assert_equal "MANUAL", edited[:release]
      assert_equal Fake::REVIEW_ITEM["phone_number"], @apple.review["contactPhone"]
      assert_includes @apple.review["notes"], Fake::REVIEW_ITEM["secret_access_key"]
      assert_equal false, @apple.age["lootBox"]
      assert_equal ["v#{version}"], remote_tags
      assert_equal head, git("rev-parse", "v#{version}^{commit}")
      assert Records.new(File.join(@root, ".git/snapsiphon-release")).load(version).finished
    end

    # ---- The whole thing ----

    def test_prepares_everything_and_never_submits
      assert prepare, shown
      assert_prepared
      assert_shown "It has NOT been submitted"
      refute @apple.submitted?
      assert_empty(@apple.requests.select { |_, path, _| path.include?("reviewSubmission") })
      assert_equal [false], @uploads.map { |options| options[:submit_for_review] }, "Fastlane must not submit"
      assert_equal [false], @uploads.map { |options| options[:automatic_release] }, "the release must be manual"
      assert_no_secrets
    end

    def test_only_ever_uses_the_mode_that_cannot_submit
      prepare
      assert_equal [:prepare], @modes.uniq, "store used a mode that can do more"
    end

    def test_shows_and_backs_up_the_current_listing_first
      @apple.screenshots["APP_IPHONE_67"] = [["mine.png", "abc"]]
      assert prepare, shown
      assert_shown "    - Old description"
      assert_shown "    + Your photos. Your keys. Your bucket."
      assert_shown "version 1.0 becomes 1.0.0"
      folder = Dir[File.join(@root, "build/release/backups/*")].first
      assert_equal "Old description", JSON.parse(File.read(File.join(folder, "listing.json")))["description"]
      assert_equal "image", File.read(File.join(folder, "APP_IPHONE_67-01.png"))
      assert_empty git("status", "--porcelain")
    end

    # ---- Failing at each step, then running it again ----

    FAILURES = {
      "archive" => [->(test) { test.switch("archive-fails") }, ->(test) { test.switch("archive-fails", on: false) }],
      "upload" => [->(test) { test.switch("upload-fails") }, ->(test) { test.switch("upload-fails", on: false) }],
      "upload response" => [->(test) { test.switch("upload-response-lost") },
                            ->(test) { test.switch("upload-response-lost", on: false) }],
      "listing" => [->(test) { test.fastlane_error = "fake problem" }, ->(test) { test.fastlane_error = nil }],
      "age rating" => [->(test) { test.apple.fail_on = ["PATCH", /ageRating/] }, ->(test) { test.apple.fail_on = nil }],
      "review details" => [->(test) { test.apple.fail_on = ["PATCH", /ReviewDetails/] }, ->(test) { test.apple.fail_on = nil }],
      "choosing the build" => [->(test) { test.apple.fail_on = ["PATCH", /relationships.build/] },
                               ->(test) { test.apple.fail_on = nil }],
      "push" => [->(test) { test.block_push }, ->(test) { test.block_push(on: false) }]
    }.freeze

    attr_reader :apple

    def fastlane_error=(message)
      @fastlane_error = message && RuntimeError.new(message)
    end

    def block_push(on: true)
      hook = File.join(@sandbox, "origin.git/hooks/pre-receive")
      return FileUtils.rm(hook) unless on

      File.write(hook, "#!/bin/sh\nexit 1\n")
      FileUtils.chmod(0o755, hook)
    end

    FAILURES.each do |step, (break_it, fix_it)|
      define_method("test_can_run_again_after_failing_at_#{step.tr(' ', '_')}") do
        break_it.call(self)
        refute prepare, "#{step} should have failed: #{shown}"
        assert_empty remote_tags
        assert_empty local_tags unless step == "push"
        assert_no_secrets

        fix_it.call(self)
        @now += 7200
        assert prepare(step == "archive" ? "1.0.0" : nil), shown
        assert_prepared
        refute @apple.submitted?
        assert_no_secrets
      end
    end

    def test_running_it_again_after_it_finished_changes_nothing
      assert prepare, shown
      before = @apple.changes.size
      assert prepare, shown
      assert_equal before, @apple.changes.size
      assert_equal 1, @uploads.size
      assert_prepared
    end

    # ---- Reusing builds ----

    def test_reuses_the_testflight_build_of_this_commit
      assert run_command(TestFlight, version: "1.0.0"), shown
      FileUtils.rm_rf(File.join(@root, ".git/snapsiphon-release")) # Such as on another Mac: the tag is enough.
      assert prepare(nil), shown
      assert_shown "already uploaded, will be reused"
      assert_prepared
    end

    def test_does_not_trust_a_tag_whose_build_apple_does_not_have
      git("tag", "-a", "v1.0.0", "-m", "SnapSiphon 1.0.0 (build 202601010000, abc)")
      git("push", "-q", "origin", "main", "v1.0.0")
      refute prepare
      assert_shown "App Store Connect doesn't have build 202601010000"
      assert_empty uploaded
    end

    def test_refuses_a_version_tagged_on_another_commit
      assert run_command(TestFlight, version: "1.0.0"), shown
      commit("later work", "notes.txt" => "later")
      refute prepare
      assert_shown "1.0.0 must be greater than the last tag (v1.0.0)"
    end

    def test_refuses_builds_from_an_unknown_commit
      @apple.builds << { id: "bx", version: "1.0.0", number: "202601010000", state: "VALID", encryption: false }
      refused "nothing here to show which commit it came from"
    end

    def test_a_build_apple_rejects_is_replaced_by_a_new_one
      sync_builds
      original = @apple.on_request
      @apple.on_request = lambda do |method, path|
        original.call(method, path)
        @apple.builds.first[:state] = "INVALID" if @apple.builds.one?
      end
      refute prepare
      assert_shown "Apple marked build 202612011030 INVALID"
      assert_empty local_tags
      assert prepare, shown
      assert_equal 2, uploaded.uniq.size
      assert_equal "b#{uploaded.last.split.last}", @apple.versions.first[:build]
    end

    def test_stops_waiting_for_processing_and_can_continue_later
      sync_builds
      original = @apple.on_request
      processing = true
      @apple.on_request = lambda do |method, path|
        original.call(method, path)
        @apple.builds.each { |build| build[:state] = processing ? "PROCESSING" : "VALID" }
      end
      refute prepare
      assert_shown "Apple is still processing build"
      assert_empty local_tags
      processing = false
      assert prepare(nil), shown
      assert_prepared
    end

    # ---- Refusing ----

    def test_refuses_without_a_terminal
      refused "release:store needs a person at a terminal", tty: false
      assert_empty calls
    end

    def test_anything_but_yes_changes_nothing
      ["", "y", "YES", "no"].each { |answer| refused "stopped; nothing more was changed", answers: [answer] }
    end

    def test_refuses_the_same_git_problems_as_a_release
      write("notes.txt", "changed")
      refused "working tree is dirty"
    end

    def test_failing_checks_stop_it_before_1password
      @checks = Class.new { def require! = raise(Error, "fix the failed checks above first") }.new
      refused "fix the failed checks"
      refute_includes calls, "op read"
    end

    def test_failing_tests_stop_it
      switch("tests-fail")
      refused "the tests failed"
    end

    def test_refuses_the_wrong_language
      @apple.locale = "en-US"
      refused "the listing files are en-CA, but the app's primary language is en-US"
    end

    def test_refuses_to_delete_a_review_attachment
      @apple.review = { "notes" => "Jeff's notes" }
      @apple.review_attachments = 1
      refused "Fastlane would delete it"
    end

    def test_refuses_while_a_version_is_in_review
      @apple.versions.first[:state] = "WAITING_FOR_REVIEW"
      refused "version 1.0 is WAITING_FOR_REVIEW"
    end

    def test_later_versions_need_whats_new
      @apple.versions.first[:state] = "READY_FOR_DISTRIBUTION"
      refused "needs What's New text"
    end

    def test_later_versions_can_start_with_the_last_ones_review_details
      commit("notes", "fastlane/metadata/en-CA/release_notes.txt" => "Better backups.")
      @apple.versions.first[:state] = "READY_FOR_DISTRIBUTION"
      @apple.review = { "notes" => "old notes", "contactEmail" => "x" }
      assert prepare, shown
      assert_shown "a new version, 1.0.0, is created"
      assert_prepared
    end

    def test_stops_if_the_listing_changes_after_the_summary
      edit = lambda do
        @apple.text["description"] = "Jeff edited this"
        "yes"
      end
      refute prepare(answers: [edit]), "should have stopped instead of replacing the listing edit"
      assert_shown "App Store Connect changed after the summary was shown"
      assert_empty @uploads
      assert_empty local_tags
      assert_equal "Jeff edited this", @apple.text["description"]
    end

    # ---- Review details edited after the summary ----

    EMPTY_REVIEWS = [nil, {}, { "notes" => "", "contactEmail" => nil }].freeze

    # Edits the review details just before yes is typed, and checks they're kept.
    def stops_after_review_edit(before, after)
      @output = FakeOutput.new
      @apple.review = before
      edit = lambda do
        @apple.review = after
        "yes"
      end
      refute prepare(answers: [edit]), "should have stopped instead of replacing the edit"
      assert_shown "the review details changed in App Store Connect"
      assert_empty(@apple.changes.select { |_, path, _| path.include?("ReviewDetail") })
      assert_empty local_tags + remote_tags
    end

    def test_stops_if_the_review_details_change_after_the_summary
      stops_after_review_edit({ "notes" => "first" }, { "notes" => "Jeff edited this" })
      assert_shown "App Review contact and notes: WILL BE REPLACED"
      assert_equal "Jeff edited this", @apple.review["notes"]
      refute_includes shown, "Jeff edited this"
    end

    def test_stops_if_the_review_details_are_cleared_after_the_summary
      EMPTY_REVIEWS.each { |empty| stops_after_review_edit({ "notes" => "first" }, empty) }
    end

    def test_stops_if_matching_review_details_are_cleared_after_the_summary
      matching = ReviewNotes.attributes(@root, PrivateDetails.review(context)).transform_keys(&:to_s)
      stops_after_review_edit(matching, nil)
      assert_shown "App Review contact and notes: no changes"
    end

    def test_stops_if_review_details_are_added_after_the_summary
      EMPTY_REVIEWS.each { |empty| stops_after_review_edit(empty, { "notes" => "Jeff added this" }) }
      assert_shown "App Review contact and notes: none there now, will be added"
      assert_equal "Jeff added this", @apple.review["notes"]
    end

    def test_fills_in_review_details_that_were_empty_all_along
      @apple.review = { "notes" => "" }
      assert prepare, shown
      assert_shown "none there now, will be added"
      assert_prepared
    end

    # `review` is what the new version starts with.
    def prepare_new_version(review)
      commit("notes", "fastlane/metadata/en-CA/release_notes.txt" => "Better backups.")
      @apple.versions.first[:state] = "READY_FOR_DISTRIBUTION"
      @apple.review = { "notes" => "last version's notes" }
      @new_version_review = -> { review }
      prepare
    end

    def test_a_version_created_in_this_run_can_start_with_no_review_details
      assert prepare_new_version(nil), shown
      assert_shown "a new version, 1.0.0, is created"
      assert_prepared
    end

    def test_stops_if_a_version_created_in_this_run_has_other_review_details
      refute prepare_new_version({ "notes" => "Jeff added this" }), "should have stopped instead of replacing the edit"
      assert_shown "the review details changed in App Store Connect"
      assert_equal "Jeff added this", @apple.review["notes"]
      assert_empty local_tags
    end

    # ---- The review item ----

    def bad_review(message, **changes)
      op_item("SnapSiphon App Review", JSON.generate(Fake::REVIEW_ITEM.merge(changes.transform_keys(&:to_s)).compact))
      refused message
      assert_no_secrets
    end

    def test_refuses_a_missing_review_item
      FileUtils.rm(File.join(@state, "op-SnapSiphon App Review"))
      refused "couldn't read op://Private/SnapSiphon App Review/notesPlain from 1Password"
    end

    # Refused before anything is uploaded, and the value isn't shown or saved.
    def refuses_value(field, value)
      @output = FakeOutput.new
      op_item("SnapSiphon App Review", JSON.generate(Fake::REVIEW_ITEM.merge(field => value)))
      refused "op://Private/SnapSiphon App Review/notesPlain: #{field} must be"
      refute_includes shown, value.strip, "the bad #{field} was shown"
      saved = Dir.glob(File.join(@sandbox, "**/*"), File::FNM_DOTMATCH).select { |file| File.file?(file) }
      saved.reject { |file| File.basename(file).start_with?("op-") }.each do |file|
        refute_includes File.binread(file), value.strip.b, file
      end
      refute_includes calls, "xcodebuild"
    end

    def test_refuses_bad_phone_numbers_without_showing_them
      number = Fake::NUMBER
      [number.delete("+"), "00#{number.delete('+')}", "+1234567", "+#{'7' * 16}", "#{number} ext 5", "#{number}x",
       "+#{number}", "#{number}/2", "+1555O104477", "#{number}\n#{number}\nz"].each { |bad| refuses_value("phone_number", bad) }
    end

    def test_sends_the_phone_number_exactly_as_it_was_checked
      digits = Fake::NUMBER.delete("+")
      spaced = " +#{digits[0]} (#{digits[1, 3]}) #{digits[4, 3]}-#{digits[7, 2]}.[#{digits[9, 2]}]\u00A0"
      op_item("SnapSiphon App Review", JSON.generate(Fake::REVIEW_ITEM.merge("phone_number" => spaced)))
      assert prepare, shown
      assert_equal Fake::NUMBER, @apple.review["contactPhone"]
      ["+#{'4' * 8}", "+#{'4' * 15}"].each do |limit|
        op_item("SnapSiphon App Review", JSON.generate(Fake::REVIEW_ITEM.merge("phone_number" => limit)))
        assert_equal limit, PrivateDetails.review(context)["phone_number"].reveal
      end
    end

    def test_refuses_bad_email_addresses_without_showing_them
      ["zqnobody", "zqnobody@", "@zqnobody.test", "zqnobody@localhost", "zq nobody@fake.test", "<zqnobody@fake.test>",
       "zqnobody@fake..test", "zqnobody@fake.test, zqother@fake.test", "zqnobody@fake.test\nzqother"].each do |bad|
        refuses_value("email_address", bad)
      end
    end

    def test_refuses_incomplete_or_unsafe_review_details
      bad_review "is missing: phone_number", phone_number: nil
      bad_review "is missing: bucket", bucket: " "
      bad_review "path_style must be on or off", path_style: "yes"
      bad_review "available_until must be at least 14 days away", available_until: "2026-12-05"
      bad_review "available_until must be a date", available_until: "soon"
      bad_review "must be different, random and at least 16 characters", folder: "zqfolder-01"
      bad_review "must be different, random", spare_folder_1: Fake::REVIEW_ITEM["folder"]
      bad_review "still have a placeholder", bucket: "<BUCKET>"
      bad_review "the limit is 4000", region: "r" * 4000
    end

    def test_broken_items_never_show_their_contents
      op_item("SnapSiphon App Review", "{ \"secret_access_key\": \"#{Fake::REVIEW_ITEM['secret_access_key']}\" oops")
      refused "op://Private/SnapSiphon App Review/notesPlain is not valid JSON"
      assert_no_secrets
    end

    # ---- Listing only ----

    def test_listing_uploads_only_text_and_screenshots
      assert run_command(UploadListing, answers: ["yes"]), shown
      assert_equal 1, @uploads.size
      assert_equal "1.0", @uploads.first[:app_version]
      assert_equal [["PATCH", "/v1/ageRatingDeclarations/age1"]], @apple.changes.map { |change| change.first(2) }
      refute_includes calls, "SnapSiphon App Review"
      refute_includes calls, "xcodebuild"
      assert_empty local_tags + uploaded
    end

    def test_listing_asks_first_and_does_nothing_when_nothing_changed
      refute run_command(UploadListing, answers: ["no"])
      assert_empty @uploads
      assert run_command(UploadListing, answers: ["yes"]), shown
      assert run_command(UploadListing, answers: []), shown
      assert_shown "No changes."
      assert_equal 1, @uploads.size
    end

    def test_listing_skips_unchanged_screenshots
      assert run_command(UploadListing, answers: ["yes"]), shown
      @apple.text["description"] = "edited"
      assert run_command(UploadListing, answers: ["yes"]), shown
      assert_equal [false, true], (@uploads.map { |options| options[:skip_screenshots] })
    end

    def test_fastlane_errors_about_review_details_are_hidden
      self.fastlane_error = "Invalid contact phone #{Fake::NUMBER}"
      refute run_command(UploadListing, answers: ["yes"])
      assert_shown "hidden because they're private"
      assert_no_secrets
    end
  end
end
