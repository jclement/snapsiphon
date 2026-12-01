# frozen_string_literal: true

# release:check: everything that can be checked without contacting Apple or
# 1Password. Runs every check, then shows every problem at once.
require "json"
require "net/http"
require_relative "listing"
require_relative "private_scan"
require_relative "repository"
require_relative "review_notes"
require_relative "screenshots"

module Release
  class Checks
    RUBY = "3.3.11"
    FASTLANE = "2.242.0"
    PROGRAMS = %w[git xcodebuild xcodegen plutil op bundle].freeze

    def initialize(ctx, listing, fetcher: method(:fetch))
      @ctx = ctx
      @listing = listing
      @fetcher = fetcher
    end

    # Check name => problems found. An empty list means it passed.
    def results
      @results ||= {
        "Git: clean, up-to-date main" => -> { Repository.new(@ctx).problems },
        "Tools and versions" => -> { tool_problems },
        "Listing text, limits and placeholders" => -> { @listing.problems },
        "Age rating file" => -> { age_rating_problems },
        "Review notes template" => -> { ReviewNotes.problems(@ctx.root) },
        "Screenshots" => -> { Screenshots.new(@ctx, @listing.locale).problems(sdk: sdk) },
        "Live privacy, support and marketing pages" => -> { page_problems },
        "iPhone only, and privacy manifest" => -> { project_problems },
        "No keys or private details" => -> { PrivateScan.new(@ctx).problems }
      }.transform_values { |check| guarded(check) }
    end

    def passed? = results.values.all?(&:empty?)

    def show
      results.each do |name, problems|
        @ctx.say "#{problems.empty? ? '✓ PASS' : '✗ FAIL'}  #{name}"
        problems.each { |problem| @ctx.say "          #{problem}" }
      end
      unless @listing.config["localeConfirmed"]
        @ctx.say "! NOTE  #{@listing.locale} hasn't been confirmed as the app's primary language. Check it with " \
                 "mise run release:status, then set localeConfirmed in fastlane/release.json. Uploads stop if it's wrong."
      end
      scan_notes.each { |note| @ctx.say "! NOTE  #{note}" }
      failed = results.values.count { |problems| !problems.empty? }
      @ctx.say
      @ctx.say failed.zero? ? "All #{results.size} checks passed." : "#{failed} of #{results.size} checks failed."
    end

    def require!
      show
      raise Error, "fix the failed checks above first" unless passed?
    end

    private

    # If the local file can't be read, the scan itself already failed.
    def scan_notes
      PrivateScan.new(@ctx).notes
    rescue Error
      []
    end

    # One broken check shouldn't hide the others.
    def guarded(check)
      check.call
    rescue Error => error
      [error.message]
    rescue StandardError => error
      ["this check couldn't run (#{error.class})"]
    end

    def sdk
      out, _, ok = @ctx.capture("xcrun", "--sdk", "iphoneos", "--show-sdk-version")
      ok ? out.strip : nil
    end

    def tool_problems
      found = PROGRAMS.reject { |program| @ctx.installed?(program) }.map { |program| "#{program} is not installed" }
      found << "this is Ruby #{RUBY_VERSION}, not #{RUBY}" unless RUBY_VERSION == RUBY
      lock = File.exist?(@ctx.path("Gemfile.lock")) ? File.read(@ctx.path("Gemfile.lock")) : ""
      found << "Gemfile.lock doesn't pin Fastlane #{FASTLANE}" unless lock.include?("    fastlane (#{FASTLANE})\n")
      _, _, installed = @ctx.capture("bundle", "check")
      found << "Fastlane isn't installed; run mise run release:deps" unless installed
      found << "Xcode has no iPhone SDK" if sdk.nil?
      found
    end

    def age_rating_problems
      bad = @listing.age_rating.reject { |_, value| [true, false, "NONE", "INFREQUENT", "FREQUENT"].include?(value) }
      bad.keys.map { |name| "age_rating.json: #{name} has an unknown value" }
    end

    def page_problems
      %w[privacy_url support_url marketing_url].filter_map do |file|
        url = @listing.text(file)
        next "#{file}.txt isn't a straybits.ca page" unless url.start_with?("https://www.straybits.ca/snapsiphon")

        status, body = @fetcher.call(url)
        next "#{url} returned #{status}" unless status == 200

        "#{url} doesn't mention SnapSiphon" unless body.include?("SnapSiphon")
      end
    end

    def fetch(url, redirects = 3)
      response = Net::HTTP.get_response(URI(url))
      if response.is_a?(Net::HTTPRedirection) && redirects.positive?
        return fetch(URI.join(url, response["location"]).to_s, redirects - 1)
      end

      [response.code.to_i, response.body.to_s.dup.force_encoding("UTF-8").scrub]
    rescue SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError => error
      ["no response (#{error.class})", ""]
    end

    def project_problems
      found = []
      project = File.read(@ctx.path("project.yml"))
      found << "project.yml doesn't limit the app to iPhone" unless project.match?(/^\s*TARGETED_DEVICE_FAMILY: "1"/)
      info = plist("SnapSiphon/Resources/Info.plist")
      found << "Info.plist still has iPad settings" if info.keys.any? { |key| key.end_with?("~ipad") }
      found + manifest_problems(plist("SnapSiphon/Resources/PrivacyInfo.xcprivacy"))
    end

    def manifest_problems(manifest)
      found = []
      found << "the privacy manifest says the app tracks people" unless manifest["NSPrivacyTracking"] == false
      unless manifest["NSPrivacyCollectedDataTypes"] == []
        found << "the privacy manifest lists collected data, but the App Privacy answer is Data Not Collected"
      end
      defaults = Array(manifest["NSPrivacyAccessedAPITypes"]).find do |entry|
        entry["NSPrivacyAccessedAPIType"] == "NSPrivacyAccessedAPICategoryUserDefaults"
      end
      unless defaults && defaults["NSPrivacyAccessedAPITypeReasons"] == ["CA92.1"]
        found << "the privacy manifest doesn't declare UserDefaults with reason CA92.1"
      end
      found
    end

    def plist(path)
      out, _, ok = @ctx.capture("plutil", "-convert", "json", "-o", "-", @ctx.path(path))
      raise Error, "#{path} is missing or can't be read" unless ok

      JSON.parse(out)
    end
  end
end
