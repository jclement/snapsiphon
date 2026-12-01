# frozen_string_literal: true

# Tests that use the real pinned Fastlane, in separate processes. None can reach
# Apple: one uses a server on this Mac, and the others stop before any request.
require "socket"
require_relative "support"

module Release
  class FastlaneTest < ReleaseTest
    # Runs Ruby with the repository's Fastlane. Returns everything it printed.
    def fastlane_ruby(script, **environment)
      capture({ **environment.transform_keys(&:to_s) }, "ruby", "-e", script)
    end

    def capture(environment, *command)
      base = { "BUNDLE_GEMFILE" => File.join(REPOSITORY, "Gemfile"), "TMPDIR" => @temporary, "PATH" => @saved_env["PATH"],
               "GIT_CONFIG_GLOBAL" => "/dev/null" }
      out, status = Open3.capture2e(base.merge(environment), "bundle", "exec", *command, chdir: @root)
      [out, status.success?]
    end

    # Sends a request through Fastlane's client to a server here. It carries one
    # secret, and the reply carries another, as Apple's review details would.
    def request_with_secrets(before: "")
      server = TCPServer.new("127.0.0.1", 0)
      serving = Thread.new do
        connection = server.accept
        length = 0
        while (line = connection.gets) && line != "\r\n"
          length = line.split(":").last.to_i if line.downcase.start_with?("content-length")
        end
        connection.read(length)
        body = JSON.generate(data: { notes: "zqReplySecret" })
        connection.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        connection.close
      end
      script = <<~RUBY
        require "spaceship"
        #{before}
        token = Struct.new(:text, :in_house) { def expired? = false }.new("x", false)
        client = Class.new(Spaceship::ConnectAPI::APIClient) { def hostname = "http://127.0.0.1:#{server.addr[1]}/" }.new(token: token)
        client.post("v1/test", { notes: "zqRequestSecret" })
        puts "request finished"
      RUBY
      out, = fastlane_ruby(script)
      serving.join(5)
      out + Dir.glob(File.join(@temporary, "**/*")).select { |file| File.file?(file) }.map { |file| File.read(file) }.join
    ensure
      server&.close
      serving&.kill
    end

    def test_fastlane_normally_saves_secrets_to_disk
      saved = request_with_secrets
      assert_includes saved, "request finished"
      assert_includes saved, "zqRequestSecret", "if Fastlane stops doing this, NoRequestLog may not be needed"
    end

    def test_our_setup_stops_fastlane_saving_or_printing_requests
      ENV["VERBOSE"] = "1"
      support = File.join(REPOSITORY, "tools/release/lib/fastlane_support")
      saved = request_with_secrets(before: "require #{support.inspect}")
      assert_includes saved, "request finished"
      refute_includes saved, "zqRequestSecret"
      refute_includes saved, "zqReplySecret"
    end

    def test_signing_in_ignores_settings_that_could_expose_traffic
      out, = fastlane_ruby(<<~RUBY, SPACESHIP_DEBUG: "1", SPACESHIP_PROXY: "http://x", VERBOSE: "1", DEBUG: "1")
        require "openssl"
        require #{File.join(REPOSITORY, 'tools/release/lib/fastlane_support').inspect}
        key = OpenSSL::PKey::EC.generate("prime256v1").private_to_pem
        Release::FastlaneSupport.sign_in({ key_id: "K", issuer_id: "I", pem: Release::Secret.new(key) })
        puts "left: \#{ENV.keys.grep(/SPACESHIP|VERBOSE|\\ADEBUG/)}"
      RUBY
      assert_includes out, "left: []"
    end

    # ---- Do our options and file names match this Fastlane? ----

    def test_options_and_file_names_match_the_pinned_version
      upload = ListingUpload.new(context, listing, nil, uploader: nil)
      plan = ListingUpload::Plan.new(number: "1.0.0", new_screenshots: true)
      names = { options: upload.fastlane_options(plan).keys,
                version: Listing::VERSION_FIELDS.map(&:file), app: Listing::APP_FIELDS.map(&:file) + Listing::NEVER,
                shared: Listing::SHARED_FILES, locale: listing.locale,
                categories: [listing.shared("primary_category"), listing.shared("secondary_category")] }
      out, worked = fastlane_ruby(<<~RUBY, NAMES: JSON.generate(names))
        require "fastlane"
        require "deliver"
        names = JSON.parse(ENV["NAMES"])
        uploader = Deliver::UploadMetadata
        known = Deliver::Options.available_options.map { |option| option.key.to_s }
        puts "version \#{Fastlane::VERSION}"
        puts "unknown options \#{names["options"] - known}"
        puts "version files \#{names["version"].sort == uploader::LOCALISED_VERSION_VALUES.keys.map(&:to_s).sort}"
        puts "app files \#{names["app"].sort == uploader::LOCALISED_APP_VALUES.keys.map(&:to_s).sort}"
        shared = (uploader::NON_LOCALISED_VERSION_VALUES.keys + uploader::NON_LOCALISED_APP_VALUES.keys).map(&:to_s)
        puts "unknown shared \#{names["shared"] - shared}"
        puts "locale \#{Deliver::Languages::ALL_LANGUAGES.include?(names["locale"])}"
        categories = names["categories"].map { |name| Spaceship::ConnectAPI::AppCategory.map_category_from_itc(name) }
        puts "categories \#{categories == names["categories"]}"
      RUBY
      assert worked, out
      ["version 2.242.0", "unknown options []", "version files true", "app files true", "unknown shared []",
       "locale true", "categories true"].each { |line| assert_includes out, line }
    end

    # Runs Fastlane's own loading and upload code with stand-in Apple objects.
    def test_missing_and_empty_files_never_clear_a_field
      write("fastlane/metadata/en-CA/promotional_text.txt", "  \n")
      FileUtils.rm(File.join(@root, "fastlane/metadata/en-CA/marketing_url.txt"))
      out, worked = fastlane_ruby(<<~RUBY)
        require "fastlane"
        require "deliver"
        class Recorder
          attr_reader :locale, :sent
          def initialize = (@locale, @sent = "en-CA", {})
          def update(attributes:) = @sent.merge!(attributes)
        end
        text, info, version = Recorder.new, Recorder.new, Recorder.new
        version.define_singleton_method(:version_string) { "1.0" }
        app_info = Object.new
        app_info.define_singleton_method(:update_categories) { |category_id_map:| }
        Deliver.cache = { app: Struct.new(:id).new("app1") }
        Spaceship::ConnectAPI.define_singleton_method(:get_app_store_versions) { |**| [1] }
        options = { metadata_path: "fastlane/metadata", platform: "ios", automatic_release: false }
        upload = Deliver::UploadMetadata.new(options)
        upload.define_singleton_method(:sleep) { |_| }
        { verify_available_version_languages!: [text], verify_available_info_languages!: [info], fetch_edit_app_info: app_info,
          updating_localized_app_info?: true, fetch_edit_app_store_version: version, review_information: nil,
          app_clip_review_information: nil, review_attachment_file: nil }.each do |name, result|
          upload.define_singleton_method(name) { |*, **| result }
        end
        upload.load_from_filesystem
        upload.upload
        puts "TEXT \#{text.sent.keys.sort.join(",")}"
        puts "INFO \#{info.sent.keys.sort.join(",")}"
        puts "VERSION \#{version.sent.sort.to_h}"
      RUBY
      assert worked, out
      assert_includes out, "TEXT description,keywords,support_url"
      assert_includes out, "INFO privacy_policy_url,subtitle"
      assert_includes out, "MANUAL"
      refute_match(/^TEXT.*(promotional_text|marketing_url|whats_new)/, out)
    end

    # ---- The real lanes ----

    def run_lane(lane, *arguments)
      copy_tools
      commit("tools")
      File.write(File.join(@root, ".git/info/exclude"), "fastlane/report.xml\nfastlane/README.md\n")
      capture({ "PATH" => "#{@stubs}:#{@saved_env['PATH']}", "STUB_STATE" => @state,
                "FASTLANE_SKIP_UPDATE_CHECK" => "1" }, "fastlane", lane, *arguments)
    end

    def test_the_lanes_refuse_without_a_terminal_even_in_verbose_mode
      FileUtils.rm(File.join(@stubs, "bundle"))
      %w[listing store].each do |lane|
        out, worked = run_lane(lane, "version:1.0.0", "submit:true", "--verbose")
        refute worked
        assert_includes out, "release:#{lane} needs a person at a terminal"
        FileUtils.rm_rf(File.join(@root, "tools"))
      end
      assert_empty uploaded
      refute_includes calls, "op read"
    end

    def test_the_lanes_stop_if_the_lock_is_taken
      FileUtils.rm(File.join(@stubs, "bundle"))
      %w[listing store].each do |lane|
        out, worked = Lock.hold(release_folder) { run_lane(lane, "version:1.0.0") }
        refute worked
        assert_includes out, "another release command is already running"
        FileUtils.rm_rf(File.join(@root, "tools"))
      end
    end

    # The lane's own process must hold the lock, and a program it starts mustn't.
    def test_only_the_lane_process_holds_the_lock
      FileUtils.rm(File.join(@stubs, "bundle"))
      copy_tools
      stub("slow-program", pause_script("program"))
      switch("pause-program")
      add_lane("lock_test", <<~RUBY)
        Class.new(Release::Command) do
          def run
            exclusively do
              File.write(File.join(ENV["STUB_STATE"], "lane"), Process.pid.to_s)
              @ctx.run_logged(@ctx.path("build/slow.log"), "slow-program")
            end
          end
        end
      RUBY
      running = Thread.new { run_lane_again("lock_test") }
      wait_until("the lane starts its program") { paused?("program") }
      lane = File.read(File.join(@state, "lane")).to_i
      program = File.read(File.join(@state, "paused-program")).to_i
      lock = File.join(release_folder, Lock::NAME)
      open_in, = Open3.capture2("/usr/sbin/lsof", "-t", lock)
      assert_equal [lane], open_in.split.map(&:to_i), "only the lane's process should have the lock open"
      error = assert_raises(Error) { Lock.hold(release_folder) { flunk "the lane doesn't hold the lock" } }
      assert_includes error.message, "another release command is already running"

      Process.kill("KILL", lane)
      wait_until("the lane ends") { Open3.capture2("ps", "-p", lane.to_s, "-o", "stat=").first.strip.match?(/\A(Z.*)?\z/) }
      assert Process.kill(0, program), "the program should have outlived the lane"
      assert_equal(:free, Lock.hold(release_folder) { :free })
    ensure
      switch("pause-program", on: false)
      running&.join(30)
    end

    # A failing lane shouldn't show the secrets it was using, even in verbose mode.
    def test_a_verbose_lane_failure_shows_no_secrets
      FileUtils.rm(File.join(@stubs, "bundle"))
      copy_tools
      add_lane("leak_test", <<~RUBY)
        Class.new do
          def initialize(context, uploader:) = (@context, @uploader = context, uploader)
          def run
            key = Release::PrivateDetails.apple_key(@context)
            review = Release::ReviewNotes.attributes(@context.root, Release::PrivateDetails.review(@context))
            Release::FastlaneSupport.sign_in(key)
            raise "failed with \#{review} and \#{key[:pem].reveal}"
          end
        end
      RUBY
      out, worked = run_lane_again("leak_test", "--verbose")
      refute worked
      assert_includes out, "unexpected RuntimeError at Fastfile"
      @output.write(out)
      assert_no_secrets
    end

    # Adds a lane that runs this command class the same way as the real lanes.
    def add_lane(name, command)
      File.write(File.join(@root, "fastlane/Fastfile"), <<~RUBY, mode: "a")
        platform :ios do
          lane :#{name} do
            command = #{command}
            run_command(command: command)
          end
        end
      RUBY
    end

    def run_lane_again(lane, *arguments)
      capture({ "PATH" => "#{@stubs}:#{@saved_env['PATH']}", "STUB_STATE" => @state }, "fastlane", lane, *arguments)
    end
  end
end
