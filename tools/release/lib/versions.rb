# frozen_string_literal: true

# The version rules, unchanged from the original release script.
require_relative "context"

module Release
  module Versions
    FORMAT = /\A\d+\.\d+\.\d+\z/

    module_function

    def parts(version) = version.split(".").map(&:to_i)
    def newer?(version, than) = (parts(version) <=> parts(than)).positive?

    # A patch release goes up by two (0.2.1 offers 0.2.3). Minor and major
    # releases reset the numbers after them.
    def choices(latest)
      major, minor, patch = parts(latest)
      { patch: "#{major}.#{minor}.#{patch + 2}", minor: "#{major}.#{minor + 1}.0", major: "#{major + 1}.0.0" }
    end

    def validate!(version, latest)
      raise Error, "'#{version}' is not X.Y.Z semver" unless version.match?(FORMAT)
      return if newer?(version, latest)

      raise Error, "#{version} must be greater than the last tag (v#{latest})"
    end

    def choose(ctx, latest)
      offered = choices(latest)
      ctx.say
      ctx.say "Latest release: v#{latest}"
      ctx.say "Choose the next release:"
      ctx.say "  1) #{offered[:patch]}  (patch, default)"
      ctx.say "  2) #{offered[:minor].delete_suffix('.0')}  (minor; tag v#{offered[:minor]})"
      ctx.say "  3) #{offered[:major].delete_suffix('.0')}  (major; tag v#{offered[:major]})"
      unless ctx.input.tty?
        raise Error, "interactive version selection requires a terminal; pass X.Y.Z explicitly"
      end

      case ctx.ask("Selection [1]: ")
      when "", "1", "patch" then offered[:patch]
      when "2", "minor" then offered[:minor]
      when "3", "major" then offered[:major]
      else raise Error, "choose 1, 2, or 3"
      end
    end
  end
end
