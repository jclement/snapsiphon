# frozen_string_literal: true

# Lets only one release command at a time make changes. The lock is in git's
# shared folder, so it covers every worktree of this clone, but not another clone
# or another Mac. macOS releases it when the process ends, even after a crash, so
# there's never an old lock to clear.
require "fileutils"
require_relative "context"

module Release
  module Lock
    NAME = "release.lock"

    module_function

    # Holds the lock while the block runs. Raises at once if it's already taken.
    def hold(folder)
      FileUtils.mkdir_p(folder)
      path = File.join(folder, NAME)
      # Never delete this file. Someone could lock a new file while the old one is still locked.
      File.open(path, File::RDWR | File::CREAT, 0o600) do |file|
        # If this command is killed, xcodebuild can keep running. Its helpers can run
        # for hours, so it mustn't keep the lock. Leftovers finds it instead.
        file.close_on_exec = true
        unless file.flock(File::LOCK_EX | File::LOCK_NB)
          raise Error, "another release command is already running in this clone, maybe in another worktree. This one " \
                       "didn't start. Let the other one finish. Stopping it isn't enough, because a build or upload it " \
                       "started can keep running: wait for that too, or stop it yourself. Then try again. To find " \
                       "the other command, run: lsof '#{path}'"
        end
        yield
      end
    end
  end
end
