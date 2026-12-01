# frozen_string_literal: true

require_relative "support"

module Release
  class AppleAPITest < ReleaseTest
    SUBMIT = [["POST", "/v1/reviewSubmissions"], ["POST", "/v1/reviewSubmissionItems"], ["PATCH", "/v1/reviewSubmissions/s1"]].freeze
    PREPARE = [["PATCH", "/v1/ageRatingDeclarations/a"], ["POST", "/v1/appStoreReviewDetails"],
               ["PATCH", "/v1/appStoreReviewDetails/r"], ["PATCH", "/v1/appStoreVersions/v/relationships/build"]].freeze
    # Changes that no command should ever be able to make.
    NEVER = [["PATCH", "/v1/builds/b"], ["PATCH", "/v1/apps/app1"], ["POST", "/v1/appStoreVersionReleaseRequests"],
             ["PATCH", "/v1/appStoreVersions/v"], ["POST", "/v1/inAppPurchaseSubmissions"],
             ["POST", "/v2/inAppPurchases"], ["PATCH", "/v2/inAppPurchases/p1"], ["POST", "/v1/inAppPurchaseVersions"],
             ["POST", "/v1/appEncryptionDeclarations"], ["PATCH", "/v1/reviewSubmissions/s1/extra"]].freeze

    def allowed?(mode, method, path)
      @apple.api(mode).public_send(method.downcase, path, {})
      true
    rescue AppleError
      true
    rescue Error => error
      assert_includes error.message, "isn't allowed"
      false
    end

    def test_each_mode_can_make_only_its_own_changes
      @apple.fail_on = ["never", //]
      @apple.define_singleton_method(:write) { |*| { data: {} } }
      expected = { read: [], prepare: PREPARE, submit: SUBMIT }
      # A list, so one mode's mistake can't hide another's.
      wrong = expected.keys.product(PREPARE + SUBMIT + NEVER).filter_map do |mode, (method, path)|
        allowed = allowed?(mode, method, path)
        "#{mode} #{allowed ? 'can' : "can't"} send #{method} #{path}" if allowed != expected[mode].include?([method, path])
      end
      assert_empty wrong
    end

    def test_errors_show_codes_but_never_values
      @apple.fail_on = ["PATCH", /ReviewDetails/]
      error = assert_raises(AppleError) { @apple.api(:prepare).patch("/v1/appStoreReviewDetails/r1", { notes: Fake::NUMBER }) }
      assert_includes error.message, "409; FAKE.ERROR at /data/attributes/notes"
      refute_includes error.message, Fake::NUMBER
      assert_nil error.cause
    end

    def client(mode, *responses)
      sent = []
      api = Class.new(AppleAPI) do
        define_method(:send_request) do |method, target, _body|
          sent << [method, target]
          FakeApple::Response.new(*responses[[sent.size, responses.size].min - 1])
        end
      end.new({}, mode: mode, sleeper: ->(_) {})
      [api, sent]
    end

    def test_retries_reads_but_never_changes
      api, sent = client(:read, ["503", ""], ["200", '{"data":[]}'])
      assert_equal [], api.get("/v1/apps")["data"]
      assert_equal 2, sent.size
      api, sent = client(:submit, ["503", ""])
      assert_raises(AppleError) { api.post("/v1/reviewSubmissions", {}) }
      assert_equal 1, sent.size
    end

    def test_reads_every_page_but_only_from_apple
      page = ->(link) { ["200", JSON.generate(data: [1], links: { next: link })] }
      api, sent = client(:read, page.call("#{AppleAPI::BASE}/v1/apps?cursor=2"), page.call(nil))
      assert_equal [1, 1], api.all("/v1/apps")["data"]
      assert_equal "/v1/apps?cursor=2", sent.last.last
      api, = client(:read, page.call("#{AppleAPI::BASE}.evil.test/v1/apps"))
      assert_raises(Error) { api.all("/v1/apps") }
    end

    def test_signs_a_valid_token
      api = AppleAPI.new({ key_id: "K", issuer_id: "I", pem: Secret.new(Fake::APPLE_KEY) }, mode: :read)
      20.times do # Short numbers need padding, so try several signatures.
        api.instance_variable_set(:@token, nil)
        header, claims, signature = api.send(:token).split(".")
        raw = signature.tr("-_", "+/").unpack1("m")
        assert_equal 64, raw.bytesize
        numbers = [raw[0, 32], raw[32, 32]].map { |part| OpenSSL::ASN1::Integer(OpenSSL::BN.new(part, 2)) }
        key = OpenSSL::PKey::EC.new(Fake::APPLE_KEY)
        assert key.verify("SHA256", OpenSSL::ASN1::Sequence(numbers).to_der, "#{header}.#{claims}")
      end
    end
  end

  class PrivateDetailsTest < ReleaseTest
    def test_cleans_up_a_pasted_key
      messy = Fake::APPLE_KEY.gsub("\n", "​ \r\n")
      assert_equal OpenSSL::PKey::EC.new(Fake::APPLE_KEY).to_der, OpenSSL::PKey::EC.new(PrivateDetails.clean_pem(messy)).to_der
    end

    def test_secrets_do_not_show_themselves
      secret = Secret.new("zqhidden")
      refute_includes "#{secret} #{secret.inspect} #{[secret]} #{{ a: secret }}", "zqhidden"
    end

    def test_unexpected_errors_are_reduced_to_their_type
      refute(Release.guard(context) { raise "oops #{Fake::NUMBER}" })
      assert_no_secrets
      assert_shown "unexpected RuntimeError at checks_test.rb:"
    end

    def test_uses_the_exact_account_and_item
      PrivateDetails.apple_key(context)
      assert_includes calls, "op read --account adipose.1password.com op://Private/SnapSiphon ASC API Key/notesPlain"
    end
  end

  class PrivateScanTest < ReleaseTest
    def problems = PrivateScan.new(context).problems

    def found(kind, text, path: "notes.txt")
      write(path, text)
      result = problems.join("\n")
      assert_includes result, kind
      refute_includes result, text.strip
      File.delete(File.join(@root, path))
      git("checkout", "-q", "--", ".")
      assert_empty problems
    end

    def test_finds_each_kind_of_private_detail
      key = Fake::APPLE_KEY
      found "an Apple private key", key
      found "an Apple private key", key.gsub("\n", '\n')
      found "an age secret key", "age-secret-key-1#{'q' * 58}"
      found "a filled-in private field", JSON.generate("secret_access_key" => "abcdef123")
      found "a filled-in private field", JSON.generate("phone_number" => Fake::NUMBER)
      found "a filled-in review storage key", ["Secret access key", "zqSecretValue"].join(": ")
      found "a filled-in review storage key", ["Key prefix (folder)", "zqfolder123"].join(": ")
      found "an email address", "Contact #{Fake::EMAIL}", path: "fastlane/contact.txt"
      found "a phone number", "Call #{Fake::NUMBER}", path: "docs/app-store/contact.md"
      found "a phone number", "Call (555) 010-4477", path: "RELEASING.md"
      found "must not be committed", "zqtext", path: "fastlane/metadata/review_information/notes.txt"
      found "must not be committed", "zqtext", path: "AuthKey_ABC.p8"
      found "must not be committed", "zqtext", path: ".env"
    end

    def test_examples_and_blank_templates_are_fine
      write("docs/app-store/example.md", <<~TEXT)
        {"secret_access_key": "", "folder": "", "key_id": "…", "issuer_id": "<issuer>"}
        Secret access key: <SECRET_ACCESS_KEY>
        Session token: leave blank
        Build 202612011030, support@straybits.ca, 1320 x 2868, 2026-11-30
      TEXT
      assert_empty problems
    end

    def test_checks_staged_text_that_is_gone_from_the_file
      write("notes.txt", "AGE-SECRET-KEY-1#{'Q' * 58}")
      git("add", "notes.txt")
      write("notes.txt", "clean")
      assert_equal ["notes.txt:1: looks like an age secret key (staged)"], problems
    end

    def test_checks_unpushed_commits_even_if_the_secret_was_removed_later
      commit("oops", "notes.txt" => "AGE-SECRET-KEY-1#{'Q' * 58}")
      commit("removed", "notes.txt" => "clean")
      assert_match(/\Anotes.txt:1: looks like an age secret key \(in unpushed commit \h{7}\)\z/, problems.join)
      git("push", "-q", "origin", "main")
      git("fetch", "-q")
      assert_empty problems
    end

    # ---- Server details ----

    SERVER = "zqserverbox"

    def local_names(text) = write(".git/#{PrivateScan::LOCAL_FILE}", text)
    def server_path = ["", "docker", "zqstack", "README.md"].join("/")

    def test_finds_server_paths_but_not_web_addresses
      found "looks like a server path", "The steps are in `#{server_path}`"
      found "looks like a server path", "cd #{server_path}"
      write("notes.txt", "https://example.com#{server_path} and tools#{server_path} and docker/zq")
      assert_empty problems
    end

    def test_finds_local_names_in_files_file_names_and_staged_changes
      local_names("# Comment\n\n  #{SERVER}  \nzq.example+box\n")
      found "notes.txt:2: looks like a private server name", "first line\nIt runs on #{SERVER.upcase}."
      found "looks like a private server name", "zq.example+box"
      write("notes.txt", "zqXexampleebox") # Names are plain text, not patterns.
      assert_empty problems

      write("#{SERVER}.txt", "clean")
      assert_equal ["#{SERVER}.txt: the file name has a private server name"], problems
      File.delete(File.join(@root, "#{SERVER}.txt"))

      { SERVER => "a private server name", server_path => "a server path" }.each do |text, kind|
        write("notes.txt", text)
        git("add", "notes.txt")
        write("notes.txt", "clean")
        assert_equal ["notes.txt:1: looks like #{kind} (staged)"], problems
        git("add", "notes.txt")
      end
    end

    def test_a_missing_or_empty_local_file_is_mentioned_but_does_not_fail
      [nil, "", "# Only a comment\n"].each do |text|
        local_names(text) if text
        @output = FakeOutput.new
        CLI.run(context, ["scan"])
        assert_shown "NOTE  private server names weren't checked: .git/snapsiphon-release/private-patterns.txt"
        assert_shown "no private details found"
      end
      @output = FakeOutput.new
      Checks.new(context, listing, fetcher: ->(_) { [200, "SnapSiphon"] }).show
      assert_shown "private server names weren't checked"
      @output = FakeOutput.new
      local_names(SERVER)
      CLI.run(context, ["scan"])
      refute_includes shown, "NOTE"
    end

    def test_errors_in_the_local_file_do_not_show_its_contents
      local_names("#{SERVER}\nzqx\n")
      error = assert_raises(Error) { problems }
      assert_equal ".git/snapsiphon-release/private-patterns.txt line 2 is too short", error.message
      File.chmod(0o000, File.join(@root, ".git", PrivateScan::LOCAL_FILE))
      assert_includes assert_raises(Error) { problems }.message, "can't be read"
    end

    def test_the_local_file_is_shared_by_worktrees_and_cannot_be_committed
      local_names(SERVER)
      other = File.join(@sandbox, "other")
      git("worktree", "add", "-q", other, "-b", "feature/other")
      File.write(File.join(other, "notes.txt"), SERVER)
      scan = PrivateScan.new(Context.new(root: other))
      assert_equal ["notes.txt:1: looks like a private server name"], scan.problems
      git("add", "-f", "-A")
      refute_includes git("ls-files"), "private-patterns"
    end

    # ---- After squashing ----

    def squash
      git("reset", "-q", "--soft", "origin/main")
      git("commit", "-q", "-m", "One release commit")
      assert_equal "1", git("rev-list", "--count", "origin/main..HEAD")
    end

    def test_a_squash_clears_old_problems
      commit("oops", "notes.txt" => "AGE-SECRET-KEY-1#{'Q' * 58}")
      commit("removed", "notes.txt" => "clean")
      assert_match(/in unpushed commit/, problems.join)
      squash
      assert_empty problems
    end

    def test_a_squashed_commit_is_still_checked
      commit("oops", "notes.txt" => "AGE-SECRET-KEY-1#{'Q' * 58}")
      squash
      short = git("rev-parse", "HEAD")[0, 7]
      assert_includes problems, "notes.txt:1: looks like an age secret key (in unpushed commit #{short})"
    end

    # Server details are checked only in files and staged changes.
    def test_server_details_in_older_commits_do_not_stop_the_scan
      local_names(SERVER)
      commit("details", "notes.txt" => "#{SERVER} #{server_path}")
      assert_equal 2, problems.size
      commit("removed", "notes.txt" => "clean")
      assert_empty problems
    end

    def test_the_real_repository_is_clean
      found = PrivateScan.new(Context.new(root: REPOSITORY)).send(:working_files)
      assert_empty found
    end
  end

  class ListingTest < ReleaseTest
    def listing_problem(message, path, text)
      original = File.exist?(File.join(@root, path)) ? File.read(File.join(@root, path)) : nil
      text ? write(path, text) : File.delete(File.join(@root, path))
      assert_includes listing.problems.join("\n"), message
      original ? write(path, original) : FileUtils.rm_f(File.join(@root, path))
    end

    def test_the_real_listing_passes
      assert_empty Listing.new(REPOSITORY).problems
      assert_empty ReviewNotes.problems(REPOSITORY)
    end

    def test_limits_placeholders_and_missing_files
      folder = "fastlane/metadata/en-US"
      listing_problem "subtitle.txt is 31 characters; the limit is 30", "#{folder}/subtitle.txt", "é" * 31
      listing_problem "keywords.txt is 102 bytes; the limit is 100", "#{folder}/keywords.txt", "é" * 51
      listing_problem "description.txt is 4001 characters", "#{folder}/description.txt", "a" * 4001
      listing_problem "promotional_text.txt is missing or empty", "#{folder}/promotional_text.txt", " \n"
      listing_problem "privacy_url.txt is missing or empty", "#{folder}/privacy_url.txt", nil
      listing_problem "copyright.txt is missing or empty", "fastlane/metadata/copyright.txt", ""
      listing_problem "still has a placeholder", "#{folder}/description.txt", "Hello <NAME_HERE>"
      listing_problem "still has a placeholder", "#{folder}/description.txt", "TODO: write this"
      listing_problem "remove en-US/name.txt", "#{folder}/name.txt", "SnapSiphon"
      assert_empty listing.problems
    end

    def test_accents_count_as_one_character
      write("fastlane/metadata/en-US/subtitle.txt", "é" * 30)
      assert_empty listing.problems
    end

    def test_other_folders_are_refused
      write("fastlane/metadata/en-CA/description.txt", "x")
      write("fastlane/metadata/review_information/notes.txt", "x")
      assert_includes listing.problems, "unexpected folder en-CA in the listing files"
      assert_includes listing.problems, "unexpected folder review_information in the listing files"
    end

    def test_empty_files_are_never_listed_as_changes
      write("fastlane/metadata/en-US/promotional_text.txt", "")
      names = listing.changes({ "promotionalText" => "keep me", "ageRating" => {} }, first_version: false).map(&:first)
      refute_includes names, "promotionalText"
      refute_includes names, "whatsNew"
    end

    def test_review_template_problems
      write("fastlane/review-notes.txt", "<BUCKET> <UNKNOWN_THING>")
      found = ReviewNotes.problems(@root)
      assert_includes found, "review-notes.txt has an unknown placeholder <UNKNOWN_THING>"
      assert_includes found, "review-notes.txt doesn't use <SECRET_ACCESS_KEY>"
    end
  end

  class ScreenshotsTest < ReleaseTest
    def screenshots = Screenshots.new(context, "en-US")
    def problems(**options) = screenshots.problems(**options).join("\n")

    def test_current_screenshots_pass_and_changes_are_noticed
      assert_includes problems, "fastlane/screenshots.json is missing"
      screenshots.save_lock(screenshots.fingerprint)
      assert_empty problems

      write("SnapSiphon/UI/New.swift", "// new screen")
      assert_includes problems, "the app or captions changed after the screenshots were taken"
      File.delete(File.join(@root, "SnapSiphon/UI/New.swift"))
      assert_empty problems

      File.binwrite(File.join(@root, "fastlane/screenshots/en-US/6.9-01-a.png"),
                    "#{File.binread(File.join(@root, 'fastlane/screenshots/en-US/6.9-01-a.png'))}x")
      assert_includes problems, "don't match fastlane/screenshots.json"
    end

    def test_does_not_record_a_mix_of_old_and_new_screens
      before = screenshots.fingerprint
      write("SnapSiphon/UI/New.swift", "// changed during the capture")
      assert_raises(Error) { screenshots.save_lock(before) }
    end

    def test_sizes_transparency_and_counts
      png("6.9-02-b.png", [1206, 2622])
      png("6.3-02-b.png", [1206, 2622], colour: 6)
      (3..11).each { |number| png("6.3-#{number}.png", [1206, 2622]) }
      write("fastlane/screenshots/en-US/6.9-03.png", "not an image")
      ["6.9-02-b.png is 1206 × 2622, which doesn't match its name", "6.3-02-b.png has transparency",
       "there are 11 6.3-inch screenshots", "6.9-03.png isn't a PNG"].each { |text| assert_includes problems, text }
      FileUtils.rm(Dir[File.join(@root, "fastlane/screenshots/en-US/6.3*")])
      assert_includes problems, "there are 0 6.3-inch screenshots"
    end

    def test_the_iphone_duo_rule_depends_on_the_date_and_sdk
      refute_includes problems(sdk: "27.2"), "Duo"
      @now = Time.utc(2027, 4, 1)
      refute_includes problems(sdk: "27.0"), "Duo"
      assert_includes problems(sdk: "27.2"), "requires iPhone Duo screenshots"
    end
  end

  class ChecksTest < ReleaseTest
    def checks(status: 200, body: "SnapSiphon")
      Checks.new(context, listing, fetcher: ->(_) { [status, body] })
    end

    def test_shows_every_problem_at_once
      write("notes.txt", "AGE-SECRET-KEY-1#{'Q' * 58}")
      write("fastlane/metadata/en-US/subtitle.txt", "a" * 31)
      write("fastlane/age_rating.json", '{"contests": "SOMETIMES"}')
      write("project.yml", 'TARGETED_DEVICE_FAMILY: "1,2"')
      write("fastlane/review-notes.txt", "nothing")
      write("fastlane/release.json", JSON.generate(listing.config.merge("localeConfirmed" => false)))
      refused = checks(status: 404)
      refute refused.passed?
      refused.show
      ["working tree is dirty", "subtitle.txt is 31 characters", "contests has an unknown value", "doesn't limit the app to iPhone",
       "looks like an age secret key",
       "privacy returned 404", "screenshots.json is missing", "doesn't use <BUCKET>",
       "en-US hasn't been confirmed"].each { |text| assert_shown text }
      assert_raises(Error) { refused.require! }
    end

    def test_never_uses_1password_or_changes_anything
      before = git("status", "--porcelain") + git("rev-parse", "HEAD")
      checks.show
      refute_includes calls, "op read"
      refute_includes calls, "xcodebuild -"
      assert_equal before, git("status", "--porcelain") + git("rev-parse", "HEAD")
    end

    def test_notices_the_wrong_page_and_manifest_problems
      manifest = "SnapSiphon/Resources/PrivacyInfo.xcprivacy"
      write(manifest, File.read(File.join(@root, manifest)).gsub("CA92.1", "1C8F.1").sub("<false/>", "<true/>"))
      found = checks(body: "Another page").results.values.flatten.join("\n")
      ["doesn't mention SnapSiphon", "says the app tracks people", "reason CA92.1"].each { |text| assert_includes found, text }
    end

    def test_one_broken_check_does_not_hide_the_others
      FileUtils.rm(File.join(@root, "project.yml"))
      results = checks.results
      assert_includes results["iPhone only, and privacy manifest"].join, "couldn't run (Errno::ENOENT)"
      assert_empty results["Listing text, limits and placeholders"]
    end
  end

  class CommandLineTest < ReleaseTest
    def test_bad_arguments_are_refused
      [%w[testflight --force], %w[testflight 1.0.0 1.1.0], %w[status --write], %w[check x], %w[nonsense], []].each do |arguments|
        assert_raises(Error) { CLI.run(context, arguments) }
      end
    end
  end
end
