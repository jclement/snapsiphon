# Releasing SnapSiphon

**Only Jeff runs the commands that contact Apple.** `release:check`, `release:scan`, `release:lanes`, the release tests and the screenshot commands are safe for anyone: they don't contact Apple or 1Password.

## Set up once

1. Run `mise install`, then `mise run release:deps`. Install the 1Password CLI (`op`) and turn on its desktop app integration. Sign in to Xcode with the Straybits team's Apple account.
2. Check that **SnapSiphon ASC API Key** is in 1Password (account `adipose.1password.com`, vault `Private`). Hereish uses the same key. Its notes hold JSON with `key_id`, `issuer_id` and `key`. The key needs App Manager access.
3. In the same account and vault, create a Secure Note called **SnapSiphon App Review**. Paste this into its notes and fill in every value **there, never in this repository**:

   ```json
   {
     "first_name": "", "last_name": "", "phone_number": "", "email_address": "",
     "endpoint_host": "", "region": "", "bucket": "", "path_style": "on",
     "folder": "", "spare_folder_1": "", "spare_folder_2": "",
     "access_key_id": "", "secret_access_key": "", "available_until": ""
   }
   ```

   - `phone_number` is `+` and the country code, then the number: 8 to 15 digits in all. Spaces, dots, dashes and brackets are fine. They're removed, and Apple gets the number that was checked. Don't add an extension.
   - `email_address` is one address, with nothing else. `release:store` checks both before it builds or uploads anything. Its errors name the field but never show the value.
   - `path_style` is `on` or `off`. The other storage values are in [review storage](docs/app-store/review-bucket.md).
   - `available_until` is the storage teardown date, such as `2027-01-31`. It must be at least 14 days away.
   - The folder names must be random, all different, and at least 16 characters. Run `openssl rand -hex 12` three times to make them. **Use new ones for each submission.** Don't use numbered or otherwise guessable names.
