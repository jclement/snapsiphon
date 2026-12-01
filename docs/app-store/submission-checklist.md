# App Store submission checklist

The commands are explained in [RELEASING.md](../../RELEASING.md). Work through this in order. **Jeff** means he does the step or explicitly approves it. **Lead** means the snapsiphon lead session. Nothing here gives anyone permission to deploy, upload, spend money or submit. Boxes stay empty until there's proof the step is done.

## 1. Decide

- [ ] **Jeff:** make the [encryption decision](encryption-decision.md), including whether France and the rest of the EU are excluded, and who to ask about the annual report.
- [ ] **Jeff:** confirm the seller name. (The app is free, as Jeff decided on 2026-11-30. The copyright owner is settled: Straybits Corporation.)
- [ ] **Jeff:** run `mise run release:status` (read-only). Check the app name and primary language, then confirm the language in `fastlane/release.json`.
- [ ] **Jeff:** accept any Apple agreement that's waiting, and declare trader status if Apple asks. Because 1.0 is free, it doesn't need the Paid Apps Agreement, tax forms or banking ([why](../../RELEASING.md#what-stays-manual)).
- [x] **Jeff:** chose a separate nanos3 for review storage (2026-11-30). It's online.
- [x] Its removal date is 2026-12-30.

## 2. Finish the release

- [ ] **Lead:** review and merge the release work. Run `mise run check` once on the merged code and save the test counts.
- [ ] **Lead:** check that the website, listing and review notes match the merged app, including large uploads, button names, and that 1.0 is free and backs up while the app is open.
- [ ] **Lead:** check that the app links to `https://www.straybits.ca/snapsiphon/privacy` and `https://www.straybits.ca/snapsiphon/support`, and that the privacy manifest is in the built app.
- [ ] **Lead:** check that the build is iPhone only, has the right icon and permission text, and matches Jeff's encryption decision.
- [ ] **Lead:** after the last app change, run `mise run screenshots`. Look at every image for personal details or secrets, and check that every caption is true. Commit them. For the website, run `mise run screenshots:web`.
- [ ] **Lead:** run `mise run release:test`, `mise run release:test:guards` and `mise run release:scan` on the merged code. Then run `mise run release:check` on `main` and fix every problem.

## 3. Put the Straybits pages online

The pages are in the separate `straybits` repository. **Pushing to its `main` branch publishes the whole Straybits site** through GitHub Actions.

- [ ] **Lead:** review the Straybits branch. Run the site locally, and check the new pages, the home page and Hereish.
- [ ] **Lead, after review:** merge to Straybits `main`, push it, and confirm the GitHub Actions deployment succeeds.
- [ ] **Lead:** on the live site, check that `/snapsiphon`, `/snapsiphon/privacy` and `/snapsiphon/support` on `www.straybits.ca` return 200 and show the right content. Check a missing page, the home page and Hereish too. Use a phone and a computer, and confirm `https://www.straybits.ca/api/challenge` returns JSON.
- [ ] **Jeff:** check that Cloudflare isn't adding Web Analytics or other scripts, and review its error reporting setting (NEL). The privacy policy says Cloudflare may ask browsers to report connection errors.
- [ ] **Jeff:** send a harmless test through the Straybits contact form and confirm it arrives.
- [ ] **Jeff:** read the privacy policy. If it goes live on a different day, update its effective date first.

## 4. Test the build Apple will review

- [ ] **Jeff:** run `mise run release <version>` to upload the build to TestFlight. It also tags and pushes, so don't use it as a test. Use the App Store version number, so that `release:store` can reuse this exact build. If relying on public source code for export rules, follow the advice on when to publish that source.
- [ ] **Jeff:** record the app version, build number and git commit, and confirm Apple has processed the build.
- [ ] **Jeff:** complete the [test plan](test-plan.md) with that exact build, including the full restore on a clean computer. **Don't submit until every required test passes.**

## 5. Set up the review bucket

- [ ] **Jeff:** finish the checks in [review storage](review-bucket.md). The review server, bucket and key are ready. Never use Jeff's live nanos3.
- [ ] **Jeff:** with the TestFlight build on mobile data and any VPN off, follow the [review notes](review-notes.md) from start to finish. Start review with an empty folder.
- [ ] **Jeff:** add the removal date (2026-12-30) to his calendar, with a reminder on 2026-12-23.

## 6. Fill in App Store Connect

- [ ] **Jeff:** create the **SnapSiphon App Review** item in 1Password, with new folder names.
- [ ] **Jeff:** on the tested commit, run `mise run release:store <version>`. Read the summary, and copy anything you need from the current review details before typing yes. It uploads the [listing](listing.md), screenshots, age rating, review contact and [notes](review-notes.md), sets manual release, and reuses the tested build. **It doesn't submit.**
- [ ] **Jeff:** complete [App Privacy](privacy-answers.md), following the live wording, and review it before publishing. Check the uploaded age rating answers and the calculated rating.
- [ ] **Jeff:** answer the encryption questions accurately and save the result. If Apple needs documents, stop until they're approved.
- [ ] **Jeff:** set the price to free and choose the countries, including any countries Apple adds later. Check that manual release is on.
- [ ] **Jeff:** if `release:status` lists a leftover purchase, don't add it to the app version or a draft. `release:submit` never sends one, and stops if it's in the draft.
- [ ] **Jeff:** in App Store Connect, read the finished review notes, and check the contact details, chosen build, listing and every screenshot.

## 7. Submit and release

- [ ] **Jeff:** check the live URLs, review bucket and available space one last time.
- [ ] **Jeff:** run `mise run release:submit`. Check the version, build and commit, confirm each manual item, then type the version. This submits only the app version. Afterwards, check it in App Store Connect.
- [ ] **Lead:** check the website and bucket every day while the app is in review. Jeff approves any replies to Apple. If the build changes, repeat the affected tests and the full restore.
- [ ] **Jeff:** once it's approved, check the countries, then release it.
- [ ] **Jeff:** install the app from the App Store. Check the links and a small backup.
- [ ] **Lead, after review:** once the App Store link works, replace "It's not on the App Store yet" on the Straybits product page with the link, then push to Straybits `main`.

## 8. Clean up

- [ ] **Jeff approves, then Lead or Jeff:** once review is fully closed, remove the bucket and key by the teardown date. Record that it's done.
- [ ] **Jeff:** before February 1, 2027, record the advice on the 2026 annual report and file anything required. Waiting for App Store approval doesn't change that deadline.
