# frozen_string_literal: true

# Proves that the important tests would notice a missing protection. For each
# one, this checks that its test passes, removes the protection in a temporary
# copy, and checks that the right check in that test then fails. A Ruby error, or
# any other failed check, doesn't count. Run it with: mise run release:test:guards
require "fileutils"
require "json"
require "open3"
require "tmpdir"

ROOT = File.expand_path("../../..", __dir__)
COPIED = %w[tools fastlane scripts project.yml Gemfile Gemfile.lock SnapSiphon].freeze
# `test` must match one test, and `expected` is part of the message from the
# check in it that must fail.
Guard = Struct.new(:name, :file, :from, :to, :suite, :test, :expected)

GUARDS = [
  # ---- Git, versions and tags ----
  Guard.new("refuse a dirty tree", "repository", "unless clean?\n      _, _, has_origin", "if false\n      _, _, has_origin",
            "testflight", "refuses_a_dirty_tree",
            "to include \"working tree is dirty\""),
  Guard.new("refuse other branches", "repository", 'unless branch == "main"', "if false", "testflight", "refuses_another_branch",
            "to include \"must run from main"),
  Guard.new("refuse an out-of-date main", "repository", "if has_main && !up_to_date", "if false", "testflight", "out_of_date_main",
            "to include \"behind or has diverged\""),
  Guard.new("refuse existing and older versions", "versions", "return if newer?(version, latest)", "return",
            "testflight", "existing_tag_and_older",
            "to include \"must be greater than the last tag (v0.2.6)\""),
  Guard.new("stop if the repository changes", "repository", "return if head == commit && branch == \"main\" && clean?",
            "return", "testflight", "repository_changes_during",
            "it was released even though the repository changed"),
  Guard.new("test before building", "commands", "built or uploaded\" unless passed", "built or uploaded\" if false",
            "testflight", "failing_tests_stop",
            "should have been refused: the tests failed"),
  Guard.new("don't tag a failed upload", "builder", "      unless uploaded\n        raise Error, failure",
            "      if false\n        raise Error, failure", "testflight", "upload_failure_means_no_tag",
            "should have been refused: the upload FAILED"),
  Guard.new("--no-upload doesn't tag", "commands", "return archive_only(record) unless upload",
            "(@repository.tag_and_push!(version: version, build: record.build, commit: commit); return) unless upload",
            "testflight", "no_upload_never_tags",
            "--no-upload must not tag"),
  Guard.new("check the archive", "builder",
            "raise Error, \"the archive isn't right, so it wasn't uploaded:\\n  \#{problems.join(\"\\n  \")}\" unless problems.empty?",
            "", "testflight", "checks_the_archive",
            "should have been refused: UIDeviceFamily is [2]"),

  # ---- One release at a time ----
  Guard.new("one release at a time while choosing a version", "lock", "file.flock(File::LOCK_EX | File::LOCK_NB)", "true",
            "lock", "while_the_first_chooses", "the second release should have been refused"),
  # Without the lock, Leftovers also stops this one, but with its own message.
  Guard.new("one release at a time during the upload", "lock", "file.flock(File::LOCK_EX | File::LOCK_NB)", "true",
            "lock", "during_the_upload", "to include \"another release command is already running\""),
  Guard.new("one release at a time during the push", "lock", "file.flock(File::LOCK_EX | File::LOCK_NB)", "true",
            "lock", "until_the_push_finishes", "the second release should have been refused"),
  Guard.new("share the lock between worktrees", "repository", "\"--git-common-dir\"", "\"--git-dir\"",
            "lock", "covers_other_worktrees", "the second release should have been refused"),
  Guard.new("don't pass the lock to other programs", "lock", "close_on_exec = true", "close_on_exec = false",
            "lock", "killed_release_frees", "a killed release's upload kept the lock"),
  Guard.new("don't pass a lane's lock to other programs", "lock", "close_on_exec = true", "close_on_exec = false",
            "fastlane", "only_the_lane_process", "only the lane's process should have the lock open"),
  Guard.new("lock testflight", "commands", "= exclusively { release(version, upload) }", "= release(version, upload)",
            "lock", "test_testflight_stops_at_once", "to include \"another release command is already running\""),
  Guard.new("lock listing", "commands", "= exclusively { upload_listing }", "= upload_listing",
            "lock", "test_listing_stops_at_once", "to include \"another release command is already running\""),
  Guard.new("lock store", "commands", "= exclusively { prepare(version) }", "= prepare(version)",
            "lock", "test_store_stops_at_once", "to include \"another release command is already running\""),
  Guard.new("lock submit", "commands", "= exclusively { check_and_submit }", "= check_and_submit",
            "lock", "test_submit_stops_at_once", "to include \"another release command is already running\""),
  Guard.new("use unique temporary files", "records", '.#{SecureRandom.hex(8)}.tmp"', '.tmp"',
            "lock", "leaves_other_temporary_files_alone", "another process's temporary file was used"),

  # ---- Builds and uploads left running ----
  Guard.new("refuse to start during a leftover archive", "commands", "@leftovers.check!\n", "\n",
            "leftovers", "killed_while_archiving", "the second release should have been refused"),
  Guard.new("refuse to start during a leftover upload", "commands", "@leftovers.check!\n", "\n",
            "leftovers", "killed_while_uploading", "the second release should have been refused"),
  Guard.new("find leftovers from other worktrees", "repository", "\"--git-common-dir\"", "\"--git-dir\"",
            "leftovers", "in_another_worktree", "the second release should have been refused"),
  Guard.new("record archives", "builder", '@leftovers.recorded(
        "archiving v#{record.version}",', "Array.[](", "leftovers", "killed_while_archiving",
            "the second release should have been refused"),
  Guard.new("record uploads", "builder", '@leftovers.recorded(
          "uploading v#{record.version}",', "Array.[](", "leftovers", "killed_while_uploading",
            "the second release should have been refused"),
  Guard.new("record test runs", "commands", '@leftovers.recorded("running the tests", ', "Array.[](",
            "leftovers", "killed_while_testing", "the second release should have been refused"),
  Guard.new("record the build, not heavy", "builder", '@ctx.run_logged(log, *@ctx.heavy(*@leftovers.recorded(
        "archiving v#{record.version}",
        "xcodebuild",', '@ctx.run_logged(log, *@leftovers.recorded("archiving v#{record.version}", *@ctx.heavy(
        "xcodebuild",', "leftovers", "heavy_is_stopped_too", "the second release should have been refused"),
  Guard.new("don't mistake a reused process ID", "leftovers", 'seen.started == record["started"]', "true",
            "leftovers", "reused_process_id", "a reused process ID blocked the release"),
  Guard.new("don't start after the release has ended", "leftovers", "unless release_running?(release_pid, release_started)",
            "if false", "leftovers", "still_waiting_never_starts", "it started after its release had ended"),
  Guard.new("notice a release's reused process ID", "leftovers", "!seen.ending? && seen.started == started", "!seen.ending?",
            "leftovers", "only_starts_for_the_same_release", "it started for a different process"),
  Guard.new("treat an exiting release as ended", "leftovers", "state.match?(/[ZE]/)", 'state.start_with?("Z")',
            "leftovers", "release_that_is_exiting", "an exiting release counted as running"),
  Guard.new("save the record before checking the release", "leftovers",
            'save("pid" => Process.pid, "started" => own_start, "work" => work)
      unless release_running?(release_pid, release_started)',
            'running = release_running?(release_pid, release_started)
      save("pid" => Process.pid, "started" => own_start, "work" => work)
      unless running', "leftovers", "saved_before_checking", "the record must be saved first"),
  Guard.new("compare times in one time zone and language", "leftovers", '{ "LC_ALL" => "C", "TZ" => "UTC" }', "{}",
            "leftovers", "time_zone_or_language", "the start time changed"),
  Guard.new("refuse if a leftover record can't be read", "leftovers", "rescue JSON::ParserError, SystemCallError, IOError\n",
            "rescue JSON::ParserError, SystemCallError, IOError\n      return { \"pid\" => 0 }\n",
            "leftovers", "record_that_cannot_be_read",
            "should have been refused"),
  Guard.new("explain a file error with a leftover record", "leftovers", ", SystemCallError, IOError\n", "\n",
            "leftovers", "file_error_stops_it_reading",
            "a file error needs the clear message"),
  Guard.new("refuse if the records folder can't be listed", "leftovers", "record_files.each do",
            'Dir[File.join(@folder, "*.json")].each do', "leftovers", "records_folder_cannot_be_listed",
            "a folder that can't be listed was treated as empty"),
  Guard.new("refuse if ps fails", "leftovers",
            'raise Error, "couldn\'t check whether process #{pid} is running, so nothing was started"', "nil",
            "leftovers", "ps_fails", "expected but nothing was raised"),

  # ---- No duplicate builds ----
  Guard.new("reuse only the same commit's build", "records", "commit == other_commit && state != \"rejected\"",
            "state != \"rejected\"", "testflight", "different_commit_never_reuses",
            "each commit needs its own build"),
  Guard.new("ask Apple before uploading again", "builder", 'if record.state == "uploading" && find_build.call(record)',
            "if false", "testflight", "response_was_lost",
            "the build was uploaded again"),
  Guard.new("finish a release before starting another", "commands", "if requested && requested != record.version",
            "if false", "testflight", "blocks_another_version",
            "another version of the same commit was released"),
  Guard.new("refuse builds from unknown commits", "commands",
            'if (saved.nil? || saved.state == "new") && !store.builds(version: version).empty?', "if false",
            "store", "unknown_commit",
            "should have been refused: nothing here to show which commit"),

  # ---- store can't submit, and asks before changing anything ----
  Guard.new("store can't send submission requests", "apple_api",
            "unless method == \"GET\" || @allowed.any? { |verb, pattern| verb == method && pattern.match?(path) }",
            "if false", "checks", "each_mode_can_make_only",
            "prepare can send PATCH /v1/reviewSubmissions/s1"),
  Guard.new("store uses the mode that can't submit", "commands", "store = store(key, :prepare)\n      store.check_locale!",
            "store = store(key, :submit)\n      store.check_locale!", "store", "mode_that_cannot_submit",
            "store used a mode that can do more"),
  Guard.new("Fastlane never submits", "listing_upload", "submit_for_review: false", "submit_for_review: true",
            "store", "prepares_everything_and_never_submits",
            "Fastlane must not submit"),
  Guard.new("release manually", "listing_upload", "automatic_release: false", "automatic_release: true",
            "store", "prepares_everything_and_never_submits",
            "the release must be manual"),
  Guard.new("ask before changing anything", "context", 'unless ask("#{question} Type yes to continue: ") == "yes"',
            "if false", "store", "anything_but_yes",
            "should have been refused: stopped; nothing more was changed"),
  Guard.new("need a terminal for store", "commands", '@ctx.require_terminal!("release:store")', "", "store", "refuses_without_a_terminal",
            "to include \"release:store needs a person at a terminal\""),
  Guard.new("check the language", "app_store", "return if primary_locale == @listing.locale", "return",
            "store", "wrong_language",
            "should have been refused: the listing files are en-US"),
  Guard.new("notice listing edits", "listing_upload", "unless same?(plan, now)", "if false", "store", "listing_changes_after",
            "should have stopped instead of replacing the listing edit"),
  Guard.new("notice review detail edits", "commands", "unless expected.include?(fingerprint(store, version))",
            "if false", "store", "test_stops_if_the_review_details_change_after",
            "should have stopped instead of replacing the edit"),
  Guard.new("notice cleared review details", "commands", "plan.version ? [review_before] : [review_before, nil]",
            "[review_before, nil]", "store", "test_stops_if_the_review_details_are_cleared",
            "should have stopped instead of replacing the edit"),
  Guard.new("notice added review details", "commands", "unless expected.include?(fingerprint(store, version))",
            "unless expected.include?(nil) || expected.include?(fingerprint(store, version))",
            "store", "review_details_are_added_after", "should have stopped instead of replacing the edit"),
  Guard.new("allow no review details on a new version", "commands", "plan.version ? [review_before] : [review_before, nil]",
            "[review_before]", "store", "created_in_this_run_can_start_with_no", "the review details changed in App Store Connect"),
  Guard.new("check a new version's review details", "commands", "unless expected.include?(fingerprint(store, version))",
            "unless expected.include?(nil) || expected.include?(fingerprint(store, version))",
            "store", "created_in_this_run_has_other", "should have stopped instead of replacing the edit"),
  Guard.new("keep review attachments", "listing_upload",
            "return unless (@store.review_detail(version) || {})[:attachments].to_i.positive?", "return",
            "store", "review_attachment",
            "should have been refused: Fastlane would delete it"),

  # ---- submit ----
  Guard.new("need a terminal for submit", "commands", '@ctx.require_terminal!("release:submit")', "",
            "submit", "refuses_without_a_terminal",
            "should have been refused: release:submit needs a person"),
  Guard.new("type the exact version", "commands", "unless typed == number", "if false", "submit", "version_must_be_typed",
            "should have been refused: doesn't match 1.0.0"),
  Guard.new("confirm every manual item", "commands", 'next if @ctx.ask("Done: #{item}? Type yes or no: ") == "yes"',
            'next if @ctx.ask("Done: #{item}? Type yes or no: ")', "submit", "every_manual_item",
            "to include \"not submitted, because this isn't done\""),
  Guard.new("refuse while there are problems", "commands", "unless target.problems.empty?", "if false",
            "submit", "refuses_anything_that_is_not_ready",
            "should have been refused: release type is AFTER_APPROVAL"),
  Guard.new("don't answer export compliance", "commands",
            "      if build.encryption.nil?\n        found <<", "      if false\n        found <<",
            "submit", "refuses_anything_that_is_not_ready",
            "should have been refused: Jeff must answer it"),
  Guard.new("check again before submitting", "commands", "unless examine(store) == target", "if false",
            "submit", "stops_if_anything_changes",
            "should have been refused: something changed in App Store Connect or git"),
  Guard.new("refuse extra items in the draft", "commands", "unless target.drafts.values.all? { |items| (items - target.items).empty? }",
            "if false", "submit", "draft_with_anything_else",
            "to include \"something else in it\""),
  Guard.new("refuse a purchase in the draft", "commands", "unless target.drafts.values.all? { |items| (items - target.items).empty? }",
            "if false", "submit", "draft_with_a_purchase",
            "to include \"something else in it\""),
  Guard.new("never add a purchase", "app_store", 'appStoreVersion: { data: { type: "appStoreVersions", id: id } }',
            'inAppPurchaseVersion: { data: { type: "inAppPurchaseVersions", id: id } }',
            "submit", "submits_only_the_app_version", "only the app version may be added"),
  Guard.new("check the draft just before submitting", "commands", "unless store.submission_items(draft).sort == target.items.sort",
            "if false", "submit", "purchase_added_at_the_last_moment", "a draft with a purchase in it was submitted"),

  # ---- Private details ----
  Guard.new("hide Apple's longer errors", "apple_api", '[error["code"], error.dig("source", "pointer")]',
            '[error["code"], error["detail"]]', "store", "failing_at_review_details",
            "private value 0 was shown"),
  Guard.new("hide unexpected errors", "guard", "unexpected \#{error.class} at", "unexpected \#{error.message} at",
            "checks", "unexpected_errors",
            "private value 2 was shown"),
  Guard.new("hide text that isn't valid JSON", "private_details", '"#{reference} is not valid JSON", cause',
            '"#{reference} is not valid JSON: #{text}", cause', "store", "broken_items",
            "private value 6 was shown"),
  Guard.new("delete the key file", "private_details", 'Dir.mktmpdir("snapsiphon-asc") do |folder|',
            'Dir.mktmpdir("snapsiphon-asc").then do |folder|', "testflight", "key_file_is_private",
            "the key file wasn't deleted"),
  Guard.new("hide key IDs in the upload log", "builder", "hide: [key[:key_id], key[:issuer_id]]", "hide: []",
            "testflight", "upload_log_hides",
            "to not include \"ZQKEYID777\""),
  Guard.new("turn off Fastlane's request log", "fastlane_support", "Spaceship::Client.prepend(NoRequestLog)", "",
            "fastlane", "stops_fastlane_saving",
            "to not include \"zqRequestSecret\""),
  Guard.new("refuse leftover placeholders", "review_notes", "if filled.match?(PLACEHOLDER)", "if false",
            "store", "incomplete_or_unsafe",
            "should have been refused: still have a placeholder"),
  Guard.new("need hard-to-guess folder names", "private_details",
            "return if names.uniq.size == 3 && names.all? { |name| name.match?(/\\A[A-Za-z0-9_-]{16,}\\z/) }", "return",
            "store", "incomplete_or_unsafe",
            "should have been refused: must be different, random and at least 16 characters"),
  Guard.new("check the phone number", "private_details", 'return number if number.match?(/\A\+\d{8,15}\z/)', "return number",
            "store", "bad_phone_numbers",
            "should have been refused: op://Private/SnapSiphon App Review/notesPlain: phone_number"),
  Guard.new("hide a bad phone number", "private_details", "phone_number must be + and", 'phone_number must be #{text} + and',
            "store", "bad_phone_numbers",
            "the bad phone_number was shown"),
  Guard.new("send the phone number that was checked", "private_details",
            'item["phone_number"] = clean_phone(item["phone_number"])', 'clean_phone(item["phone_number"])',
            "store", "exactly_as_it_was_checked",
            "Actual: \"+1 (555)"),
  Guard.new("check the email address", "private_details", "check_email(item[\"email_address\"].strip)", "",
            "store", "bad_email_addresses",
            "should have been refused: op://Private/SnapSiphon App Review/notesPlain: email_address"),
  Guard.new("hide a bad email address", "private_details", "email_address must be one", 'email_address must be #{text} one',
            "store", "bad_email_addresses",
            "the bad email_address was shown"),
  Guard.new("find server paths", "private_scan", '"a server path" => [SERVER_PATH]', '"a server path" => []',
            "checks", "finds_server_paths",
            "to include \"looks like a server path\""),
  Guard.new("find local server names", "private_scan", '"a private server name" => local_patterns }',
            '"a private server name" => [] }', "checks", "finds_local_names",
            "to include \"notes.txt:2: looks like a private server name\""),
  Guard.new("find server details in staged changes", "private_scan", 'scan_file(git("show", ":#{path}"), path)',
            'scan(git("show", ":#{path}"), path)', "checks", "finds_local_names",
            "-[\"notes.txt:1: looks like a private server name (staged)\"]"),
  Guard.new("mention a missing local file", "private_scan", "return [] unless local_patterns.empty?", "return []",
            "checks", "missing_or_empty_local_file",
            "to include \"NOTE  private server names weren't checked"),
  Guard.new("scan unpushed commits after a squash", "private_scan", "working_files + staged_files + unpushed_commits",
            "working_files + staged_files", "checks", "squashed_commit_is_still",
            "to include \"notes.txt:1: looks like an age secret key (in unpushed commit"),
  Guard.new("scan unpushed commits", "private_scan", "working_files + staged_files + unpushed_commits",
            "working_files + staged_files", "checks", "unpushed_commits",
            "looks like an age secret key \\(in unpushed commit"),
  Guard.new("scan staged files", "private_scan", "working_files + staged_files + unpushed_commits",
            "working_files + unpushed_commits", "checks", "staged_text",
            "-[\"notes.txt:1: looks like an age secret key (staged)\"]"),

  # ---- Listing and screenshots ----
  Guard.new("check text limits", "listing", "size > field.limit", "false", "checks", "limits_placeholders",
            "to include \"subtitle.txt is 31 characters; the limit is 30\""),
  Guard.new("find placeholders", "listing", "read(file).match?(PLACEHOLDER)", "false", "checks", "limits_placeholders",
            "to include \"still has a placeholder\""),
  Guard.new("notice old screenshots", "screenshots", 'if lock["source"] != fingerprint', "if false",
            "checks", "current_screenshots_pass",
            "to include \"the app or captions changed after the screenshots were taken\"")
].freeze

def copy_to(folder)
  COPIED.each { |path| FileUtils.cp_r(File.join(ROOT, path), File.join(folder, path)) }
end

# Returns the results of the guard's tests, and everything they printed.
def run_tests(folder, guard)
  saved = File.join(folder, "results.json")
  FileUtils.rm_f(saved)
  out, = Open3.capture2e({ "SAVE_RESULTS_TO" => saved }, "ruby", "-r", "./tools/release/test/save_results.rb",
                         "tools/release/test/#{guard.suite}_test.rb", "-n", "/#{guard.test}/", chdir: folder)
  [File.exist?(saved) ? JSON.parse(File.read(saved)) : [], out]
end

# Returns why this isn't the expected failure, or nil if it is. A Ruby error
# caused by the change isn't proof that the test checks the protection.
def unexpected(result, guard)
  failures = result["failures"]
  return "NOT NOTICED: the test still passes without it" if failures.empty?

  # A Ruby error hidden inside a command is a second failure. See ReleaseTest#teardown.
  message = failures.map { |failure| "#{failure['kind']}: #{failure['message']}" }.join("\n")
  return "it wasn't just one failed check:\n#{message}" unless failures.map { |failure| failure["kind"] } == ["Failure"]
  return "the wrong check failed. Expected #{guard.expected.inspect}, but got:\n#{message}" unless message.include?(guard.expected)
end

# Returns what went wrong, or nil if the right check noticed.
def check(guard)
  Dir.mktmpdir("release-guard") do |folder|
    copy_to(folder)
    results, out = run_tests(folder, guard)
    return "it needs exactly one test, but #{results.size} ran:\n#{out[-600..] || out}" unless results.size == 1
    return "its test doesn't pass to begin with:\n#{out}" unless results.first["failures"].empty?

    file = File.join(folder, "tools/release/lib/#{guard.file}.rb")
    source = File.read(file)
    return "its code appears #{source.scan(guard.from).size} times, not once" unless source.scan(guard.from).size == 1

    File.write(file, source.sub(guard.from) { guard.to })
    _, _, syntax = Open3.capture3("ruby", "-c", file)
    return "removing it broke the Ruby syntax" unless syntax.success?

    results, out = run_tests(folder, guard)
    return "the test didn't run:\n#{out[-600..] || out}" unless results.size == 1

    unexpected(results.first, guard)
  end
end

only = ARGV.first
guards = only ? GUARDS.select { |guard| guard.name.include?(only) } : GUARDS
queue = Queue.new
guards.each { |guard| queue << guard }
failures = []
workers = Array.new(3) do
  Thread.new do
    while (guard = begin queue.pop(true) rescue nil end)
      problem = check(guard)
      failures << guard.name if problem
      puts "#{problem ? '✗' : '✓'} #{guard.name}#{": #{problem}" if problem}"
      $stdout.flush
    end
  end
end
workers.each(&:join)
puts "\n#{guards.size - failures.size} of #{guards.size} protections are covered: without each one, the right check fails."
exit(failures.empty?)
