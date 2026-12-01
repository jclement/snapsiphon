# frozen_string_literal: true

require_relative "context"

module Release
  # Runs a command and returns whether it worked. Only our own messages are
  # printed. Any other error could contain private details, so it's reduced to
  # its type and where it happened.
  def self.guard(ctx)
    yield
    true
  rescue Error => error
    ctx.say "✗ #{error.message}"
    false
  rescue Interrupt
    ctx.say "\n✗ stopped. Run the same command again to carry on"
    false
  rescue StandardError => error
    place = error.backtrace_locations&.first
    ctx.say "✗ unexpected #{error.class} at #{place ? "#{File.basename(place.path)}:#{place.lineno}" : 'an unknown place'}"
    false
  end
end
