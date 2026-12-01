# frozen_string_literal: true

# Finds builds, uploads and test runs that outlived the release that started
# them. The lock can't: macOS frees it when the release ends, and programs the
# release starts don't keep it. Nothing here ever stops a process.
#
# Each of those programs is started by start_recorded.rb, which:
#   1. saves its own process ID and start time
#   2. checks that the release is still running
#   3. becomes the program, which keeps the same process ID and start time
#
# This covers a release that's killed or crashes. The next release looks for
# records only once it has the lock. It either finds the record from step 1, or
# looked before that record was saved, and then step 2 fails. Step 2 also stops
# anything that was still waiting in `heavy` when its release ended. This runs
# inside `heavy`, so the record is for the program, not for `heavy`.
#
# There's still a rare gap, because step 2 checks that the release is running,
# not that it still has the lock. If `heavy` fails but a delayed starter
# survives, the release can free the lock just before it ends. If another
# release looks for records before the starter saves its own, and the starter
# then does step 2 before the first release ends, the program starts anyway.
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "securerandom"
require_relative "context"

module Release
  class Leftovers
    STARTER = File.expand_path("../start_recorded.rb", __dir__)
    # What macOS says about a process. A process ID can be reused, so the start
    # time is compared too. `ps` only gives it in whole seconds. That handles
    # normal reuse, but two processes with the same ID and second look the same.
    Seen = Struct.new(:state, :started, keyword_init: true) do
      def finished? = state.start_with?("Z")
      # E means it's exiting, so it may already have let go of the lock.
      def ending? = state.match?(/[ZE]/)
    end

    # Returns nil if there's no such process. `ps` uses the local language and
    # time zone, which can change between releases, so both are fixed here.
    def self.look_up(pid)
      out, err, status = Open3.capture3({ "LC_ALL" => "C", "TZ" => "UTC" },
                                        "/bin/ps", "-p", pid.to_s, "-o", "stat=", "-o", "lstart=")
      state, started = out.strip.split(/\s+/, 2)
      return Seen.new(state: state, started: started) if status.success? && started
      return nil if !status.success? && (out + err).strip.empty?

      raise Error, "couldn't check whether process #{pid} is running, so nothing was started"
    end

    def initialize(release_folder) = @folder = File.join(release_folder, "running")

    # Call this only while holding the lock.
    def check!
      running = []
      record_files.each do |file|
        record = read(file)
        running?(record) ? running << record : FileUtils.rm_f(file)
      end
      return if running.empty?

      found = running.map { |record| "process #{record['pid']} (#{record['work']})" }.join(", ")
      raise Error, "something an earlier release in this clone started is still running: #{found}. It may have been " \
                   "started from another worktree. This command didn't start. Wait for that process to finish, or " \
                   "stop it yourself, then try again. To see it, run: ps -p #{running.map { |record| record['pid'] }.join(',')}"
    end

    # The command that starts this program and records it. `work` is shown to
    # people and saved. The program's arguments aren't saved: they can be private.
    def recorded(work, *command)
      [RbConfig.ruby, STARTER, File.dirname(@folder), Process.pid.to_s, own_start, work, *command]
    end

    # Only start_recorded.rb calls this. The order matters: see the top of this file.
    def become(release_pid, release_started, work, command)
      save("pid" => Process.pid, "started" => own_start, "work" => work)
      unless release_running?(release_pid, release_started)
        raise Error, "the release that asked for this has ended, so it wasn't started: #{work}"
      end

      exec([command.first, command.first], *command.drop(1))
    end

    private

    def own_start = self.class.look_up(Process.pid).started

    def running?(record)
      seen = self.class.look_up(record["pid"])
      !seen.nil? && !seen.finished? && seen.started == record["started"]
    end

    def release_running?(pid, started)
      seen = self.class.look_up(pid)
      !seen.nil? && !seen.ending? && seen.started == started
    end

    # Renamed into place, so a crash can't leave half a record.
    def save(record)
      FileUtils.mkdir_p(@folder)
      file = File.join(@folder, "#{record['pid']}-#{SecureRandom.hex(8)}.json")
      File.write("#{file}.tmp", JSON.generate(record))
      File.rename("#{file}.tmp", file)
    end

    # Dir[] returns nothing if it can't list the folder, which would hide any
    # builds still running. Dir.children raises an error instead. Only a missing
    # folder means there are no records.
    def record_files
      names = Dir.children(@folder).select { |name| File.fnmatch?("*.json", name) }
      names.sort.map { |name| File.join(@folder, name) }
    rescue Errno::ENOENT
      []
    rescue SystemCallError, IOError => error
      raise Error, "#{@folder} can't be listed (#{error.class}), so there's no way to tell whether a build is still " \
                   "running. This command didn't start. Check that it's a folder, and that you have permission to " \
                   "open it and the folders above it. Don't delete it, because its records may be for builds that " \
                   "are still running. Then try again"
    end

    def read(file)
      record = JSON.parse(File.read(file))
      return record if record.is_a?(Hash) && record["pid"].is_a?(Integer) && record["started"].is_a?(String)

      raise JSON::ParserError
    rescue JSON::ParserError, SystemCallError, IOError
      # This includes a record that was removed after it was listed. Trying again is safe.
      raise Error, "#{file} can't be read, so there's no way to tell whether a build is still running. Look for " \
                   "xcodebuild in Activity Monitor. Once it's not running, delete that file if it's still there, and try again"
    end
  end
end
