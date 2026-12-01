# frozen_string_literal: true

# Makes any real network request fail. The tests load this, and so does every
# release command they start in its own process.
require "net/http"

Net::HTTP.singleton_class.prepend(Module.new do
  def start(*) = raise("a test tried to use the network")
  def get_response(*) = raise("a test tried to use the network")
end)
