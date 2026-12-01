# frozen_string_literal: true

# Only one release command may make changes at a time.
require_relative "running_command"

module Release
  class TwoProcessTest < ProcessTest
    # Starts a release and waits until it's asking which version to make.
    def start_choosing
      first = start
      wait_until("it asks for a version") { first.shown.include?("Selection [1]:") }
      first
    end

    def assert_refused(second, first)
      refute second.finish, "the second release should have been refused"
      assert_includes second.shown, "another release command is already running"
      assert first.running?, "the first release should still be running:\n#{first.shown}"
    end

    # --no-upload is first because only the lock can stop it. The others could
    # also be stopped by the first release's record.
    def assert_all_refused(first)
      [%w[0.2.8 --no-upload], %w[0.3.0], %w[0.2.8]].each { |arguments| assert_refused start(*arguments), first }
    end

    def assert_only_first_released(first)
      assert first.finish, first.shown
      assert_equal ["0.2.8"], uploaded.map { |line| line.split.first }
      assert_equal ["v0.2.8"], remote_tags
      assert_equal ["0.2.8.json"], Dir.children(release_folder).grep(/json/)
      assert_equal 1, count("archives")
    end

    def test_a_second_release_cannot_start_while_the_first_chooses_a_version
      first = start_choosing
      assert_refused start("0.3.0"), first
      first.type ""
      assert_only_first_released first
    end

    def test_a_second_release_cannot_start_during_the_upload
      switch("pause-upload")
      first = start("0.2.8")
      wait_until("the upload starts") { paused?("upload") }
      assert_all_refused first
      assert_equal 1, count("upload-attempts")
      switch("pause-upload", on: false)
      assert_only_first_released first
    end

    def test_the_lock_is_held_until_the_push_finishes
      hook = File.join(@sandbox, "origin.git/hooks/pre-receive")
      File.write(hook, "#!/bin/bash\n#{pause_script('push')}")
      FileUtils.chmod(0o755, hook)
      switch("pause-push")
      first = start("0.2.8")
      wait_until("the push starts") { paused?("push") }
      assert_all_refused first
      switch("pause-push", on: false)
      assert_only_first_released first
    end

    def test_the_lock_covers_other_worktrees
      other = File.join(@sandbox, "other")
      # Both have main checked out, so only the lock can stop the second one.
      git("worktree", "add", "-q", "--force", other, "main")
      first = start_choosing
      assert_refused start("0.3.0", folder: other), first
      first.type ""
      assert_only_first_released first
    end

    def test_a_killed_release_frees_the_lock_even_if_its_upload_is_still_running
      switch("pause-upload")
      first = start("0.2.8")
      wait_until("the upload starts") { paused?("upload") }
      first.kill
      assert Process.kill(0, paused_pid("upload")), "the upload should have outlived the release"
      free = begin
        Lock.hold(release_folder) { true }
      rescue Error
        false
      end
      assert free, "a killed release's upload kept the lock"
    end
  end

  class LockTest < ReleaseTest
    COMMANDS = {
      "testflight" => [TestFlight, { version: "1.0.0" }], "listing" => [UploadListing, {}],
      "store" => [PrepareStore, { version: "1.0.0" }], "submit" => [Submit, {}]
    }.freeze

    COMMANDS.each do |name, (type, arguments)|
      define_method("test_#{name}_stops_at_once_if_the_lock_is_taken") do
        # It would complain about this if it read the records first.
        write(".git/snapsiphon-release/1.0.0.json", "not a record")
        Lock.hold(release_folder) { run_command(type, answers: ["yes"], **arguments) }
        assert_shown "another release command is already running"
        assert_empty calls
        assert_empty @apple.requests
      end
    end

    # Checks at every question, every request to Apple and the Fastlane upload.
    def test_commands_that_use_apple_hold_the_lock_until_they_finish
      held = Hash.new { |all, name| all[name] = [] }
      now = nil
      sync_builds
      add_builds = @apple.on_request
      @apple.on_request = lambda do |*request|
        held[now] << locked?
        add_builds.call(*request)
      end
      @during_fastlane = -> { held[now] << locked? }
      ask = ->(answer) { -> { held[now] << locked? and answer } }
      yes = ask.call("yes")
      answers = { "listing" => [yes], "store" => [yes],
                  "submit" => ([yes] * listing.config["manualItems"].size) + [ask.call("1.0.0")] }

      %w[listing store submit].each do |name|
        now = name
        type, arguments = COMMANDS.fetch(name)
        assert run_command(type, answers: answers.fetch(name), **arguments), shown
        refute_empty held[name]
        assert held[name].all?, "#{name} let go of the lock too soon"
        refute locked?, "#{name} should let go of the lock when it finishes"
      end
    end

    def test_a_failed_command_frees_the_lock
      switch("tests-fail")
      refute run_command(TestFlight, version: "0.2.8")
      refute locked?
      assert_path_exists File.join(release_folder, Lock::NAME)
    end

    def test_commands_that_change_nothing_do_not_need_the_lock
      Lock.hold(release_folder) { assert run_command(Status), shown }
    end

    # Another process could be partway through writing its own temporary file.
    def test_saving_a_record_leaves_other_temporary_files_alone
      other = File.join(release_folder, "1.0.0.json.tmp")
      write(".git/snapsiphon-release/1.0.0.json.tmp", "another process's file")
      records = Records.new(release_folder)
      names = []
      rename = File.method(:rename)
      record = Records::Record.new(version: "1.0.0", build: "1", commit: "abc", state: "new", finished: false)
      File.stub(:rename, ->(from, to) { (names << from) && rename.call(from, to) }) { 2.times { records.save(record) } }

      assert_path_exists other, "another process's temporary file was used"
      assert_equal 2, names.uniq.size, "each save needs its own temporary file"
      assert_equal record, records.load("1.0.0")
      assert_equal [other], Dir[File.join(release_folder, "*.tmp")]
    end

    def locked?
      File.open(File.join(release_folder, Lock::NAME)) { |file| !file.flock(File::LOCK_EX | File::LOCK_NB) }
    end
  end
end
