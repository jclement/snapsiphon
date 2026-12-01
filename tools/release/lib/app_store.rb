# frozen_string_literal: true

# SnapSiphon's record in App Store Connect, as plain data. Only the methods in
# the last section change anything, and the client's mode limits those further.
require "json"
require_relative "apple_api"

module Release
  class AppStore
    EDITABLE = %w[PREPARE_FOR_SUBMISSION DEVELOPER_REJECTED REJECTED METADATA_REJECTED INVALID_BINARY].freeze
    LIVE = %w[READY_FOR_DISTRIBUTION REPLACED_WITH_NEW_VERSION].freeze
    Version = Struct.new(:id, :number, :state, :release_type, :copyright, :build_id, keyword_init: true)
    Build = Struct.new(:id, :number, :version, :state, :encryption, :expired, :uploaded, keyword_init: true)
    Purchase = Struct.new(:name, :product, :state, keyword_init: true)

    def initialize(api, listing)
      @api = api
      @listing = listing
    end

    # ---- Reading ----

    def app
      @app ||= begin
        identifier = @listing.config["appIdentifier"]
        found = @api.get("/v1/apps", "filter[bundleId]" => identifier)["data"]
        found.find { |item| item.dig("attributes", "bundleId") == identifier } ||
          raise(Error, "App Store Connect has no app with the bundle ID #{identifier}")
      end
    end

    def app_id = app["id"]
    def name = app.dig("attributes", "name")
    def primary_locale = app.dig("attributes", "primaryLocale")

    def check_locale!
      return if primary_locale == @listing.locale

      raise Error, "the listing files are #{@listing.locale}, but the app's primary language is #{primary_locale}. " \
                   "Change \"locale\" in fastlane/release.json, and rename the metadata and screenshots folders to match"
    end

    # Newest first.
    def versions
      pages = @api.all("/v1/apps/#{app_id}/appStoreVersions",
                       "filter[platform]" => "IOS", "include" => "build", "limit" => 50)
      found = pages["data"].map do |item|
        Version.new(id: item["id"], number: item.dig("attributes", "versionString"),
                    state: item.dig("attributes", "appVersionState"), copyright: item.dig("attributes", "copyright"),
                    release_type: item.dig("attributes", "releaseType"),
                    build_id: item.dig("relationships", "build", "data", "id"))
      end
      found.sort_by { |version| Gem::Version.new(version.number) }.reverse
    end

    def editable_version = versions.find { |version| EDITABLE.include?(version.state) }

    def builds(version: nil, number: nil, limit: 10)
      query = { "filter[app]" => app_id, "include" => "preReleaseVersion", "sort" => "-uploadedDate", "limit" => limit }
      query["filter[preReleaseVersion.version]"] = version if version
      query["filter[version]"] = number if number
      page = @api.get("/v1/builds", query)
      names = Array(page["included"]).to_h { |item| [item["id"], item.dig("attributes", "version")] }
      page["data"].map do |item|
        details = item["attributes"]
        Build.new(id: item["id"], number: details["version"], state: details["processingState"],
                  version: names[item.dig("relationships", "preReleaseVersion", "data", "id")],
                  encryption: details["usesNonExemptEncryption"], expired: details["expired"],
                  uploaded: details["uploadedDate"])
      end
    end

    def build(version, number)
      builds(version: version, number: number).find { |build| build.version == version && build.number == number }
    end

    # Only for release:status to list. The app is free, so nothing uses these.
    def purchases
      @api.all("/v1/apps/#{app_id}/inAppPurchasesV2", "limit" => 50)["data"].map do |item|
        details = item["attributes"]
        Purchase.new(name: details["name"], product: details["productId"], state: details["state"])
      end
    end

    # What the upload would replace. Review details are left out on purpose,
    # because this is saved to disk.
    def listing_snapshot(version)
      info = app_info
      text = localization("/v1/appStoreVersions/#{version.id}/appStoreVersionLocalizations")
      about = localization("/v1/appInfos/#{info['id']}/appInfoLocalizations")
      age = @api.get("/v1/appInfos/#{info['id']}/ageRatingDeclaration")["data"]
      (about&.dig("attributes") || {}).merge(text&.dig("attributes") || {}).merge(
        "version" => version.number, "copyright" => version.copyright, "releaseType" => version.release_type,
        "primaryCategory" => info.dig("relationships", "primaryCategory", "data", "id"),
        "secondaryCategory" => info.dig("relationships", "secondaryCategory", "data", "id"),
        "ageRating" => age&.dig("attributes") || {}, "screenshots" => text ? screenshots(text["id"]) : []
      )
    end

    # Contains private details: never print it or save it.
    def review_detail(version)
      page = @api.get_if_present("/v1/appStoreVersions/#{version.id}/appStoreReviewDetail",
                                 "include" => "appStoreReviewAttachments")
      return nil unless page["data"]

      attachments = Array(page["included"]).count { |item| item["type"] == "appStoreReviewAttachments" }
      { id: page["data"]["id"], attributes: page["data"]["attributes"], attachments: attachments }
    end

    # ---- Review submissions ----

    def submissions(*states)
      @api.all("/v1/reviewSubmissions", "filter[app]" => app_id, "filter[platform]" => "IOS",
                                        "filter[state]" => states.join(","), "limit" => 50)["data"]
    end

    # The type and ID of everything in a submission, such as ["appStoreVersions", "123"].
    # This asks for every type, including purchases, so nothing unexpected is missed.
    def submission_items(id)
      relations = "appStoreVersion,inAppPurchaseVersion,appCustomProductPageVersion,appEvent," \
                  "appStoreVersionExperimentV2,subscriptionVersion,subscriptionGroupVersion"
      @api.all("/v1/reviewSubmissions/#{id}/items", "include" => relations, "limit" => 50)["data"]
          .reject { |item| item.dig("attributes", "state") == "REMOVED" }.map do |item|
        linked = (item["relationships"] || {}).values.filter_map { |relation| relation["data"] }.first
        linked ? [linked["type"], linked["id"]] : ["unknown", item["id"]]
      end
    end

    # ---- Changing things (limited by the client's mode) ----

    def update_age_rating(values)
      id = @api.get("/v1/appInfos/#{app_info['id']}/ageRatingDeclaration").dig("data", "id")
      @api.patch("/v1/ageRatingDeclarations/#{id}", { type: "ageRatingDeclarations", id: id, attributes: values })
    end

    def save_review_detail(version, current, attributes)
      if current
        @api.patch("/v1/appStoreReviewDetails/#{current[:id]}",
                   { type: "appStoreReviewDetails", id: current[:id], attributes: attributes })
      else
        @api.post("/v1/appStoreReviewDetails",
                  { type: "appStoreReviewDetails", attributes: attributes,
                    relationships: { appStoreVersion: { data: { type: "appStoreVersions", id: version.id } } } })
      end
    end

    def choose_build(version, build)
      @api.patch("/v1/appStoreVersions/#{version.id}/relationships/build", { type: "builds", id: build.id })
    end

    def create_submission
      @api.post("/v1/reviewSubmissions",
                { type: "reviewSubmissions", attributes: { platform: "IOS" },
                  relationships: { app: { data: { type: "apps", id: app_id } } } }).dig("data", "id")
    end

    # The only thing this can add is an app version, so never a purchase.
    def add_version(submission, id)
      @api.post("/v1/reviewSubmissionItems",
                { type: "reviewSubmissionItems", relationships: {
                  reviewSubmission: { data: { type: "reviewSubmissions", id: submission } },
                  appStoreVersion: { data: { type: "appStoreVersions", id: id } }
                } })
    end

    def submit(submission)
      @api.patch("/v1/reviewSubmissions/#{submission}",
                 { type: "reviewSubmissions", id: submission, attributes: { submitted: true } })
    end

    private

    # The app details being edited. Once an app is live, it has a second, live set.
    def app_info
      found = @api.all("/v1/apps/#{app_id}/appInfos", "include" => "primaryCategory,secondaryCategory", "limit" => 50)["data"]
      found.find { |info| EDITABLE.include?(info.dig("attributes", "state")) } || found.first ||
        raise(Error, "App Store Connect has no app information to edit")
    end

    def localization(path)
      @api.get(path, "filter[locale]" => @listing.locale)["data"]
          .find { |item| item.dig("attributes", "locale") == @listing.locale }
    end

    def screenshots(localization_id)
      @api.all("/v1/appStoreVersionLocalizations/#{localization_id}/appScreenshotSets", "limit" => 50)["data"].map do |set|
        images = @api.all("/v1/appScreenshotSets/#{set['id']}/appScreenshots", "limit" => 50)["data"]
        { "size" => set.dig("attributes", "screenshotDisplayType"), "images" => images.map do |image|
          details = image["attributes"]
          { "name" => details["fileName"], "checksum" => details["sourceFileChecksum"], "asset" => details["imageAsset"],
            "state" => details.dig("assetDeliveryState", "state") }
        end }
      end
    end
  end
end
