# frozen_string_literal: true

# Checks the final App Store images, and whether the app has changed since they
# were taken. `mise run screenshots` saves a fingerprint of everything that can
# change how they look.
require "digest"
require "json"
require "date"
require_relative "context"

module Release
  class Screenshots
    # Apple requires the medium Dynamic Island size and takes the large one for
    # bigger iPhones. Together these two meet every rule on its page.
    SIZES = { "6.9" => [1320, 2868], "6.3" => [1206, 2622] }.freeze
    PER_SIZE = (1..10).freeze
    LOCK = "fastlane/screenshots.json"
    # A change to any of these can change an image. This sometimes asks for
    # screenshots that weren't needed, but won't miss ones that were.
    SOURCES = %w[SnapSiphon/UI SnapSiphon/App SnapSiphon/Resources/Assets.xcassets SnapSiphon/Models
                 SnapSiphon/Engine/BackupEngine.swift scripts/screenshots.sh tools/screenshots
                 fastlane/captions.json].freeze
    # https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications/
    DUO_REQUIRED_FROM = Date.new(2027, 4, 1)
    DUO_SDK = [27, 1].freeze

    def initialize(ctx, locale)
      @ctx = ctx
      @locale = locale
    end

    def files = Dir[@ctx.path("fastlane/screenshots", @locale, "*")].sort

    def problems(sdk: nil)
      size_problems + count_problems + stale_problems + duo_problems(sdk)
    end

    def fingerprint
      out, _, ok = @ctx.capture("git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", *SOURCES)
      raise Error, "couldn't list the files that affect the screenshots" unless ok

      paths = out.split("\0").uniq.sort.select { |path| File.file?(@ctx.path(path)) }
      Digest::SHA256.hexdigest(paths.map { |path| "#{path}\0#{Digest::SHA256.file(@ctx.path(path)).hexdigest}" }.join("\n"))
    end

    # Pass the fingerprint from before the capture. If it has changed since, the
    # images may be a mix of old and new screens, so nothing is saved.
    def save_lock(before)
      raise Error, "the app changed while the screenshots were being taken; run it again" unless before == fingerprint

      File.write(@ctx.path(LOCK), "#{JSON.pretty_generate('source' => before, 'images' => checksums)}\n")
    end

    # Width, height and whether there's transparency, from a PNG's header.
    def self.png_info(path)
      header = File.binread(path, 26)
      return nil unless header&.start_with?("\x89PNG\r\n\x1A\n".b) && header.bytesize == 26

      width, height, _depth, colour = header[16, 10].unpack("NNCC")
      { size: [width, height], alpha: [4, 6].include?(colour) || File.binread(path).include?("tRNS") }
    end

    private

    def checksums = files.to_h { |file| [File.basename(file), Digest::SHA256.file(file).hexdigest] }

    def size_problems
      files.flat_map do |file|
        name = File.basename(file)
        info = self.class.png_info(file)
        next ["screenshot #{name} isn't a PNG"] unless info

        expected = SIZES[name.split("-").first]
        found = []
        found << "screenshot #{name} is #{info[:size].join(' × ')}, which doesn't match its name" if info[:size] != expected
        found << "screenshot #{name} has transparency, which Apple doesn't allow" if info[:alpha]
        found
      end
    end

    def count_problems
      SIZES.keys.filter_map do |size|
        count = files.count { |file| File.basename(file).start_with?("#{size}-") }
        "there are #{count} #{size}-inch screenshots; there must be 1 to 10" unless PER_SIZE.cover?(count)
      end
    end

    def stale_problems
      lock = JSON.parse(File.read(@ctx.path(LOCK)))
      found = []
      found << "the app or captions changed after the screenshots were taken; run mise run screenshots" if lock["source"] != fingerprint
      found << "the screenshot files don't match #{LOCK}; run mise run screenshots" if lock["images"] != checksums
      found
    rescue Errno::ENOENT, JSON::ParserError
      ["#{LOCK} is missing or can't be read; run mise run screenshots"]
    end

    # Apple's API had no iPhone Duo image type when this was written, so when this
    # rule starts, those images may have to be added by hand.
    def duo_problems(sdk)
      return [] if sdk.nil? || @ctx.now.to_date < DUO_REQUIRED_FROM
      return [] if (sdk.split(".").map(&:to_i) <=> DUO_SDK).negative?

      ["Apple now requires iPhone Duo screenshots for apps built with iOS SDK #{sdk}; see RELEASING.md"]
    end
  end
end
