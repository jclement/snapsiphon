# frozen_string_literal: true

# Fills in the App Review notes template. The result contains the review storage
# key, so it stays inside a Secret and never goes to a file, a log or Fastlane.
require_relative "context"
require_relative "private_details"

module Release
  module ReviewNotes
    LIMIT_BYTES = 4000
    PLACEHOLDER = /<([A-Z][A-Z0-9_]*)>/

    module_function

    def template(root) = File.read(File.join(root, "fastlane/review-notes.txt"), encoding: "UTF-8").strip

    # Checks the template without needing any private details.
    def problems(root)
      used = template(root).scan(PLACEHOLDER).flatten.uniq
      known = PrivateDetails::STORAGE_FIELDS.map(&:upcase)
      (used - known).map { |name| "review-notes.txt has an unknown placeholder <#{name}>" } +
        (known - used).map { |name| "review-notes.txt doesn't use <#{name}>" }
    rescue Errno::ENOENT
      ["fastlane/review-notes.txt is missing"]
    end

    def fill(root, details)
      raise Error, problems(root).join("\n  ") unless problems(root).empty?

      # One pass, so a value that looks like a placeholder isn't replaced again.
      filled = template(root).gsub(PLACEHOLDER) { details.fetch(Regexp.last_match(1).downcase).reveal }
      raise Error, "the review notes still have a placeholder; check the 1Password item" if filled.match?(PLACEHOLDER)
      if filled.bytesize > LIMIT_BYTES
        raise Error, "the filled-in review notes are #{filled.bytesize} bytes; the limit is #{LIMIT_BYTES}"
      end

      Secret.new(filled)
    end

    # SnapSiphon has no login, so the storage key goes in the notes. Fastlane's
    # demo account fields would tell the reviewer to sign in to something.
    def attributes(root, details)
      { "contactFirstName" => details.fetch("first_name"), "contactLastName" => details.fetch("last_name"),
        "contactPhone" => details.fetch("phone_number"), "contactEmail" => details.fetch("email_address"),
        "notes" => fill(root, details) }.transform_values(&:reveal).merge("demoAccountRequired" => false)
    end
  end
end
