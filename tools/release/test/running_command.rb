# frozen_string_literal: true

# For tests that run the real release.rb in separate processes, from a copy in
# each test's repository.
require "pty"
require_relative "support"

module Release
  # A release command in its own process, at a pretend terminal.
  class RunningCommand
    LONGEST_WAIT = 30
    attr_reader :pid

    def initialize(folder, *arguments)
      @shown = +""
      @terminal, inside = PTY.open
      @pid = Process.spawn(RbConfig.ruby, "-r", File.join(__dir__, "no_network.rb"), "tools/release/release.rb", *arguments,
                           chdir: folder, in: inside, out: inside, err: inside, pgroup: true)
      inside.close
      @waiter = Process.detach(@pid)
      @reader = Thread.new { read_everything }
    end

    def type(answer) = @terminal.puts(answer)
    def running? = @waiter.alive?
    def shown = @shown.dup

    # Returns whether it worked.
    def finish
      raise "still running after #{LONGEST_WAIT} seconds:\n#{shown}" unless @waiter.join(LONGEST_WAIT)

      @reader.join(1)
      raise "it stopped because of a Ruby error:\n#{shown}" if shown.include?("✗ unexpected ")

      @waiter.value.success?
    end

    # Like a crash: only this process ends, with no chance to clean up.
    def kill
      Process.kill("KILL", @pid)
      @waiter.join(LONGEST_WAIT)
    end

    # Ends this process and anything it started.
    def clean_up
      Process.kill("KILL", -@pid)
    rescue Errno::ESRCH, Errno::EPERM
      nil # They had all finished.
    ensure
      @waiter.join(LONGEST_WAIT)
      @reader.kill
      @terminal.close
    end

    private

    def read_everything
      loop { @shown << @terminal.readpartial(4096).force_encoding("UTF-8") }
    rescue EOFError, Errno::EIO
      nil # How a terminal says that the program has finished.
    end
  end

  class ProcessTest < ReleaseTest
    def setup
      super
      @started = []
      copy_tools("release.rb")
      commit("tools")
    end

    def teardown
      @started.each(&:clean_up)
      super
    end

    def start(*arguments, folder: @root)
      RunningCommand.new(folder, "testflight", *arguments).tap { |command| @started << command }
    end
  end
end
