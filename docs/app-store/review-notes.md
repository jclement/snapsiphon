# App Review notes

**The template is [`fastlane/review-notes.txt`](../../fastlane/review-notes.txt), and that's the only copy.** Don't replace its `<PLACEHOLDERS>` in this repository: it's public.

`mise run release:store` (Jeff only) fills them in from the **SnapSiphon App Review** item in 1Password and sends the result straight to App Store Connect, along with the review contact. It doesn't show them, save them to a file or give them to Fastlane. [RELEASING.md](../../RELEASING.md) lists the item's fields, and [review-bucket.md](review-bucket.md) covers the storage.

It stops if:

- a value is missing, or a placeholder is left or isn't recognized
- the filled-in notes are over [4,000 bytes](https://developer.apple.com/help/app-store-connect/reference/app-information/platform-version-information)
- the storage teardown date is less than 14 days away
- the folder names are too short, not all different, or contain anything except letters, numbers, `-` and `_`

SnapSiphon has no login, so the storage key goes in the notes, not in the demo account fields. Those would tell the reviewer to sign in to something. The tool sets "Sign-in required" to off. If App Store Connect asks for a username and password, check its current instructions.

## Before submitting

- Follow these steps on the exact build you're submitting, using a clean install on a real iPhone. If the app's wording has changed, update the template.
- Make sure the storage works, and that the teardown date allows enough time for review.
- Read the finished notes in App Store Connect. `release:submit` also checks them for placeholders.
