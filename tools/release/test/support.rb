# frozen_string_literal: true

# Shared test tools. Each test gets its own git repository and origin, stand-ins
# for the outside programs, and a fake App Store Connect. Nothing real is contacted.
require "minitest/autorun"
require "minitest/mock"
require "stringio"
require "tmpdir"
require "time"
require_relative "no_network"
require_relative "../lib/commands"
require_relative "../lib/guard"
require_relative "../release"

module Release
  REPOSITORY = File.expand_path("../../..", __dir__)

  # Answers questions in order. `tty` says whether it's a terminal.
  class FakeInput
    attr_reader :answers

    def initialize(answers, tty: true)
      @answers = answers.dup
      @tty = tty
    end

    def tty? = @tty
    def gets = @answers.shift&.then { |answer| "#{answer.respond_to?(:call) ? answer.call : answer}\n" }
  end

  class FakeOutput < StringIO
    def initialize(tty: true)
      super()
      @tty = tty
    end

    def tty? = @tty
  end

  # Made-up private values. They're built here so that the private details scan
  # doesn't find any in this file.
  module Fake
    NUMBER = ["+1", "555", "010", "4477"].join
    EMAIL = ["zq.reviewer", "fake.test"].join("@")
    APPLE_KEY = OpenSSL::PKey::EC.generate("prime256v1").private_to_pem
    KEY_ITEM = { "key_id" => "ZQKEYID777", "issuer_id" => "zq-issuer-5555", "key" => APPLE_KEY }.freeze
    REVIEW_ITEM = {
      "first_name" => "Zqfirst", "last_name" => "Zqlast", "phone_number" => NUMBER, "email_address" => EMAIL,
      "endpoint_host" => "zq-host.fake.test", "region" => "zq-region-1", "bucket" => "zqbucket", "path_style" => "on",
      "folder" => "zqfolderAAAAAAAAAAAA", "access_key_id" => "ZQACCESSKEYID01",
      "secret_access_key" => "zqSecretAccessKeyValue", "available_until" => "2027-06-30",
      "spare_folder_1" => "zqfolderBBBBBBBBBBBB", "spare_folder_2" => "zqfolderCCCCCCCCCCCC"
    }.freeze
    # path_style, region and similar values aren't private enough to search for.
    SECRETS = (REVIEW_ITEM.values_at("first_name", "last_name", "phone_number", "email_address", "folder", "access_key_id",
                                     "secret_access_key", "spare_folder_1", "spare_folder_2") +
               [APPLE_KEY.lines[1].strip]).freeze
  end

  # App Store Connect in memory, behind the real client's checks.
  class FakeApple
    Response = Struct.new(:code, :body)
    attr_reader :requests, :versions, :builds, :review, :drafts, :info, :text, :age, :purchases, :screenshots
    attr_accessor :locale, :fail_on, :review_attachments, :busy, :on_request

    def initialize(listing)
      @locale = "en-US"
      @requests = []
      @versions = [{ id: "v1", number: "1.0", state: "PREPARE_FOR_SUBMISSION", release: "AFTER_APPROVAL", build: nil }]
      @builds = []
      @review = nil
      @review_attachments = 0
      @busy = []
      @drafts = {}
      @screenshots = {}
      @info = { "subtitle" => "Old subtitle", "privacyPolicyUrl" => nil, "locale" => "en-US" }
      @text = { "description" => "Old description", "locale" => "en-US" }
      @age = listing.age_rating.merge("lootBox" => true)
      # Left over from when the app had a purchase. Nothing may submit or change it.
      @purchases = [{ name: "Old Purchase", productId: "ca.straybits.snapsiphon.old", state: "READY_TO_SUBMIT" }]
    end

    def api(mode)
      apple = self
      Class.new(AppleAPI) do
        define_method(:send_request) { |method, target, body| apple.answer(method, target, body) }
      end.new({ key_id: "K", issuer_id: "I", pem: Secret.new(Fake::APPLE_KEY) }, mode: mode, sleeper: ->(_) {})
    end

    def changes = requests.reject { |method, _, _| method == "GET" }
    def review=(attributes)
      @review = attributes
    end

    def answer(method, target, body)
      path, query = target.split("?")
      query = URI.decode_www_form(query.to_s).to_h
      body = JSON.parse(JSON.generate(body)) if body
      requests << [method, path, body]
      on_request&.call(method, path)
      if fail_on && fail_on[0] == method && fail_on[1].match?(path)
        # Like the real API, repeats the submitted values in its longer message.
        error = { code: "FAKE.ERROR", detail: "bad value: #{JSON.generate(body)}", source: { pointer: "/data/attributes/notes" } }
        return Response.new("409", JSON.generate(errors: [error]))
      end
      result = method == "GET" ? read(path, query) : write(method, path, body)
      Response.new(result ? "200" : "404", JSON.generate(result || { errors: [{ code: "NOT_FOUND" }] }))
    end

    private

    def item(type, id, attributes = {}, relations = {})
      { type: type, id: id, attributes: attributes,
        relationships: relations.transform_values { |link| { data: link && { type: link[0], id: link[1] } } } }
    end

    def read(path, query)
      case path
      when "/v1/apps"
        { data: [item("apps", "app1", { bundleId: "ca.straybits.snapsiphon", name: "SnapSiphon", primaryLocale: locale })] }
      when "/v1/apps/app1/appStoreVersions"
        { data: versions.map do |v|
          item("appStoreVersions", v[:id],
               { versionString: v[:number], appVersionState: v[:state], releaseType: v[:release], copyright: v[:copyright] },
               { build: v[:build] && ["builds", v[:build]] })
        end }
      when "/v1/builds" then read_builds(query)
      when "/v1/apps/app1/appInfos"
        { data: [item("appInfos", "info1", { state: "PREPARE_FOR_SUBMISSION" },
                      { primaryCategory: @info["primary"] && ["appCategories", @info["primary"]],
                        secondaryCategory: @info["secondary"] && ["appCategories", @info["secondary"]] })] }
      when "/v1/appInfos/info1/appInfoLocalizations" then { data: [item("appInfoLocalizations", "il1", info)] }
      when "/v1/appInfos/info1/ageRatingDeclaration" then { data: item("ageRatingDeclarations", "age1", age) }
      when %r{\A/v1/appStoreVersions/\w+/appStoreVersionLocalizations\z}
        { data: [item("appStoreVersionLocalizations", "vl1", text)] }
      when "/v1/appStoreVersionLocalizations/vl1/appScreenshotSets"
        { data: screenshots.keys.map { |size| item("appScreenshotSets", size, { screenshotDisplayType: size }) } }
      when %r{\A/v1/appScreenshotSets/(\w+)/appScreenshots\z}
        { data: screenshots[Regexp.last_match(1)].each_with_index.map do |(name, checksum), index|
          item("appScreenshots", index.to_s, {
                 fileName: name, sourceFileChecksum: checksum, assetDeliveryState: { state: "COMPLETE" },
                 imageAsset: { templateUrl: "https://images.fake.test/{w}x{h}.{f}", width: 1, height: 1 }
               })
        end }
      when %r{\A/v1/appStoreVersions/\w+/appStoreReviewDetail\z} then read_review
      when "/v1/apps/app1/inAppPurchasesV2"
        { data: purchases.each_with_index.map { |details, index| item("inAppPurchases", "p#{index}", details) } }
      when "/v1/reviewSubmissions"
        wanted = query["filter[state]"].split(",")
        found = wanted.include?("READY_FOR_REVIEW") ? drafts.keys.map { |id| [id, "READY_FOR_REVIEW"] } : []
        found += busy.select { |state| wanted.include?(state) }.map { |state| ["busy", state] }
        { data: found.map { |id, state| item("reviewSubmissions", id, { state: state }) } }
      when %r{\A/v1/reviewSubmissions/(\w+)/items\z}
        { data: drafts.fetch(Regexp.last_match(1)).map do |type, id|
          item("reviewSubmissionItems", "i#{id}", { state: "READY_FOR_REVIEW" }, { type => [type, id] })
        end }
      end
    end

    def read_builds(query)
      found = builds.select do |build|
        [nil, build[:number]].include?(query["filter[version]"]) &&
          [nil, build[:version]].include?(query["filter[preReleaseVersion.version]"])
      end
      { data: found.map do |build|
        item("builds", build[:id],
             { version: build[:number], processingState: build[:state], usesNonExemptEncryption: build[:encryption], expired: false },
             { preReleaseVersion: ["preReleaseVersions", "pre#{build[:version]}"] })
      end, included: found.map { |build| item("preReleaseVersions", "pre#{build[:version]}", { version: build[:version] }) } }
    end

    def read_review
      return nil unless review

      { data: item("appStoreReviewDetails", "r1", review),
        included: Array.new(review_attachments) { |index| item("appStoreReviewAttachments", "a#{index}") } }
    end

    def write(method, path, body)
      data = body["data"]
      case [method, path]
      in ["PATCH", "/v1/ageRatingDeclarations/age1"] then age.merge!(data["attributes"])
      in ["POST", "/v1/appStoreReviewDetails"] | ["PATCH", "/v1/appStoreReviewDetails/r1"]
        @review = (review || {}).merge(data["attributes"])
      in ["PATCH", %r{\A/v1/appStoreVersions/(\w+)/relationships/build\z}]
        versions.find { |version| version[:id] == path.split("/")[3] }[:build] = data["id"]
      in ["POST", "/v1/reviewSubmissions"]
        drafts["s1"] = []
        return { data: { type: "reviewSubmissions", id: "s1" } }
      in ["POST", "/v1/reviewSubmissionItems"]
        links = data["relationships"]
        submission = links["reviewSubmission"]["data"]["id"]
        added = links.except("reviewSubmission").values.first["data"]
        drafts[submission] << [added["type"], added["id"]]
      in ["PATCH", "/v1/reviewSubmissions/s1"] then @submitted = true
      end
      { data: {} }
    end

    public

    def submitted? = @submitted == true
  end

  class ReleaseTest < Minitest::Test
    # Anything from the real repository that the commands read.
    COPIED = %w[fastlane scripts/ExportOptions.plist project.yml SnapSiphon/Resources/Info.plist Gemfile.lock
                SnapSiphon/Resources/PrivacyInfo.xcprivacy].freeze

    def setup
      @sandbox = File.realpath(Dir.mktmpdir("release-test"))
      @saved_env = ENV.to_h
      @root = File.join(@sandbox, "work")
      @stubs = File.join(@sandbox, "bin")
      @state = File.join(@sandbox, "state")
      @temporary = File.join(@sandbox, "tmp")
      [@stubs, @state, @temporary].each { |folder| FileUtils.mkdir_p(folder) }
      make_repository
      make_stubs
      ENV.update("PATH" => "#{@stubs}:/usr/bin:/bin:/usr/sbin", "TMPDIR" => @temporary, "STUB_STATE" => @state,
                 "GIT_CONFIG_GLOBAL" => "/dev/null", "GIT_CONFIG_SYSTEM" => "/dev/null")
      @now = Time.utc(2026, 12, 1, 10, 30)
      @apple = FakeApple.new(Listing.new(@root))
      @uploads = []
      @output = FakeOutput.new
      @ruby_errors = []
    end

    # A command that hits a bug also "fails", so a test that expects a refusal
    # could pass for the wrong reason without this.
    def teardown
      ENV.replace(@saved_env)
      FileUtils.rm_rf(@sandbox)
      assert_empty @ruby_errors, "a command stopped because of a Ruby error"
    end

    # ---- The repository ----

    def make_repository
      origin = File.join(@sandbox, "origin.git")
      git_in(@sandbox, "init", "-q", "--bare", "-b", "main", origin)
      git_in(@sandbox, "init", "-q", "-b", "main", @root)
      # Git's background cleanup would add and delete files while tests read them.
      [origin, @root].each do |folder|
        { "maintenance.auto" => "false", "gc.auto" => "0", "receive.autogc" => "false" }.each do |name, value|
          git_in(folder, "config", name, value)
        end
      end
      COPIED.each do |path|
        FileUtils.mkdir_p(File.dirname(File.join(@root, path)))
        FileUtils.cp_r(File.join(REPOSITORY, path), File.join(@root, path))
      end
      FileUtils.rm_rf(%w[report.xml screenshots screenshots.json].map { |name| File.join(@root, "fastlane", name) })
      FileUtils.mkdir_p(File.join(@root, "fastlane/screenshots/en-US"))
      { "6.9" => [1320, 2868], "6.3" => [1206, 2622] }.each { |name, size| png("#{name}-01-a.png", size) }
      File.write(File.join(@root, ".gitignore"), "build/\nSnapSiphon.xcodeproj/\n")
      git("config", "user.email", "test@localhost")
      git("config", "user.name", "Test")
      git("config", "commit.gpgsign", "false")
      git("config", "tag.gpgsign", "false")
      git("remote", "add", "origin", origin)
      commit("first")
      git("tag", "-a", "v0.2.6", "-m", "SnapSiphon 0.2.6 (build 202609010000, abc)")
      git("push", "-q", "origin", "main", "v0.2.6")
      commit("work to release", "notes.txt" => "new work")
    end

    def png(name, size, colour: 2)
      header = [*size, 8, colour, 0, 0, 0].pack("NNCCCCC")
      File.binwrite(File.join(@root, "fastlane/screenshots/en-US", name),
                    "\x89PNG\r\n\x1A\n".b + [13].pack("N") + "IHDR" + header + [0].pack("N") + name)
    end

    def git(*arguments) = git_in(@root, *arguments)

    def git_in(folder, *arguments)
      environment = { "GIT_CONFIG_GLOBAL" => "/dev/null", "GIT_CONFIG_SYSTEM" => "/dev/null" }
      out, status = Open3.capture2e(environment, "git", *arguments, chdir: folder)
      raise "git #{arguments.join(' ')}: #{out}" unless status.success?

      out.strip
    end

    def commit(message, files = {})
      files.each { |path, text| write(path, text) }
      git("add", "-A")
      git("commit", "-q", "--allow-empty", "-m", message)
    end

    def write(path, text)
      FileUtils.mkdir_p(File.dirname(File.join(@root, path)))
      File.write(File.join(@root, path), text)
    end

    # start_recorded.rb is always needed. Leaves out the tests, because they contain the fake secrets.
    def copy_tools(*files)
      FileUtils.mkdir_p(File.join(@root, "tools/release"))
      ["lib", "start_recorded.rb", *files].each do |name|
        FileUtils.cp_r(File.join(REPOSITORY, "tools/release", name), File.join(@root, "tools/release", name))
      end
    end

    def release_folder = File.join(@root, ".git/snapsiphon-release")
    def head = git("rev-parse", "HEAD")
    def local_tags = git("tag", "--list").split - ["v0.2.6"]
    def remote_tags = git("ls-remote", "--tags", "origin").scan(%r{refs/tags/(v[\d.]+)$}).flatten - ["v0.2.6"]

    # ---- Stand-in programs. Each saves its arguments and environment. ----

    def make_stubs
      op_item("SnapSiphon ASC API Key", JSON.generate(Fake::KEY_ITEM))
      op_item("SnapSiphon App Review", JSON.generate(Fake::REVIEW_ITEM))
      stub("op", 'item=$(echo "$4" | cut -d/ -f4); cat "$STUB_STATE/op-$item" 2>/dev/null || { echo "item not found" >&2; exit 1; }')
      stub("xcodegen", "")
      stub("mise", '[ ! -e "$STUB_STATE/tests-fail" ]')
      stub("bundle", "")
      stub("xcodebuild", File.read(File.join(__dir__, "fake_xcodebuild.sh")).sub("# PAUSE ARCHIVE\n") { pause_script("archive") }
                             .sub("# PAUSE UPLOAD\n") { pause_script("upload") })
    end

    def op_item(name, text) = File.write(File.join(@state, "op-#{name}"), text)

    def stub(name, script)
      path = File.join(@stubs, name)
      File.write(path, <<~SH)
        #!/bin/bash
        { echo "#{name} $*"; env; } >> "$STUB_STATE/calls"
        #{script}
      SH
      FileUtils.chmod(0o755, path)
    end

    def switch(name, on: true)
      file = File.join(@state, name)
      on ? FileUtils.touch(file) : FileUtils.rm_f(file)
    end

    # Shell code that waits while the pause-<name> switch is on. Only the first
    # process waits, so one that shouldn't have started can finish. It also stops
    # waiting when the test's files are deleted, so it can't be left running.
    def pause_script(name)
      <<~SH
        if [ -e "$STUB_STATE/pause-#{name}" ] && [ ! -e "$STUB_STATE/paused-#{name}" ]; then
          echo $$ > "$STUB_STATE/paused-#{name}"
          while [ -e "$STUB_STATE/pause-#{name}" ]; do sleep 0.05; done
        fi
      SH
    end

    def paused_pid(name) = File.read(File.join(@state, "paused-#{name}")).to_i
    def paused?(name) = File.size?(File.join(@state, "paused-#{name}"))

    def wait_until(event, seconds: 30)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
      until yield
        flunk "waited #{seconds} seconds, but this didn't happen: #{event}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 0.05
      end
    end

    def calls = File.exist?(File.join(@state, "calls")) ? File.read(File.join(@state, "calls")) : ""
    def count(name) = File.exist?(File.join(@state, name)) ? File.readlines(File.join(@state, name)).size : 0
    # The build number of every upload that Apple received.
    def uploaded = File.exist?(File.join(@state, "uploaded")) ? File.readlines(File.join(@state, "uploaded"), chomp: true) : []

    # ---- Running commands ----

    PASSING = Struct.new(:nothing) { def require! = nil }

    def context(answers = [], tty: true)
      @input = FakeInput.new(answers, tty: tty)
      Context.new(root: @root, input: @input, output: @output, clock: -> { @now }, sleeper: ->(_) { @now += 30 })
    end

    # Returns whether the command worked. Like the real program, hides unexpected errors.
    def run_command(type, answers: [], tty: true, **arguments)
      ctx = context(answers, tty: tty)
      Release.guard(ctx) { note_ruby_errors { build_command(type, ctx).run(**arguments) } }
    end

    def note_ruby_errors
      yield
    rescue Error
      raise
    rescue StandardError => error
      @ruby_errors << "#{error.class}: #{error.message} (#{error.backtrace.first})"
      raise
    end

    def build_command(type, ctx)
      type.new(ctx, api_factory: lambda { |_, mode|
        (@modes ||= []) << mode
        sync_builds
        @apple.api(mode)
      }, uploader: method(:fake_fastlane), checks: @checks || PASSING.new, fetcher: ->(_) { "image" })
    end

    # Apple processes whatever the stand-in xcodebuild uploaded.
    def sync_builds
      apple = @apple
      @apple.on_request ||= lambda do |_, path|
        next unless path == "/v1/builds"

        uploaded.each do |line|
          version, number = line.split
          next if apple.builds.any? { |build| build[:number] == number }

          apple.builds << { id: "b#{number}", version: version, number: number, state: "VALID", encryption: false }
        end
      end
    end

    # Does what Fastlane's upload does to the version and listing.
    def fake_fastlane(_key, options)
      @uploads << options
      raise @fastlane_error if @fastlane_error

      @during_fastlane&.call
      version = @apple.versions.find { |item| AppStore::EDITABLE.include?(item[:state]) }
      unless version
        version = { id: "v#{@apple.versions.size + 1}", state: "PREPARE_FOR_SUBMISSION" }
        @apple.versions << version
        @apple.review = @new_version_review.call if @new_version_review
      end
      version.merge!(number: options[:app_version], release: "MANUAL", copyright: listing.shared("copyright"))
      Listing::VERSION_FIELDS.each { |field| @apple.text[field.apple] = listing.text(field.file) unless listing.text(field.file).empty? }
      Listing::APP_FIELDS.each { |field| @apple.info[field.apple] = listing.text(field.file) }
      @apple.info.merge!("primary" => listing.shared("primary_category"), "secondary" => listing.shared("secondary_category"))
      @apple.review ||= { "demoAccountRequired" => false }
      upload_screenshots unless options[:skip_screenshots]
    end

    def upload_screenshots
      { "6.9" => "APP_IPHONE_67", "6.3" => "APP_IPHONE_61" }.each do |prefix, size|
        files = Dir[File.join(@root, "fastlane/screenshots/en-US/#{prefix}-*")].sort
        @apple.screenshots[size] = files.map { |file| [File.basename(file), Digest::MD5.file(file).hexdigest] }
      end
    end

    def listing = Listing.new(@root)
    def shown = @output.string

    def assert_shown(text) = assert_includes(shown, text)

    # Looks for the fake secrets in all output, arguments, environments and files.
    def assert_no_secrets
      ignored = [File.join(@state, "op-SnapSiphon ASC API Key"), File.join(@state, "op-SnapSiphon App Review")]
      files = Dir.glob(File.join(@sandbox, "**/*"), File::FNM_DOTMATCH).select { |file| File.file?(file) } - ignored
      Fake::SECRETS.each_with_index do |secret, index|
        refute_includes shown, secret, "private value #{index} was shown"
        files.each { |file| refute_includes File.binread(file), secret.b, "private value #{index} is in #{file}" }
      end
    end
  end
end
