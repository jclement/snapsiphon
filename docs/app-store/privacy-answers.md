# App Privacy and age rating answers

Based on the code at `c878d9e`, and updated on 2026-11-30 when 1.0 became free. The answers are the same. Check these again if the release adds a server, SDK, analytics or a new network destination. Apple pages were read on 2026-11-30.

## App Privacy: Data Not Collected

**Do you or your third-party partners collect data from this app? → No.** Tracking: **No.**

Apple defines "collect" as sending data off the device "in a way that allows you and/or your third-party partners to access it" for longer than needed to handle the request ([App privacy details](https://developer.apple.com/app-store/app-privacy-details/)). Simply sending data off the device isn't enough.

| Data | Where it goes | Why it isn't collected |
|---|---|---|
| Photos, videos and the backup index | Encrypted, to storage the user sets up (`BlobStore`, `RepositoryWriter`) | We don't run that storage or have its credentials or keys. The user chooses the provider, so it isn't our partner |
| Storage credentials | The secret key stays in the Keychain. The access key ID and any session token go only to the user's provider (`S3CredentialStore`, `SigV4`) | Never sent to us |
| Secret encryption key | Keychain, unless the user exports it | Never sent to us |
| iOS photo IDs, installation ID and device name | Local index and Keychain where needed, and the encrypted index or history | We can't access them, and they aren't used for tracking |
| Records of unfinished writes and uploads | Only on this phone: the encrypted bytes of at most one unconfirmed index write, its position and hashes, any photos it purges (iOS photo ID, storage name and deletion time), a hash of each storage location used and the highest index position tried there, the last stored details of photos being repaired (the same fields as the index), and the storage key, upload ID, start time, refused-cleanup count and whether the request to finish may have been sent, for unfinished uploads. It keeps up to 200 where that request may have been sent (sometimes slightly more, until the next upload is added) and up to 200 where it wasn't (`Outbox`, `BackupIndex`) | Never sent to us. These records aren't included in backups, but the last stored details of a photo being repaired go in the encrypted index as its normal entry. Upload IDs and keys go only to the user's own storage, and the encrypted bytes are part of the backup index |
| Reminders | Local notifications | There's no push server |
| Analytics, ads and SDKs | None | Only Apple frameworks and our own code |

**Things to know**

- **The review bucket is an exception.** We control it, so we can see a reviewer's encrypted files and connection logs. We don't have their encryption key. It's only for App Review: never offer it to customers, and delete it on time. If we ever provide storage to users, these answers must change.
- **Apple's own reports:** Apple may give us crash reports, TestFlight feedback and reports on downloads. The app has no reporting code, and the privacy policy covers these reports. I didn't find Apple wording that says how they affect this answer. If the form or Apple's current guidance asks about them, follow that.
- **Contact form:** this is on straybits.ca, outside the app. The app should only link to it in the browser. Check the answers again if the form is ever added to the app.
- **Privacy manifest:** this is separate from these answers. The app uses `UserDefaults`, which Apple lists as needing a declared reason, and since May 1, 2024 App Store Connect [hasn't accepted apps that don't declare one](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api). The UI worker has a `PrivacyInfo.xcprivacy` in progress. Check that the final app includes it, with the [reason](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype) for data only the app itself uses, and that it agrees with "no data collected" and "no tracking".

The privacy policy URL is `https://www.straybits.ca/snapsiphon/privacy`. [Guideline 5.1.1(i)](https://developer.apple.com/app-store/review/guidelines/#5.1.1) also requires an easy-to-find link inside the app.

## Age rating: 4+ expected

The answers are in [`fastlane/age_rating.json`](../../fastlane/age_rating.json), and the table below explains them. Field names and types match Apple's API specification 4.6.1. `datingAndRelationships` and `sharedLocation` aren't in Fastlane 2.242.0, so our own tool uploads the age rating. It leaves out the Kids category and rating overrides, so those don't change.

**Jeff should check these in the live form before submitting:**

- **Weapons and violence:** "pew pew mode" (see the table).
- **Social media age restriction** (`socialMediaAgeRestricted`): `false`, because there are no social features. If the form says it doesn't apply, follow the form.
- **Shared location:** `false`. Encrypted originals can contain location data, but the app doesn't share anyone's location with others.

App Store Connect works out the final rating, which can vary by region. These categories come from a summary of Apple's [age rating page](https://developer.apple.com/help/app-store-connect/reference/app-information/age-ratings-values-and-definitions), so follow the live form if its wording is different.

| Section | Answer | Reason |
|---|---|---|
| Parental controls; age assurance | No | The app has neither. The Face ID lock protects settings and isn't a parental control |
| Unrestricted web access | No | No built-in browser. Links should open outside the app |
| User-generated content; social media, including the under-13 question | No (or not applicable) | Users back up their own files privately. They can't publish them or see anyone else's |
| Messaging and chat; advertising | No | Neither is included |
| Shared location | No | The app doesn't use Location Services or share a user's location with others. Encrypted originals can contain location data |
| Profanity or crude humor; horror or fear; alcohol, tobacco or drugs; dating | None | The app has no such content |
| Medical or treatment information; health or wellness | None / No | The app has no such content |
| Mature or suggestive themes; sexual content or nudity, including graphic | None | The app has no such content. It doesn't provide or share users' photos |
| All violence and weapons questions | None | "Pew pew mode" is only optional sound effects, with no weapons or violence shown. Check this answer against the live wording |
| Gambling, simulated gambling, contests and loot boxes | None / No | The app has none of these, and nothing to buy |

Don't put the app in the Kids category.
