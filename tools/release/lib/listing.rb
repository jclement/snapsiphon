# frozen_string_literal: true

# The listing text in fastlane/metadata: checking it, and comparing it with what
# is in App Store Connect now.
#
# Fastlane skips missing and empty files instead of clearing the field. `changes`
# follows the same rule, so the summary matches what Fastlane sends. The required
# files can't be missing or empty anyway: `problems` stops the upload first.
require "json"
require_relative "context"

module Release
  class Listing
    Field = Struct.new(:file, :apple, :limit, :unit, :required, keyword_init: true)

    # File name (pinned Fastlane's option name) => App Store Connect attribute.
    # The limits are Apple's. Keywords are limited by bytes, not characters.
    VERSION_FIELDS = [
      Field.new(file: "description", apple: "description", limit: 4000, unit: :length, required: true),
      Field.new(file: "keywords", apple: "keywords", limit: 100, unit: :bytesize, required: true),
      Field.new(file: "promotional_text", apple: "promotionalText", limit: 170, unit: :length, required: true),
      Field.new(file: "support_url", apple: "supportUrl", limit: 255, unit: :length, required: true),
      Field.new(file: "marketing_url", apple: "marketingUrl", limit: 255, unit: :length, required: true),
      Field.new(file: "release_notes", apple: "whatsNew", limit: 4000, unit: :length, required: false)
    ].freeze
    APP_FIELDS = [
      Field.new(file: "subtitle", apple: "subtitle", limit: 30, unit: :length, required: true),
      Field.new(file: "privacy_url", apple: "privacyPolicyUrl", limit: 255, unit: :length, required: true)
    ].freeze
    SHARED_FILES = %w[copyright primary_category secondary_category].freeze
    # The app name is set only in App Store Connect, so an upload can't change it.
    NEVER = %w[name apple_tv_privacy_policy].freeze
    PLACEHOLDER = /<[A-Z][A-Z0-9_ ]+>|\bTODO\b|\bTBD\b|example\.invalid|lorem ipsum/i

    attr_reader :config

    def initialize(root)
      @root = root
      @config = JSON.parse(File.read(File.join(root, "fastlane/release.json")))
    rescue Errno::ENOENT, JSON::ParserError
      raise Error, "fastlane/release.json is missing or isn't valid JSON", cause: nil
    end

    def locale = config.fetch("locale")
    def metadata_path = File.join(@root, "fastlane/metadata")
    def screenshots_path = File.join(@root, "fastlane/screenshots")
    def text(file) = read(File.join(metadata_path, locale, "#{file}.txt"))
    def shared(file) = read(File.join(metadata_path, "#{file}.txt"))

    def age_rating
      JSON.parse(File.read(File.join(@root, "fastlane/age_rating.json")))
    rescue Errno::ENOENT, JSON::ParserError
      raise Error, "fastlane/age_rating.json is missing or isn't valid JSON", cause: nil
    end

    # ---- Checks that need only the files ----

    def problems
      (VERSION_FIELDS + APP_FIELDS).flat_map { |field| field_problems(field) } +
        SHARED_FILES.select { |file| shared(file).empty? }.map { |file| "#{file}.txt is missing or empty" } +
        unexpected_files + placeholder_files
    end

    # ---- Comparing with App Store Connect ----

    # [label, current value, new value] for each field the upload would change.
    def changes(current, first_version:)
      fields = VERSION_FIELDS + APP_FIELDS
      # Apple doesn't offer What's New for the first version.
      fields = fields.reject { |field| field.file == "release_notes" } if first_version
      wanted = fields.to_h { |field| [field.apple, text(field.file)] }
      wanted.merge!("copyright" => shared("copyright"), "primaryCategory" => shared("primary_category"),
                    "secondaryCategory" => shared("secondary_category"), "releaseType" => "MANUAL")
      changed = wanted.filter_map do |name, value|
        [name, current[name].to_s, value] unless value.empty? || current[name].to_s.strip == value
      end
      changed + age_rating.filter_map do |name, value|
        before = (current["ageRating"] || {})[name]
        ["ageRating.#{name}", before.inspect, value.inspect] unless before == value
      end
    end

    private

    def read(file) = File.exist?(file) ? File.read(file, encoding: "UTF-8").strip : ""

    def field_problems(field)
      value = text(field.file)
      return field.required ? ["#{locale}/#{field.file}.txt is missing or empty"] : [] if value.empty?

      size = value.public_send(field.unit)
      unit = field.unit == :bytesize ? "bytes" : "characters"
      size > field.limit ? ["#{locale}/#{field.file}.txt is #{size} #{unit}; the limit is #{field.limit}"] : []
    end

    # Fastlane would create a listing for any other language folder it finds, and
    # would send anything in review_information.
    def unexpected_files
      folders = Dir[File.join(metadata_path, "*/"), File.join(screenshots_path, "*/")].map { |path| File.basename(path) }
      extra = (folders.uniq - [locale]).map { |name| "unexpected folder #{name} in the listing files" }
      names = NEVER.select { |name| File.exist?(File.join(metadata_path, locale, "#{name}.txt")) }
      extra + names.map { |name| "remove #{locale}/#{name}.txt; it's set only in App Store Connect" }
    end

    def placeholder_files
      Dir[File.join(metadata_path, "**/*.txt")].select { |file| read(file).match?(PLACEHOLDER) }
                                               .map { |file| "#{file.delete_prefix("#{@root}/")} still has a placeholder" }
    end
  end
end
