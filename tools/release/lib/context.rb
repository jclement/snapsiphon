# frozen_string_literal: true

# What every release command shares: where the repository is, how to talk to the
# person running it, and how to run other programs. Tests pass in their own.
require "fileutils"
require "open3"

module Release
  # A problem the person can act on. Its message is always printed, so it must
  # never include a secret or anything read from 1Password.
  class Error < StandardError; end

  # Holds a secret without letting `inspect`, string interpolation or an error
  # message reveal it. Call `reveal` only where the value is really used.
  class Secret
    def initialize(value) = @value = value.to_s.dup.freeze
    def reveal = @value
    def to_s = "[hidden]"
    def inspect = "[hidden]"
  end

  class Context
    attr_reader :root, :input, :output

    def initialize(root:, input: $stdin, output: $stdout, clock: -> { Time.now }, sleeper: ->(seconds) { sleep(seconds) })
      @root = root
      @input = input
      @output = output
      @clock = clock
      @sleeper = sleeper
    end

    def now = @clock.call
    def pause(seconds) = @sleeper.call(seconds)
    def path(*parts) = File.join(root, *parts)

    def say(message = "")
      output.puts(message)
      output.flush
    end

    # ---- Asking the person ----

    def terminal? = input.tty? && output.tty?

    # There is deliberately no option or environment variable that answers for them.
    def require_terminal!(reason)
      raise Error, "#{reason} needs a person at a terminal" unless terminal?
    end

    def ask(prompt)
      output.print(prompt)
      output.flush
      answer = input.gets
      raise Error, "no answer given" if answer.nil?

      answer.strip
    end

    def confirm!(question)
      require_terminal!("Confirming this")
      raise Error, "stopped; nothing more was changed" unless ask("#{question} Type yes to continue: ") == "yes"
    end

    # ---- Running programs ----

    # Returns [standard output, standard error, succeeded].
    def capture(*command)
      out, err, status = Open3.capture3(*command, chdir: root)
      [out, err, status.success?]
    rescue Errno::ENOENT
      ["", "#{command.first} is not installed", false]
    end

    # Runs a program with its output shown. Returns whether it succeeded.
    def run(*command)
      system(*command, chdir: root, out: output_target, err: output_target) == true
    end

    def installed?(program)
      ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).any? { |folder| File.executable?(File.join(folder, program)) }
    end

    # Saves a program's output to a log, replacing the given private values.
    def run_logged(log, *command, hide: [])
      FileUtils.mkdir_p(File.dirname(log))
      File.open(log, "w", 0o600) do |file|
        Open3.popen2e(*command, chdir: root) do |stdin, lines, process|
          stdin.close
          lines.each_line { |line| file.write(hide.reduce(line) { |text, value| text.gsub(value, "[hidden]") }) }
          process.value.success?
        end
      end
    rescue Errno::ENOENT
      false
    end

    # Puts the machine's CPU limiter in front of long jobs where it is installed.
    def heavy(*command) = installed?("heavy") ? ["heavy", *command] : command

    private

    def output_target = output.respond_to?(:fileno) && output.fileno ? output : :out
  end
end
