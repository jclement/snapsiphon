# frozen_string_literal: true

# Records this process, then becomes the given program. Only Leftovers#recorded
# uses it. See lib/leftovers.rb.
require_relative "lib/leftovers"

folder, release_pid, release_started, work, *command = ARGV
begin
  Release::Leftovers.new(folder).become(release_pid, release_started, work, command)
rescue Release::Error, SystemCallError => error
  abort error.message
end
