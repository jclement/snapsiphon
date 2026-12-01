# frozen_string_literal: true

# Uploads the listing text and screenshots through Fastlane. It always backs up
# what's in App Store Connect, shows the changes and asks first. If anything
# there changes after the summary was shown, it stops.
require "digest"
require "json"
require "net/http"
require_relative "listing"
require_relative "screenshots"

module Release
  class ListingUpload
    Plan = Struct.new(:version, :number, :current, :changes, :new_screenshots, :summary, keyword_init: true)
    # Apple's API still uses the old names for these two sizes.
    APPLE_SIZES = { "6.9" => "APP_IPHONE_67", "6.3" => "APP_IPHONE_61" }.freeze

    # `uploader` runs Fastlane's upload_to_app_store. `fetcher` downloads an image.
    def initialize(ctx, listing, store, uploader:, fetcher: method(:download))
      @ctx = ctx
      @listing = listing
      @store = store
      @uploader = uploader
      @fetcher = fetcher
    end

    # Without `number`, this uses the version already being edited. With it, that
    # version is created or renamed to match, as Fastlane would do.
    def plan(number: nil)
      @store.check_locale!
      versions = @store.versions
      version = versions.find { |item| AppStore::EDITABLE.include?(item.state) }
      check_state!(versions, version, number)
      base = version || versions.first || raise(Error, "App Store Connect has no version to start from")
      check_attachments!(base)

      first = versions.size + (version ? 0 : 1) == 1
      if !first && @listing.text("release_notes").empty?
        raise Error, "this isn't the first version, so #{@listing.locale}/release_notes.txt needs What's New text"
      end

      current = @store.listing_snapshot(base)
      changes = @listing.changes(current, first_version: first)
      Plan.new(version: version, number: number || version.number, current: current, changes: changes,
               new_screenshots: local_screenshots != remote_screenshots(current),
               summary: version_change(version, number))
    end

    # Saves what would be replaced, then shows what would change.
    def show(plan)
      @ctx.say "Backed up what's in App Store Connect now to #{backup(plan)}"
      @ctx.say
      @ctx.say "Changes to the App Store listing (#{@listing.locale}, version #{plan.number}):"
      @ctx.say "  #{plan.summary}" if plan.summary
      plan.changes.each do |name, before, after|
        @ctx.say "  #{name}"
        before.lines.each { |line| @ctx.say "    - #{line.chomp}" }
        after.lines.each { |line| @ctx.say "    + #{line.chomp}" }
      end
      show_screenshots(plan)
      @ctx.say "  No changes." unless anything?(plan)
    end

    def anything?(plan) = !plan.changes.empty? || plan.new_screenshots || !plan.summary.nil?

    def upload!(plan)
      return unless anything?(plan)

      now = plan(number: plan.number)
      unless same?(plan, now)
        raise Error, "App Store Connect changed after the summary was shown. Nothing was uploaded; run this again"
      end

      ratings = plan.changes.any? { |name, _, _| name.start_with?("ageRating.") }
      run_fastlane(plan)
      @store.update_age_rating(@listing.age_rating) if ratings
      @ctx.say "✓ listing uploaded"
      warn_about_differences(plan)
    end

    def fastlane_options(plan)
      {
        app_identifier: @listing.config["appIdentifier"], platform: "ios", app_version: plan.number,
        metadata_path: @listing.metadata_path, screenshots_path: @listing.screenshots_path,
        skip_binary_upload: true, skip_screenshots: !plan.new_screenshots, overwrite_screenshots: true,
        automatic_release: false, submit_for_review: false, reject_if_possible: false,
        run_precheck_before_submit: false,
        force: true, # Skips Fastlane's HTML preview: we've shown our own summary and asked.
        # Fastlane's upload fails if the version has no review details. This
        # creates them if needed, and sets only this flag. Real details never go through Fastlane.
        app_review_information: { demo_account_required: false }
      }
    end

    private

    # Apple can take a moment to update, so this only warns.
    def warn_about_differences(plan)
      now = plan(number: plan.number)
      names = now.changes.map(&:first)
      names << "screenshots" if now.new_screenshots
      return if names.empty?

      @ctx.say "! App Store Connect still shows different values for: #{names.join(', ')}. Check them there, " \
               "or run mise run release:listing again in a few minutes"
    end

    def check_state!(versions, version, number)
      busy = versions.find { |item| !(AppStore::EDITABLE + AppStore::LIVE).include?(item.state) }
      if busy
        raise Error, "version #{busy.number} is #{busy.state}. Finish that, or remove it from review in " \
                     "App Store Connect, before uploading"
      end
      return if version || number

      raise Error, "App Store Connect has no version to edit. Run mise run release:store to create one"
    end

    # Fastlane deletes attachments that weren't passed to it.
    def check_attachments!(version)
      return unless (@store.review_detail(version) || {})[:attachments].to_i.positive?

      raise Error, "the review details in App Store Connect have an attachment, and Fastlane would delete it. " \
                   "Download it, remove it there, run this again, then add it back"
    end

    def version_change(version, number)
      return nil if number.nil? || version&.number == number

      version ? "version #{version.number} becomes #{number}" : "a new version, #{number}, is created"
    end

    def same?(before, now)
      %i[version changes new_screenshots].all? { |part| before[part] == now[part] } &&
        remote_screenshots(before.current) == remote_screenshots(now.current)
    end

    def run_fastlane(plan)
      @uploader.call(fastlane_options(plan))
    rescue Error
      raise
    rescue StandardError => error
      # Fastlane also reads the review details, so don't repeat an error about them.
      about_review = error.message.match?(/review|contact|demo|notes|phone|email/i)
      reason = about_review ? "a problem with the review details (hidden because they're private)" : error.message
      raise Error, "Fastlane couldn't upload the listing: #{reason}", cause: nil
    end

    # ---- Screenshots and backups ----

    # Size => ordered [[file name, MD5]]. Fastlane and Apple both use MD5 here.
    def local_screenshots
      files = Screenshots.new(@ctx, @listing.locale).files
      files.group_by { |file| APPLE_SIZES.fetch(File.basename(file).split("-").first) }
           .transform_values { |group| group.map { |file| [File.basename(file), Digest::MD5.file(file).hexdigest] } }
    end

    def remote_screenshots(current)
      sets = current["screenshots"].reject { |set| set["images"].empty? }
      sets.to_h do |set|
        [set["size"], set["images"].map do |image|
          # An image that failed to process must be replaced, even if it's the same file.
          [image["name"], image["state"] == "COMPLETE" ? image["checksum"] : "#{image['state']}"]
        end]
      end
    end

    def show_screenshots(plan)
      return @ctx.say "  Screenshots: no changes" unless plan.new_screenshots

      count = ->(sets) { sets.map { |size, images| "#{images.size} #{size}" }.join(", ") }
      before = count.call(remote_screenshots(plan.current))
      @ctx.say "  Screenshots: every #{@listing.locale} image is replaced"
      @ctx.say "    - #{before.empty? ? 'none' : before}"
      @ctx.say "    + #{count.call(local_screenshots)}"
    end

    # The folder is ignored by git. Review details are never saved here.
    def backup(plan)
      folder = @ctx.path("build/release/backups", @ctx.now.utc.strftime("%Y%m%d-%H%M%S"))
      FileUtils.mkdir_p(folder)
      File.write(File.join(folder, "listing.json"), JSON.pretty_generate(plan.current))
      save_images(plan, folder) if plan.new_screenshots
      folder
    end

    def save_images(plan, folder)
      plan.current["screenshots"].each do |set|
        set["images"].each_with_index do |image, index|
          next unless (asset = image["asset"]) && asset["templateUrl"]

          url = asset["templateUrl"].sub("{w}", asset["width"].to_s).sub("{h}", asset["height"].to_s).sub("{f}", "png")
          name = format("%<size>s-%<number>02d.png", size: set["size"], number: index + 1)
          File.binwrite(File.join(folder, name), @fetcher.call(url))
        end
      end
    end

    def download(url)
      response = Net::HTTP.get_response(URI(url))
      return response.body if response.is_a?(Net::HTTPSuccess)

      raise Error, "couldn't back up the current screenshots, so nothing was changed"
    rescue SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError
      raise Error, "couldn't back up the current screenshots, so nothing was changed", cause: nil
    end
  end
end
