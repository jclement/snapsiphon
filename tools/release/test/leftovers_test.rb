# frozen_string_literal: true

# A build, upload or test run can outlive the release that started it. Another
# release mustn't start until it's finished, and must never stop it.
require_relative "running_command"

module Release
  class LeftoversProcessTest < ProcessTest
    # Starts a release, waits until it's paused, then stops only the release.
    def kill_release_during(name)
      switch("pause-#{name}")
      first = start("0.2.8")
      wait_until("it's paused: #{name}") { paused?(name) }
      first.kill
      paused_pid(name)
    end

    def assert_refused(second, pid, work)
      refute second.finish, "the second release should have been refused"
      refute_includes second.shown, "another release command is already running", "the lock should have been free"
      assert_includes second.shown, "still running: process #{pid} (#{work})"
      assert_includes second.shown, "Wait for that process to finish, or stop it yourself"
      assert running?(pid), "a release must never stop the leftover process"
    end

    def running?(pid) = !Leftovers.look_up(pid).nil?

    def let_finish(name, pid)
      switch("pause-#{name}", on: false)
      wait_until("process #{pid} finishes") { !running?(pid) }
    end

    def test_a_release_killed_while_archiving
      build = kill_release_during("archive")
      assert_refused start("0.2.8", "--no-upload"), build, "archiving v0.2.8"
      assert_refused start("0.2.8"), build, "archiving v0.2.8"
      assert_equal 1, count("archives"), "the archive was started again"

      let_finish("archive", build)
      second = start("0.2.8")
      assert second.finish, second.shown
      assert_equal 1, uploaded.size
      assert_empty Dir[File.join(release_folder, "running/#{build}-*")], "its old record should be gone"
    end

    def test_a_release_killed_while_uploading
      upload = kill_release_during("upload")
      # This couldn't contact Apple, even if it started.
      assert_refused start("0.2.8", "--no-upload"), upload, "uploading v0.2.8"
      assert_refused start("0.2.8"), upload, "uploading v0.2.8"
      assert_equal 1, count("upload-attempts")

      let_finish("upload", upload)
      assert run_command(TestFlight, version: "0.2.8"), shown
      assert_shown "the last upload did reach Apple"
      assert_equal 1, uploaded.size
      assert_equal 1, count("upload-attempts")
    end

    def test_a_release_killed_while_testing
      stub("mise", pause_script("tests"))
      tests = kill_release_during("tests")
      assert_refused start("0.2.8", "--no-upload"), tests, "running the tests"
      assert_equal 0, count("archives")
      let_finish("tests", tests)
    end

    def test_a_leftover_build_in_another_worktree
      other = File.join(@sandbox, "other")
      git("worktree", "add", "-q", "--force", other, "main")
      build = kill_release_during("archive")
      assert_refused start("0.2.8", "--no-upload", folder: other), build, "archiving v0.2.8"
      let_finish("archive", build)
    end

    # The real `heavy` also runs its command as a child process, using `nice`.
    def test_a_build_is_found_even_if_heavy_is_stopped_too
      stub("heavy", 'echo $$ > "$STUB_STATE/heavy"; nice -n 1 "$@"')
      build = kill_release_during("archive")
      heavy = File.read(File.join(@state, "heavy")).to_i
      refute_equal heavy, build
      Process.kill("KILL", heavy)
      wait_until("heavy stops") { !running?(heavy) }
      assert_refused start("0.2.8", "--no-upload"), build, "archiving v0.2.8"
      let_finish("archive", build)
    end

    # `heavy` can wait a long time for its turn, and outlive the release.
    def test_a_build_still_waiting_never_starts
      stub("heavy", <<~SH)
        case "$*" in *xcodebuild*) #{pause_script('heavy')} ;; esac
        nice -n 1 "$@"
      SH
      heavy = kill_release_during("heavy")
      let_finish("heavy", heavy)
      assert_equal 0, count("archives"), "it started after its release had ended"
      second = start("0.2.8", "--no-upload")
      assert second.finish, second.shown
    end

    def test_an_unrelated_xcodebuild_does_not_block_a_release
      program = File.join(@sandbox, "elsewhere/xcodebuild")
      FileUtils.mkdir_p(File.dirname(program))
      File.write(program, "#!/bin/bash\nwhile [ -e '#{program}' ]; do sleep 0.05; done\n")
      FileUtils.chmod(0o755, program)
      other = Process.spawn(program, "-scheme", "SnapSiphon", "archive")
      command, = Open3.capture2("/bin/ps", "-p", other.to_s, "-o", "command=")
      assert_includes command, "xcodebuild"
      release = start("0.2.8")
      assert release.finish, release.shown
      assert running?(other), "a release must never stop another xcodebuild"
    ensure
      FileUtils.rm_f(program)
      Process.wait(other) if other
    end
  end

  class LeftoversTest < ReleaseTest
    COMMANDS = {
      "testflight" => [TestFlight, { version: "1.0.0" }], "listing" => [UploadListing, {}],
      "store" => [PrepareStore, { version: "1.0.0" }], "submit" => [Submit, {}]
    }.freeze

    def setup
      super
      @processes = []
    end

    def teardown
      @processes.each do |pid|
        Process.kill("KILL", pid)
        Process.wait(pid)
      end
      super
    end

    def other_process = Process.spawn("/bin/sleep", "60").tap { |pid| @processes << pid }
    def leftovers = Leftovers.new(release_folder)
    def records = Dir[File.join(release_folder, "running/*.json")]

    def save_record(pid, started)
      write(".git/snapsiphon-release/running/#{pid}-a.json",
            JSON.generate("pid" => pid, "started" => started, "work" => "archiving v0.2.8"))
    end

    # Runs a small program the way builds are run. Returns whether it started.
    def starts?(pid: Process.pid, started: Leftovers.look_up(Process.pid).started)
      marker = File.join(@state, "started")
      FileUtils.rm_f(marker)
      _, @error, = Open3.capture3(RbConfig.ruby, Leftovers::STARTER, release_folder, pid.to_s, started, "a test",
                                  "/usr/bin/touch", marker)
      File.exist?(marker)
    end

    COMMANDS.each do |name, (type, arguments)|
      define_method("test_#{name}_stops_before_doing_anything_if_a_build_is_still_running") do
        pid = other_process
        save_record(pid, Leftovers.look_up(pid).started)
        refute run_command(type, answers: ["yes"], **arguments)
        assert_shown "still running: process #{pid} (archiving v0.2.8)"
        assert_empty calls
        assert_empty @apple.requests
      end
    end

    def test_a_reused_process_id_does_not_block_a_release
      pid = other_process
      save_record(pid, "Mon Jan  5 09:00:00 2026")
      assert run_command(TestFlight, version: "0.2.8"), "a reused process ID blocked the release: #{shown}"
      refute_path_exists File.join(release_folder, "running/#{pid}-a.json")
      assert Leftovers.look_up(pid), "a release must never stop another process"
    end

    def test_records_of_finished_processes_are_removed
      ended = Process.spawn("/usr/bin/true")
      Process.wait(ended)
      save_record(ended, "Mon Jan  5 09:00:00 2026")
      # This one has ended, but its parent hasn't collected it yet.
      uncollected = Process.spawn("/bin/sleep", "60")
      save_record(uncollected, Leftovers.look_up(uncollected).started)
      Process.kill("KILL", uncollected)
      wait_until("it ends") { Leftovers.look_up(uncollected).finished? }
      leftovers.check!
      assert_empty records
    ensure
      Process.wait(uncollected) if uncollected
    end

    # ---- Starting a program ----

    def test_the_program_keeps_the_recorded_id_and_start_time
      stub("program", 'cat "$1"/running/*.json; echo; echo $$; LC_ALL=C TZ=UTC /bin/ps -p $$ -o lstart=')
      command = leftovers.recorded("a test", "program", release_folder, "a private value", "two words")
      out, _, status = Open3.capture3(*command)
      assert status.success?
      record, pid, started = out.lines.map(&:strip)
      assert_equal({ "pid" => pid.to_i, "started" => started, "work" => "a test" }, JSON.parse(record))
      assert_includes calls, "program #{release_folder} a private value two words"
    end

    def test_a_program_only_starts_for_the_same_release
      assert starts?, @error
      refute starts?(started: "Mon Jan  5 09:00:00 2026"), "it started for a different process"
      assert_includes @error, "the release that asked for this has ended"
      ended = Process.spawn("/usr/bin/true")
      Process.wait(ended)
      refute starts?(pid: ended)
    end

    # macOS can free the lock just before an exiting process disappears.
    def test_a_release_that_is_exiting_has_ended
      { "S+" => false, "R" => false, "T" => false, "SE+" => true, "?E" => true, "Z" => true }.each do |state, ending|
        seen = Leftovers::Seen.new(state: state, started: "now")
        assert_equal ending, seen.ending?, "an exiting release counted as running (#{state})"
      end
      refute_predicate Leftovers::Seen.new(state: "SE", started: "now"), :finished?, "an exiting build hasn't finished"
    end

    # If the release ends in between, the next one must be able to find this process.
    def test_the_record_is_saved_before_checking_the_release
      saved = nil
      find = method(:records)
      starting = leftovers
      starting.define_singleton_method(:release_running?) do |*|
        saved = find.call.size
        false
      end
      assert_empty records
      assert_raises(Error) { starting.become("1", "now", "a test", ["/usr/bin/false"]) }
      assert_equal 1, saved, "the record must be saved first"
    end

    # ---- When it can't tell ----

    def test_start_times_do_not_depend_on_the_time_zone_or_language
      times = [%w[UTC C], %w[Asia/Tokyo en_CA.UTF-8], %w[America/Edmonton fr_CA.UTF-8]].map do |zone, language|
        ENV.update("TZ" => zone, "LC_ALL" => language)
        Leftovers.look_up(Process.pid).started
      end
      assert_equal 1, times.uniq.size, "the start time changed: #{times}"
    end

    def test_refuses_if_there_is_a_record_that_cannot_be_read
      ["", "{", "[]", '{"pid": "1"}'].each do |text|
        write(".git/snapsiphon-release/running/1-a.json", text)
        refute run_command(TestFlight, version: "0.2.8"), "should have been refused: #{text}"
        assert_shown "can't be read, so there's no way to tell whether a build is still running"
        assert_path_exists File.join(release_folder, "running/1-a.json")
      end
      assert_empty calls
    end

    def test_refuses_if_a_file_error_stops_it_reading_a_record
      file = File.join(release_folder, "running/1-a.json")
      {
        "no permission" => -> { write(".git/snapsiphon-release/running/1-a.json", "record text"); File.chmod(0, file) },
        "a folder" => -> { FileUtils.mkdir_p(file) },
        "removed after it was listed" => -> { File.symlink("#{file}.gone", file) }
      }.each do |problem, set_up|
        FileUtils.rm_rf(file)
        set_up.call
        assert_unreadable(file, problem)
        refute run_command(TestFlight, version: "0.2.8"), "should have been refused: #{problem}"
        refute_includes shown, "record text"
        assert File.symlink?(file) || File.exist?(file), "it must not remove the record: #{problem}"
      end
      assert_empty calls
    end

    def test_refuses_if_reading_a_record_fails_partway
      save_record(1, "Mon Jan  5 09:00:00 2026")
      [Errno::EIO, IOError].each do |type|
        File.stub(:read, ->(*) { raise type, "record text" }) do
          assert_unreadable(records.first, type.name)
        end
      end
      assert_equal 1, records.size
    end

    def assert_unreadable(file, problem)
      error = assert_raises(Error, "a file error needs the clear message: #{problem}") { leftovers.check! }
      assert_includes error.message, "#{file} can't be read, so there's no way to tell whether a build is still running"
      refute_includes error.message, "record text"
    end

    def test_refuses_if_the_records_folder_cannot_be_listed
      folder = File.join(release_folder, "running")
      save_record(1, "record text")
      without_permission(folder) do
        assert_unlistable(folder, "Errno::EACCES")
        refute run_command(TestFlight, version: "0.2.8"), "should have been refused"
        assert_shown "#{folder} can't be listed"
      end
      without_permission(release_folder) { assert_unlistable(folder, "Errno::EACCES") }
      assert_equal 1, records.size, "it must not remove the record"
      assert_empty calls
    end

    def test_refuses_if_the_records_folder_is_a_file
      folder = File.join(release_folder, "running")
      write(".git/snapsiphon-release/running", "record text")
      assert_unlistable(folder, "Errno::ENOTDIR")
      refute run_command(TestFlight, version: "0.2.8"), "should have been refused"
      assert_shown "#{folder} can't be listed"
      assert_equal "record text", File.read(folder)
      assert_empty calls
    end

    def test_a_missing_records_folder_means_there_are_no_records
      refute_path_exists File.join(release_folder, "running")
      leftovers.check!
      assert starts?, @error
      assert_equal 1, records.size, "the starter should have made the folder"
    end

    def test_only_finished_record_files_are_read
      names = %w[1-a.json.tmp .1-a.json notes.txt]
      names.each { |name| write(".git/snapsiphon-release/running/#{name}", "{") }
      leftovers.check!
      assert_equal names.sort, Dir.children(File.join(release_folder, "running")).sort
    end

    # Always restores the permissions, so the temporary folder can be deleted.
    def without_permission(folder)
      mode = File.stat(folder).mode & 0o777
      File.chmod(0, folder)
      yield
    ensure
      File.chmod(mode, folder) if mode
    end

    # Neither a release nor the starter may carry on.
    def assert_unlistable(folder, reason)
      error = assert_raises(Error, "a folder that can't be listed was treated as empty") { leftovers.check! }
      assert_includes error.message, "#{folder} can't be listed (#{reason})"
      assert_includes error.message, "Don't delete it"
      refute_includes error.message, "record text"
      refute starts?, "it started without saving its record"
      refute_includes @error, "record text"
    end

    def test_refuses_if_ps_fails
      [["", "ps: not allowed", false], ["", "", true], ["S", "", true]].each do |out, err, worked|
        result = [out, err, Struct.new(:success?).new(worked)]
        error = assert_raises(Error) { Open3.stub(:capture3, result) { Leftovers.look_up(1) } }
        assert_includes error.message, "couldn't check whether process 1 is running"
      end
    end
  end
end
