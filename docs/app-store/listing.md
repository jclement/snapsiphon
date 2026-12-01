# App Store listing

**The text is in [`fastlane/metadata`](../../fastlane/metadata), and that's the only copy.** This page explains it. Change it in those files, then run `mise run release:check` and `mise run release:listing` (Jeff only). See [RELEASING.md](../../RELEASING.md).

The limits are from Apple's [app information](https://developer.apple.com/help/app-store-connect/reference/app-information/app-information) and [platform version information](https://developer.apple.com/help/app-store-connect/reference/app-information/platform-version-information) pages, read on 2026-11-30. `release:check` enforces the ones marked \*. We didn't look up Apple's URL limits; the check uses 255 characters.

| Field | File | Limit |
|---|---|---|
| Subtitle | [`subtitle.txt`](../../fastlane/metadata/en-US/subtitle.txt) | 30 characters\* |
| Promotional text | [`promotional_text.txt`](../../fastlane/metadata/en-US/promotional_text.txt) | 170 characters\* |
| Keywords | [`keywords.txt`](../../fastlane/metadata/en-US/keywords.txt) | 100 **bytes**\* |
| Description | [`description.txt`](../../fastlane/metadata/en-US/description.txt) | 4,000 characters\* |
| What's New | [`release_notes.txt`](../../fastlane/metadata/en-US/release_notes.txt) | 4,000 characters\* |
| Privacy, support and marketing URLs | `privacy_url.txt`, `support_url.txt`, `marketing_url.txt` | |
| Copyright | [`copyright.txt`](../../fastlane/metadata/copyright.txt) (App Store Connect adds the ©) | |
| Categories | `primary_category.txt` (Photo & Video, matching `LSApplicationCategoryType`) and `secondary_category.txt` (Utilities) | |
| Age rating | [`age_rating.json`](../../fastlane/age_rating.json), explained in [privacy and age rating answers](privacy-answers.md) | |
| Screenshots | [`fastlane/screenshots`](../../fastlane/screenshots), with captions in [`captions.json`](../../fastlane/captions.json) | 1 to 10 for each size\* |

**Language: `en-US`, confirmed by `release:status` on 2026-12-01.** It's set once, in [`release.json`](../../fastlane/release.json). Uploads stop if it doesn't match the app's primary language. `mise run release:status` shows the real one.

**Name:** set it only in App Store Connect. There's no `name.txt`, so uploads can't change it. The suggested name is `SnapSiphon: Photo Backup` (24 of 30 characters), but nobody has checked whether it's available. If the record already uses `SnapSiphon`, keeping that is fine.

**Copyright:** Straybits Corporation, confirmed by Jeff on 2026-11-30. `LICENSE` matches. The export notes still say "Stray Bits / Jeff Clement" and are being reviewed separately.

**Keywords** leave out the app's name and other companies' names. Apple says not to repeat the app name, and doesn't allow other companies' names. The description names storage providers only to show which ones work with the app.

**Device and price:** iPhone only (the release tools check the built app), and free. Backups run while the app is open.

**Captions must be true.** Don't promise restoring in the app or backups while it's closed, or say that Verify checks the contents of files. Restoring on a computer without the app is a strength.

## What's New

Leave this empty for the first App Store version, because Apple doesn't offer the field until the next one. After that it's required, and `release:listing` and `release:store` stop without it. Write it from the changes that actually shipped. TestFlight's "What to Test" is a separate field, and these tools don't change it.
