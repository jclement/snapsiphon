# frozen_string_literal: true

require_relative "support"

module Release
  class SubmitTest < ReleaseTest
    def setup
      super
      assert run_command(PrepareStore, version: "1.0.0", answers: ["yes"]), shown
      @done = ["yes"] * listing.config["manualItems"].size
      @apple.requests.clear
      @modes = []
      @output = FakeOutput.new
    end

    def submit(answers = @done + ["1.0.0"], **options) = run_command(Submit, answers: answers, **options)

    def refused(message, *answers, **options)
      refute submit(*answers, **options), "should have been refused: #{message}"
      assert_shown message
      refute @apple.submitted?
      assert_empty @apple.changes
    end

    def test_submits_only_the_app_version
      refute_empty @apple.purchases, "this test needs a leftover purchase"
      # Checked first, because a wrong item also stops the submission.
      submitted = submit
      added = @apple.changes.select { |_, path, _| path == "/v1/reviewSubmissionItems" }
      assert_equal [{ "reviewSubmission" => { "data" => { "type" => "reviewSubmissions", "id" => "s1" } },
                      "appStoreVersion" => { "data" => { "type" => "appStoreVersions", "id" => "v1" } } }],
                   added.map { |_, _, body| body["data"]["relationships"] }, "only the app version may be added"
      assert submitted, shown
      assert @apple.submitted?
      assert_equal [%w[appStoreVersions v1]], @apple.drafts["s1"]
      refute(@apple.requests.any? { |_, path, _| path.include?("inAppPurchase") }, "submit must not look for purchases")
      ["Version:      1.0.0", "Build:        202612011030", "Commit:       #{head}", "Release type: MANUAL",
       "Submitting:   only this app version"].each { |text| assert_shown text }
      listing.config["manualItems"].each { |item| assert_shown "[ ] #{item}" }
      assert_no_secrets
    end

    # ---- A person has to do it ----

    def test_refuses_without_a_terminal
      refused "release:submit needs a person at a terminal", tty: false
      assert_empty @modes
    end

    def test_the_version_must_be_typed_exactly
      ["yes", "", "1.0", "1.0.0.", "v1.0.0"].each { |typed| refused "doesn't match 1.0.0", @done + [typed] }
    end

    def test_every_manual_item_must_be_confirmed
      @done.each_index do |index|
        refused "not submitted, because this isn't done", @done[0, index] + ["no"] + (["yes"] * 20)
      end
      refused "not submitted, because this isn't done", [""] + (["yes"] * 20)
      refused "no answer given", @done
    end

    def test_no_option_or_environment_variable_skips_the_questions
      [%w[submit --yes], %w[submit 1.0.0], %w[submit --force], %w[submit version:1.0.0]].each do |arguments|
        error = assert_raises(Error) { CLI.run(context, arguments) }
        assert_includes error.message, "unexpected option"
      end
      %w[CI YES FORCE SKIP_CONFIRM FASTLANE_HIDE_PROMPTS SUBMIT SNAPSIPHON_SUBMIT].each { |name| ENV[name] = "1" }
      refused "needs a person at a terminal", tty: false
      refused "doesn't match", @done + [""]
      source = Dir[File.join(__dir__, "../lib/*.rb")].reject { |file| file.end_with?("fastlane_support.rb") }
      uses = source.flat_map { |file| File.read(file).scan(/ENV\b.*/) }
      assert_equal 1, uses.size, "only looking up programs in PATH may read the environment"
      assert_includes uses.first, "PATH"
    end

    # ---- Checks before asking ----

    def test_refuses_anything_that_is_not_ready
      version = @apple.versions.first
      build = @apple.builds.first
      {
        "release type is AFTER_APPROVAL, not MANUAL" => [version, :release, "AFTER_APPROVAL"],
        "no build is chosen" => [version, :build, nil],
        "is INVALID" => [build, :state, "INVALID"],
        "Jeff must answer it in App Store Connect" => [build, :encryption, nil],
        "missing: contactPhone" => [@apple.review, "contactPhone", ""],
        "the review notes still have a placeholder" => [@apple.review, "notes", "Key: <SECRET_ACCESS_KEY>"]
      }.each do |message, (target, name, value)|
        original = target[name]
        target[name] = value
        refused message
        target[name] = original
      end
      assert submit, shown
    end

    def test_refuses_the_wrong_language_or_a_version_in_review
      @apple.locale = "en-US"
      refused "primary language is en-US"
      @apple.locale = "en-CA"
      @apple.versions.first[:state] = "IN_REVIEW"
      refused "no version to submit"
    end

    def test_refuses_a_build_that_does_not_match_the_tag
      git("tag", "-f", "-a", "v1.0.0", "-m", "SnapSiphon 1.0.0 (build 202601010000, abc)")
      refused "no tag here is different from the one on origin"
      git("push", "-q", "-f", "origin", "v1.0.0")
      refused "is for build 202601010000, not 202612011030"
    end

    def test_refuses_a_tag_that_is_not_on_origin
      git("push", "-q", "origin", ":refs/tags/v1.0.0")
      refused "on origin isn't the same commit"
    end

    def test_refuses_while_another_submission_is_open
      %w[WAITING_FOR_REVIEW IN_REVIEW UNRESOLVED_ISSUES].each do |state|
        @apple.busy = [state]
        refused "another submission is #{state}"
      end
    end

    # ---- Drafts ----

    def test_refuses_a_draft_with_anything_else_in_it
      @apple.drafts["s1"] = [%w[appEvents e1]]
      refused "something else in it"
    end

    def test_refuses_a_draft_with_a_purchase_in_it
      purchase = %w[inAppPurchaseVersions pv1]
      [[purchase], [%w[appStoreVersions v1], purchase]].each do |items|
        @apple.drafts["s1"] = items
        refused "something else in it"
        assert_equal items, @apple.drafts["s1"]
      end
    end

    def test_does_not_submit_a_purchase_added_at_the_last_moment
      @apple.on_request = lambda do |method, path|
        @apple.drafts["s1"] << %w[inAppPurchaseVersions pv1] if method == "POST" && path == "/v1/reviewSubmissionItems"
      end
      submit
      refute @apple.submitted?, "a draft with a purchase in it was submitted"
      assert_shown "the draft doesn't match what was shown"
    end

    def test_finishes_an_empty_draft
      @apple.drafts["s1"] = []
      assert submit, shown
      assert_equal [%w[appStoreVersions v1]], @apple.drafts["s1"]
      refute(@apple.changes.any? { |_, path, _| path == "/v1/reviewSubmissions" }, "it must use the existing draft")
    end

    def test_submits_a_draft_that_already_has_the_version
      @apple.drafts["s1"] = [%w[appStoreVersions v1]]
      @apple.versions.first[:state] = "READY_FOR_REVIEW"
      assert submit, shown
      assert @apple.submitted?
      assert_equal 1, @apple.changes.size, "only the submit request was needed"
    end

    def test_refuses_a_version_that_is_in_another_draft
      @apple.versions.first[:state] = "READY_FOR_REVIEW"
      refused "marked ready for review but isn't in the draft"
    end

    def test_can_run_again_after_failing_at_each_step
      [["POST", %r{/reviewSubmissions\z}], ["POST", /Items/], ["PATCH", /reviewSubmissions/]].each do |failure|
        @apple.fail_on = failure
        refute submit
        refute @apple.submitted?
      end
      @apple.fail_on = nil
      assert submit, shown
      assert @apple.submitted?
      assert_equal [%w[appStoreVersions v1]], @apple.drafts["s1"]
    end

    def test_stops_if_anything_changes_while_it_is_asking
      change = lambda do
        @apple.builds << { id: "other", version: "1.0.0", number: "202612020000", state: "VALID", encryption: false }
        @apple.versions.first[:build] = "other"
        "1.0.0"
      end
      refused "something changed in App Store Connect or git", @done + [change]
    end
  end

  class StatusTest < ReleaseTest
    def test_shows_everything_and_changes_nothing
      @apple.builds << { id: "b1", version: "0.2.6", number: "202609010000", state: "VALID", encryption: nil }
      assert run_command(Status, tty: false), shown
      ["SnapSiphon", "en-CA (matches", "1.0  PREPARE_FOR_SUBMISSION", "0.2.6 (202609010000)  VALID",
       "encryption question not answered", "no command changes, submits or deletes these",
       "Old Purchase  ca.straybits.snapsiphon.old  READY_TO_SUBMIT"].each { |text| assert_shown text }
      assert_empty @apple.changes
      assert_equal [:read], @modes
      refute_includes calls, "SnapSiphon App Review"
      refute(@apple.requests.any? { |_, path, _| path.include?("ReviewDetail") })
    end

    def test_points_out_the_wrong_language_and_shows_when_there_are_no_purchases
      @apple.locale = "en-US"
      @apple.purchases.clear
      assert run_command(Status), shown
      assert_shown "en-US (DOES NOT MATCH"
      assert_shown "Purchases: none"
    end
  end
end
