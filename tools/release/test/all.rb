# frozen_string_literal: true

# Runs every release test: mise run release:test
Dir[File.join(__dir__, "*_test.rb")].sort.each { |file| require file }
