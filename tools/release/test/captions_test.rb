# frozen_string_literal: true

# Runs the real caption tool in a temporary folder.
require_relative "support"

module Release
  class CaptionsTest < ReleaseTest
    def setup
      super
      ENV["PATH"] = @saved_env["PATH"]
      write("tools/screenshots/compose.swift", File.read(File.join(REPOSITORY, "tools/screenshots/compose.swift")))
      write("fastlane/captions.json", JSON.generate([captions.first]))
      FileUtils.rm(Dir[File.join(@root, "fastlane/screenshots/en-CA/*")])
      @file = captions.first["file"]
      # The finished images are the right size to stand in for raw screens.
      %w[6.9 6.3].each do |size|
        FileUtils.mkdir_p(File.join(@root, "build/store-raw", size))
        FileUtils.cp(File.join(REPOSITORY, "fastlane/screenshots/en-CA/#{size}-#{@file}.png"),
                     File.join(@root, "build/store-raw", size, "#{@file}.png"))
      end
    end

    def captions = JSON.parse(File.read(File.join(REPOSITORY, "fastlane/captions.json")))

    def compose(mode)
      out, status = Open3.capture2e("xcrun", "swift", "tools/screenshots/compose.swift", mode, chdir: @root)
      [out, status.success?]
    end

    def test_makes_images_and_stops_without_changes_if_a_caption_does_not_fit
      out, worked = compose("store")
      assert worked, out
      finished = Dir[File.join(@root, "fastlane/screenshots/en-CA/*.png")]
      assert_equal 2, finished.size
      assert(finished.none? { |file| Screenshots.png_info(file)[:alpha] })
      before = finished.to_h { |file| [file, Digest::MD5.file(file).hexdigest] }

      out, worked = compose("web")
      assert worked, out
      image = JSON.parse(File.read(File.join(@root, "build/web-screenshots/images.json"))).first
      assert_equal ["#{@file}.jpg", 660, 1434], image.values_at("file", "width", "height")
      assert_includes image["alt"], captions.first["alt"]

      { "detail" => "This caption is far too long to fit on one line of any screenshot",
        "title" => %w[One Two Three] }.each do |part, value|
        write("fastlane/captions.json", JSON.generate([captions.first.merge(part => value)]))
        out, worked = compose("store")
        refute worked
        assert_match(/too wide|one or two title lines/, out)
        assert_equal before, (before.keys.to_h { |file| [file, Digest::MD5.file(file).hexdigest] })
      end
    end

    # A reminder of the claims that must never be made. A person still reads them all.
    def test_captions_avoid_claims_the_app_cannot_keep
      text = captions.map { |shot| [shot["title"], shot["detail"], shot["alt"]] }.flatten.join(" ")
      refute_match(/guarantee|always|automatic|background|verif|prove|restore (?:on|to) (?:your |the )?(?:iphone|phone)/i, text)
      names = Dir[File.join(REPOSITORY, "fastlane/screenshots/en-CA/*.png")].map { |file| File.basename(file, ".png") }
      assert_equal(%w[6.3 6.9].product(captions.map { |shot| shot["file"] }).map { |parts| parts.join("-") }.sort, names.sort)
    end
  end
end
