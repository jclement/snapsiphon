# frozen_string_literal: true

# Reads the two 1Password items, only when a command needs them. Their contents
# stay in memory. The one exception is the Apple key file that xcodebuild needs:
# it's private, temporary, and deleted even if the upload fails. No error here
# may repeat anything that came out of an item.
require "json"
require "date"
require "tmpdir"
require_relative "context"

module Release
  module PrivateDetails
    # The Straybits team key is shared with Hereish. The account is explicit because
    # the shell's OP_ACCOUNT can point at a different one. These names aren't secrets.
    ACCOUNT = "adipose.1password.com"
    KEY_REFERENCE = "op://Private/SnapSiphon ASC API Key/notesPlain"
    REVIEW_REFERENCE = "op://Private/SnapSiphon App Review/notesPlain"

    KEY_FIELDS = %w[key_id issuer_id key].freeze
    CONTACT_FIELDS = %w[first_name last_name phone_number email_address].freeze
    STORAGE_FIELDS = %w[endpoint_host region bucket path_style folder access_key_id
                        secret_access_key available_until spare_folder_1 spare_folder_2].freeze

    module_function

    def apple_key(ctx)
      item = read(ctx, KEY_REFERENCE, KEY_FIELDS)
      { key_id: item["key_id"].strip, issuer_id: item["issuer_id"].strip, pem: Secret.new(clean_pem(item["key"])) }
    end

    # Field name => Secret. Checks what can be checked before anything is uploaded.
    def review(ctx)
      item = read(ctx, REVIEW_REFERENCE, CONTACT_FIELDS + STORAGE_FIELDS)
      unless %w[on off].include?(item["path_style"])
        raise Error, "#{REVIEW_REFERENCE}: path_style must be on or off"
      end

      item["phone_number"] = clean_phone(item["phone_number"])
      check_email(item["email_address"].strip)
      check_folders(item.values_at("folder", "spare_folder_1", "spare_folder_2").map(&:strip))
      check_date(item["available_until"], ctx.now.to_date)
      item.slice(*CONTACT_FIELDS, *STORAGE_FIELDS).transform_values { |value| Secret.new(value.strip) }
    end

    # Pasting into 1Password can add invisible characters to the key, so keep
    # only its base64 text and wrap it again.
    def clean_pem(key)
      body = key.gsub(/-----(BEGIN|END) PRIVATE KEY-----/, "").gsub(%r{[^A-Za-z0-9+/=]}, "")
      "-----BEGIN PRIVATE KEY-----\n#{body.scan(/.{1,64}/).join("\n")}\n-----END PRIVATE KEY-----\n"
    end

    # Yields the xcodebuild arguments for signing and uploading with the key.
    def with_key_file(key)
      Dir.mktmpdir("snapsiphon-asc") do |folder|
        file = File.join(folder, "AuthKey.p8")
        File.write(file, key[:pem].reveal, perm: 0o600)
        yield ["-authenticationKeyPath", file, "-authenticationKeyID", key[:key_id],
               "-authenticationKeyIssuerID", key[:issuer_id]]
      end
    end

    # Returns the number exactly as it was checked, and that's what Apple gets.
    # Checked here so a bad number can't stop a release after the build uploads.
    def clean_phone(text)
      number = text.gsub(/[[:space:].()\[\]-]/, "")
      return number if number.match?(/\A\+\d{8,15}\z/)

      raise Error, "#{REVIEW_REFERENCE}: phone_number must be + and the country code, then the number (8 to 15 digits in all)"
    end

    def check_email(text)
      return if text.match?(/\A[^\s@<>,;]+@(?:[A-Za-z0-9-]+\.)+[A-Za-z]{2,}\z/)

      raise Error, "#{REVIEW_REFERENCE}: email_address must be one email address, with nothing else"
    end

    # All reviewers share one storage key, so nobody should be able to guess a
    # folder's name.
    def check_folders(names)
      return if names.uniq.size == 3 && names.all? { |name| name.match?(/\A[A-Za-z0-9_-]{16,}\z/) }

      raise Error, "#{REVIEW_REFERENCE}: the three folder names must be different, random and at least 16 characters " \
                   "(letters, numbers, - and _)"
    end

    def check_date(text, today)
      date = Date.iso8601(text)
      return if date >= today + 14

      raise Error, "#{REVIEW_REFERENCE}: available_until must be at least 14 days away, to leave time for review"
    rescue Date::Error
      raise Error, "#{REVIEW_REFERENCE}: available_until must be a date like 2027-01-31", cause: nil
    end

    def read(ctx, reference, fields)
      raise Error, "1Password CLI (op) is not installed. See RELEASING.md" unless ctx.installed?("op")

      # Captured, so it never reaches the screen. Not `op run`, which would put
      # the secrets in the environment of every program started afterwards.
      out, error, ok = ctx.capture("op", "read", "--account", ACCOUNT, reference)
      raise Error, "couldn't read #{reference} from 1Password: #{error.strip}" unless ok

      item = parse(out, reference)
      missing = fields.reject { |field| item[field].is_a?(String) && !item[field].strip.empty? }
      raise Error, "#{reference} is missing: #{missing.join(', ')}" unless missing.empty?

      item
    end

    def parse(text, reference)
      item = JSON.parse(text)
      raise Error, "#{reference} must be a JSON object" unless item.is_a?(Hash)

      item
    rescue JSON::ParserError
      # JSON's own message quotes the text it couldn't read, so drop it.
      raise Error, "#{reference} is not valid JSON", cause: nil
    end
    private_class_method :read, :parse, :check_date, :check_folders, :clean_phone, :check_email
  end
end