4. Run `mise run release:status`. It changes nothing. Check the app name and primary language. If the language matches `locale` in `fastlane/release.json`, make sure `localeConfirmed` is `true` there, and commit it if you change it. If not, see [Wrong language](#when-something-fails).
5. Tell `release:scan` which server names must stay private. They can't be listed in this public repository, so put them in a file inside `.git`. It can't be committed, and all of this clone's worktrees share it. Run this, then add the names in the editor and save:

   ```sh
   folder="$(git rev-parse --path-format=absolute --git-common-dir)/snapsiphon-release"
   mkdir -p "$folder" && touch "$folder/private-patterns.txt" && chmod 600 "$folder/private-patterns.txt"
   open -e "$folder/private-patterns.txt"
   ```

   Put one name on each line, at least 4 characters long. They're plain text, and capitals don't matter. Lines starting with `#` are comments. Each clone or Mac needs its own file. Without one, the scan still runs but says it didn't check for these names.
6. Follow the [submission checklist](docs/app-store/submission-checklist.md).

## Release

Start from a clean, up-to-date `main`.

| To do this | Run | What it changes |
|---|---|---|
| Check everything first | `mise run release:check` | Nothing. It lists every problem |
| See what's in App Store Connect | `mise run release:status` | Nothing |
| **Send a build to TestFlight** | `mise run release` (or add a version, like `0.3.0`) | Tests, uploads a build, then tags and pushes |
| **Change the listing** | `mise run release:listing` | Uploads the text, age rating and screenshots, after showing the changes and asking |
| **Prepare an App Store release** | `mise run release:store` (or add a version, like `1.0.0`) | All of the above, plus the review details and chosen build. **Never submits** |
| **Submit it to Apple** | `mise run release:submit` | Sends only the app version to App Review. You confirm each manual item, then type the version |

For a full App Store release:

1. Finish the listing and screenshots **before** making the build you'll test. Committing them later means making a new build.
2. Run `mise run release 1.0.0`, then do the whole [test plan](docs/app-store/test-plan.md) on that TestFlight build.
3. On the same commit, run `mise run release:store`. It reuses the build you tested.
4. Check everything in App Store Connect, then run `mise run release:submit`.
5. After Apple approves it, release it yourself in App Store Connect.

**If a command fails, fix the problem and run the same command again.**

**Release from one Mac and one clone at a time.** `release`, `release:listing`, `release:store` and `release:submit` share a lock, so only one can run at a time across all of a clone's worktrees. **The lock can't protect two Macs or two clones.** Each has its own lock and build records, so two releases could pick different versions or build numbers for the same commit, or overwrite each other's listing changes.

## What stays manual

Before anything is sent, `release:submit` asks you to confirm each item in `fastlane/release.json`:

- **Encryption and App Privacy:** these are legal answers. The tool never gives them. If Apple needs an export compliance answer, it stops and says where to give it. It doesn't change `ITSAppUsesNonExemptEncryption`.
- **Agreements, EU trader status, price (free) and countries.** Some of these have an API, but the tool doesn't use it. They are business decisions, so check them in App Store Connect.
  - **A free app doesn't need the Paid Apps Agreement, tax forms or banking.** Apple says you can ["distribute free apps on the App Store under the Apple Developer Program License Agreement"](https://developer.apple.com/help/app-store-connect/manage-agreements/sign-and-update-agreements), and that the Paid Apps Agreement is needed "to sell your apps on the App Store or offer In-App Purchases". Apple requires [tax forms](https://developer.apple.com/help/app-store-connect/manage-tax-information/provide-tax-information) and [banking](https://developer.apple.com/help/app-store-connect/manage-banking-information/enter-banking-information) "to receive payments", and both need the Paid Apps Agreement first. We read these pages on 2026-11-30. They don't list exactly what a free app can skip, so accept anything App Store Connect says is waiting. The first page also says an out-of-date Paid Apps Agreement can stop you creating new apps. **Don't cancel one that your other apps use.**
  - **Trader status still applies to free apps.** Apple says ["you'll still need to declare a trader status"](https://developer.apple.com/help/app-store-connect/manage-compliance-information/manage-european-union-digital-services-act-trader-requirements) even if you don't distribute in the EU.
- **The age rating:** the tool uploads `fastlane/age_rating.json`, but you check the questions and the calculated rating.
- **Testing on a real iPhone, and checking the review storage.**

**1.0 is free, and only the app version is submitted.** `release:submit` stops if the draft has anything else in it, including a purchase, and checks again just before submitting. If App Store Connect still has an old purchase, `release:status` lists it. **No command changes, submits or deletes a purchase.** Submitting hasn't been tried with Apple yet.

**App name:** change it only in App Store Connect. There's no `name.txt`, so an upload can't change it.

## When something fails

| Problem | What happened | What to do |
|---|---|---|
| A check, test or archive failed | Nothing was uploaded or tagged | Fix it and run the command again. Archive errors are in `build/archive-<version>.log` |
| The upload failed | Nothing was tagged. Apple may still have the build | Wait a few minutes, then run the same command. It checks with Apple and keeps the same build number, so it can't make a duplicate. The log is `build/upload-<version>.log` |
| "another release command is already running" | This command stopped before it did anything | Let the other one finish. To find it, run the `lsof` command in the message. **Stopping it isn't enough:** a build or upload it started can keep running. Wait for that too, or stop it yourself. **Don't delete the lock file**, because that could let two releases run at once |
| "something an earlier release in this clone started is still running" | That release ended, but its tests, build or upload didn't. This command stopped before it did anything, and **it never stops the other process** | Wait for the process ID in the message to finish. If you have to stop it, stop it yourself, **then check Activity Monitor for any `xcodebuild` it left behind**. Then run the same command again. If an upload was stopped, the build may still have reached Apple. The next run checks, and keeps the same build number |
| A release was force-quit or crashed | macOS freed the lock, but its tests, build or upload may still be running | Run the same command again. If it finds one still running, it stops, as explained in the row above. Anything still waiting in `heavy` checks that its release is still running before it starts. **Leftover builds** below explains the limits |
| A record in `running` "can't be read" | The record isn't valid, or a file error (such as permissions) stopped this command reading it. The command stopped, because it can't tell whether a build is still running | Check Activity Monitor for `xcodebuild`. Once it isn't running, delete the file named in the message if it's still there, and run the command again |
| The `running` folder "can't be listed" | This command stopped, because it can't tell whether a build is still running | Check that the path in the message is a folder, and that you have permission to open it and the folders above it. **Don't delete it**, because its records may be for builds that are still running. Then run the command again |
| "isn't finished" | This commit's last release stopped partway | Run the same command with the version it names |
| The listing, review details or build choice failed | The build is uploaded but not tagged. Some listing changes may be saved | Run `release:store` again. It reuses the build and uploads what's still different |
| Apple is still processing the build | The listing is uploaded. The build isn't chosen or tagged by this command yet | Run `release:store` again later |
| Apple rejected the build | If it isn't tagged, it won't be reused | Read Apple's email, fix the problem and run the command again for a new build. If the version is already tagged, use a newer one |
| The push failed | The build is uploaded and tagged on this Mac. Origin has neither the new commits nor the tag | Fix the problem and run the same command. If `main` on origin has moved on, don't force the push. Ask for help with the tag |
| "changed after the summary was shown" or "changed … after you confirmed" | Someone edited App Store Connect or git after the summary, or added, changed or cleared the review details | Check the edits, then run it again to see a new summary. Earlier steps, such as the build upload, may already be done |
| Wrong language | Nothing was uploaded | Set `locale` in `fastlane/release.json`. Rename the language folders in `fastlane/metadata` and `fastlane/screenshots` to match. The images don't need retaking |
| The review details have an attachment | Nothing was uploaded. Fastlane would delete the attachment | Download it and remove it there. Run the command, then add it back |
| A 1Password item can't be read or isn't valid | Nothing was uploaded | Fix the item it names. Errors name fields but never show their values |
| `release:submit` lists problems | Nothing was sent | Fix each one. A step marked "run release:store" means exactly that |
| `release:submit` failed partway | There may be a draft, or it may already be submitted | **Check App Store Connect first.** If it wasn't submitted, run the command again to finish the same draft |
| Private details found | Nothing was uploaded or pushed | Don't push. Replace any exposed key. Removing it in a later commit isn't enough, because a push publishes every commit |

**Backups:** before changing the listing, the tool saves the current text, age rating and any screenshots it will replace in `build/release/backups/` (ignored by git). To undo a text change, copy the old text into `fastlane/metadata` and run `release:listing`. **Review contact details and notes are never backed up, because they're private.** The tool says whether it will add them, replace them or leave them alone. If it will replace them, copy anything you need from App Store Connect before typing yes. If they're added, changed or cleared after that, it stops. The one exception is a version created by that run, which can start empty even if the last version had details.

**Build records** are in `.git/snapsiphon-release/`. They link each build number to its commit and hold no secrets. Don't delete one unless you've checked that build in App Store Connect. The lock file, `release.lock`, is there too. It stays there when nothing is running, so seeing it doesn't mean a release is running. The `running` folder holds the process ID and start time of each test run, build and upload. Records of finished ones are removed the next time a release command starts.

## Listing and screenshots

- **Text:** `fastlane/metadata/` has the only copy. See the [listing notes](docs/app-store/listing.md).
- **Missing or empty files:** Fastlane skips them, so they don't clear anything in App Store Connect. To clear a field, do it there. The checks don't allow a required file to be missing or empty. `release_notes.txt` stays empty for the first version and is required after that.
- **Screenshots:** `mise run screenshots` captures the app and adds captions from `fastlane/captions.json`. **Look at every image**, then commit `fastlane/screenshots/` and `fastlane/screenshots.json` together. `release:check` fails if the app's screens may have changed since.
- **Layout checks:** `mise run screenshots:layouts <folder>` captures large text and a small iPhone. Don't commit these.
- **Website:** `mise run screenshots:web` makes smaller copies, with alt text in `images.json`, in `build/web-screenshots/` (ignored by git).
- **Sizes:** 1320 × 2868 (6.9-inch) and 1206 × 2622 (6.3-inch). Apple's [page](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications/) (read on 2026-11-30) says larger images can be scaled down, but also names the medium Dynamic Island size as required. Using both sizes meets both rules.
- **iPhone Duo:** Apple requires these screenshots from April 2027 for apps built with the iOS 27.1 SDK or later. `release:check` fails from April 1, 2027 if that applies. Apple's 4.6.1 API had no Duo image type, so before then, check the app on a Duo, add those sizes, and update the check and the upload.

## How it works

This doesn't follow our usual rule that pushing a tag starts a release in CI. **This app is archived and signed on this Mac, and a tag means its build has already been uploaded.** Tags don't start anything.

- `tools/release/` runs the checks, builds and App Store Connect requests, using only Ruby's standard library. Each command's Apple client allows only the changes that command needs. `release:store` can't send a submission request.
- **The lock** is a macOS file lock, taken before a command reads a record or chooses a version and held until it finishes. macOS frees it when the command ends, even after a crash. Programs the command starts don't keep it, because some of Xcode's helpers can run for hours. For `release:listing` and `release:store`, Fastlane's own process holds it.
- **Leftover builds:** each test run, archive and upload saves its process ID and start time, then checks that its release is still running before it starts. If that release has ended, it doesn't start. Every command that uses the lock takes it first, then stops if any of those processes are still running, whichever worktree they came from. A process is identified by its ID and its start time in whole seconds. That handles normal ID reuse, but isn't a guarantee: a process with the same ID and the same start second would look like the old one. It doesn't look for other projects' builds, and it never stops any process. **There's also a rare gap:** the check before starting confirms that the release is running, not that it still holds the lock. If `heavy` fails but a delayed start survives, the release can free the lock just before it ends. If another release checks for records before the delayed start saves its own, and the first release is still running when the delayed start checks, both can continue. **This tracks `xcodebuild` itself and `mise run check`, not the programs they start.** If one is stopped but something it started keeps running, the tool can't see that. Fastlane doesn't need a record: it uploads from its own process, which holds the lock.
- **`mise run release:test:guards`** removes one protection at a time. It counts only if one named test fails, on the expected check. Ruby errors and other failures don't count.
- **Fastlane** (pinned in `Gemfile.lock`) uploads only the text and screenshots. Its options and output never get the review details or Apple key. It normally saves every request and reply, including review details, to a temporary file. We turn that off in `fastlane_support.rb`. **When you update Fastlane, run `mise run release:test` and `mise run release:test:guards`.**
- **Private details** come from 1Password when they're needed and stay in memory. The exception is the Apple key: xcodebuild needs it as a file, so it goes in a private temporary file that is then deleted. If the Mac loses power or the command is force-quit, that file can be left behind, so look for `snapsiphon-asc*` in `$TMPDIR`.
- **`mise run release:scan`** looks for keys and review details in files, staged changes and unpushed commits. `mise run release` and `release:check` run the same scan. It finds known patterns, not every possible secret.
- **Server details:** in files and staged changes, the scan also looks for `/docker/` paths and the names in your private file. It doesn't look for these in earlier commits, and **it never checks commit messages**. Before pushing, read the messages too, especially after a squash: git can copy the old ones into the new commit.
- `mise run release --no-upload` only makes an archive. It used to tag and push as well.
- `ASC_KEY_JSON` and `ASC_KEY_JSON_REF` no longer work. The key comes only from 1Password, so it isn't passed to other programs.
