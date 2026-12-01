# frozen_string_literal: true

# Remembers which commit each build number came from. App Store Connect doesn't
# know, and only an exact match may be reused. The records are inside .git, so
# `rm -rf build` can't delete them and they can't be committed. They hold no secrets.
require "json"
require "securerandom"
require_relative "context"

module Release
  class Records
    # state: "new" (number chosen), "uploading" (Apple may or may not have it),
    # "uploaded", or "rejected" (Apple couldn't process it, so it can't be reused).
    # finished: the tag has been pushed.
    Record = Struct.new(:version, :build, :commit, :state, :finished, keyword_init: true) do
      def uploaded? = state == "uploaded"
      def usable_for?(other_commit) = commit == other_commit && state != "rejected"
    end

    def initialize(folder) = @folder = folder

    def load(version)
      file = file_for(version)
      return nil unless File.exist?(file)

      Record.new(**JSON.parse(File.read(file), symbolize_names: true))
    rescue JSON::ParserError, ArgumentError
      raise Error, "the build record #{file} can't be read. Check App Store Connect for this build, then delete the file"
    end

    # Written to a temporary file first, so a crash can't leave half a record.
    # Its name is unique, so two processes can't write to the same one.
    def save(record)
      FileUtils.mkdir_p(@folder)
      temporary = "#{file_for(record.version)}.#{SecureRandom.hex(8)}.tmp"
      File.write(temporary, JSON.pretty_generate(record.to_h))
      File.rename(temporary, file_for(record.version))
      record
    ensure
      FileUtils.rm_f(temporary) if temporary
    end

    # A release of this commit that uploaded, or may have, but was never finished.
    def unfinished(commit)
      versions = Dir[File.join(@folder, "*.json")].map { |file| File.basename(file, ".json") }
      versions.map { |version| load(version) }.find do |record|
        record.usable_for?(commit) && !record.finished && %w[uploading uploaded].include?(record.state)
      end
    end

    private

    def file_for(version) = File.join(@folder, "#{version}.json")
  end
end
