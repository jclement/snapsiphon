# frozen_string_literal: true

require_relative "support"

module Release
  class TestFlightTest < ReleaseTest
    def release(version = "0.2.8", **options) = run_command(TestFlight, version: version, **options)

    def refused(message, version = "0.2.8")
      refute release(version), "should have been refused: #{message}"
      assert_shown message
      assert_empty local_tags
      assert_empty remote_tags
      assert_empty uploaded
    end

    # ---- Refusing to start ----

    def test_refuses_a_dirty_tree
      write("notes.txt", "changed")
      refused "working tree is dirty"
    end

    def test_refuses_another_branch
      git("switch", "-q", "-c", "feature/x")
      refused "must run from main (currently 'feature/x')"
    end

    def test_refuses_out_of_date_main
      git("push", "-q", "origin", "main")
      git("reset", "-q", "--hard", "HEAD~1")
      refused "behind or has diverged"
    end

    def test_refuses_an_existing_tag_and_older_or_invalid_versions
      refused "must be greater than the last tag (v0.2.6)", "0.2.6"
      refused "must be greater than the last tag (v0.2.6)", "0.1.9"
      refused "is not X.Y.Z semver", "1.0"
    end

    def test_refuses_to_publish_private_details
      commit("oops", "notes.txt" => "AGE-SECRET-KEY-1#{'Q' * 58}")
      refused "looks like an age secret key"
    end

    def test_failing_tests_stop_the_release
      switch("tests-fail")
      refused "the tests failed"
      assert_equal 0, count("archives")
    end

    def test_a_missing_key_item_stops_the_release
      FileUtils.rm(File.join(@state, "op-SnapSiphon ASC API Key"))
      refused "couldn't read op://Private/SnapSiphon ASC API Key/notesPlain"
    end

    # ---- Versions ----

    def test_version_choices
      assert_equal({ patch: "0.2.3", minor: "0.3.0", major: "1.0.0" }, Versions.choices("0.2.1"))
      assert Versions.newer?("0.10.0", "0.9.9")
    end

    def test_asks_for_a_version_and_defaults_to_patch_plus_two
      assert release(nil, answers: [""]), shown
      assert_equal ["v0.2.8"], remote_tags
      assert_shown "1) 0.2.8  (patch, default)"
      assert_shown "2) 0.3  (minor; tag v0.3.0)"
    end

    def test_needs_a_version_without_a_terminal
      refute release(nil, tty: false)
      assert_shown "requires a terminal; pass X.Y.Z explicitly"
    end

    def test_ignores_tags_that_are_not_stable_versions
      git("tag", "v9.0.0-beta")
      assert release
    end

    # ---- Releasing ----

    def test_uploads_then_tags_and_pushes
      assert release, shown
      assert_equal ["0.2.8 202612011030"], uploaded
      assert_equal head, git("rev-parse", "v0.2.8^{commit}")
      assert_equal head, git("ls-remote", "origin", "refs/heads/main").split.first
      short = git("rev-parse", "--short", "HEAD")
      assert_equal "SnapSiphon 0.2.8 (build 202612011030, #{short})", git("tag", "--list", "--format=%(contents)", "v0.2.8")
      assert_operator calls.index("mise run check"), :<, calls.index("xcodebuild -project")
    end

    def test_no_upload_never_tags
      assert release("0.2.8", upload: false), shown
      assert_empty local_tags + remote_tags, "--no-upload must not tag"
      assert_empty uploaded
      assert_equal 1, count("archives")
    end

    def test_archive_failure_means_no_upload_or_tag
      switch("archive-fails")
      refused "archive failed"
      assert_shown "error: fake archive failure"
    end

    def test_checks_the_archive_before_uploading_it
      switch("archive-is-ipad")
      refused "UIDeviceFamily is [2], not [1]"
    end

    def test_upload_failure_means_no_tag_and_a_retry_keeps_the_build_number
      switch("upload-fails")
      refused "the upload FAILED, so nothing was tagged"
      switch("upload-fails", on: false)
      @now += 3600
      assert release, shown
      assert_equal ["0.2.8 202612011030"], uploaded
      assert_equal 1, count("archives"), "the archive should be reused"
      assert_equal ["v0.2.8"], remote_tags
    end

    def test_an_upload_whose_response_was_lost_is_not_repeated
      switch("upload-response-lost")
      refute release
      assert_empty local_tags
      worked = release
      assert_equal 1, count("upload-attempts"), "the build was uploaded again"
      assert worked, shown
      assert_shown "the last upload did reach Apple"
      assert_equal 1, uploaded.size
      assert_equal [:read], @modes.uniq
    end

    def test_a_failed_push_can_be_finished_without_another_build
      hook = File.join(@sandbox, "origin.git/hooks/pre-receive")
      File.write(hook, "#!/bin/sh\nexit 1\n")
      FileUtils.chmod(0o755, hook)
      refute release
      assert_shown "the push failed"
      assert_empty remote_tags
      refute_equal head, git("ls-remote", "origin", "refs/heads/main").split.first

      FileUtils.rm(hook)
      assert release(nil), shown
      assert_shown "picking up v0.2.8"
      assert_equal 1, uploaded.size
      assert_equal ["v0.2.8"], remote_tags
    end

    def test_an_unfinished_release_blocks_another_version_of_the_same_commit
      switch("upload-response-lost")
      refute release
      refute release("0.3.0"), "another version of the same commit was released"
      assert_shown "v0.2.8 (build 202612011030) from this commit isn't finished"
      assert_equal 1, uploaded.size
    end

    def test_a_different_commit_never_reuses_the_build
      switch("upload-response-lost")
      refute release
      switch("upload-response-lost", on: false)
      commit("another change", "notes.txt" => "different")
      assert release, shown
      assert_equal ["0.2.8 202612011030", "0.2.8 202612011031"], uploaded, "each commit needs its own build"
      assert_equal "202612011031", Repository.new(context).tag("0.2.8").build
    end

    def test_does_not_tag_if_the_repository_changes_during_the_upload
      switch("change-repository")
      refute release, "it was released even though the repository changed"
      assert_shown "the repository changed while this was running"
      assert_empty local_tags
    end

    # ---- The Apple key ----

    def test_the_key_file_is_private_and_always_deleted
      [false, true].each do |fails|
        switch("upload-fails", on: fails)
        release(fails ? "0.3.0" : "0.2.8")
        commit("next")
        assert_equal "600", File.read(File.join(@state, "key-mode")).strip
        refute File.exist?(File.read(File.join(@state, "key-path")).strip), "the key file wasn't deleted"
      end
      assert_empty Dir.children(@temporary)
      assert_no_secrets
    end

    def test_the_upload_log_hides_the_key_and_issuer_ids
      assert release
      log = File.read(File.join(@root, "build/upload-0.2.8.log"))
      assert_includes log, "Command line invocation"
      refute_includes log, "ZQKEYID777"
      refute_includes log, "zq-issuer-5555"
    end
  end
end
