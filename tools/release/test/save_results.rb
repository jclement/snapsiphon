# frozen_string_literal: true

# Saves each test's result as JSON, so guards.rb can tell exactly which check
# failed and why. It loads this into the tests with `ruby -r`.
require "json"
require "minitest"

module Minitest
  class SaveResults < AbstractReporter
    FILE = ENV.fetch("SAVE_RESULTS_TO")

    def initialize
      super
      @results = []
    end

    def record(result)
      failures = result.failures.map { |failure| { "kind" => failure.result_label, "message" => failure.message } }
      @results << { "name" => result.name, "failures" => failures }
    end

    def report = File.write(FILE, JSON.generate(@results))
  end

  def self.plugin_save_results_init(_options) = reporter << SaveResults.new
  extensions << "save_results"
end
