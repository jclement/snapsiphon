# Temporary App Review storage

Jeff chose a separate nanos3, reached through Cloudflare, on 2026-11-30. **It went online on 2026-11-30 and is due to be removed on 2026-12-30.** Setup and day-to-day steps are in the review server's private README. This repository is public, so don't add details here about the server or how it's set up.

It has no connection to Jeff's real backups. Never use his live nanos3 for review.

## Setup

| Setting | Value |
|---|---|
| Endpoint | `snapsiphon-review.straybits.ca` |
| Region, addressing | `us-east-1`, path-style on |
| Bucket | `review` |
| Folder | A new random name for each submission, plus two spares. Keep them only in the 1Password item (see [RELEASING.md](../../RELEASING.md)). **Never use numbered or guessable names, and never put a real one in this repository** |
| Server | nanos3, kept on one tested version. The private README says which |
| Limits | Append-only, 2 GB, unfinished uploads removed after 1 day |
| Key | Append-only, for this bucket only. Copy it only into the **SnapSiphon App Review** item in 1Password. `release:store` sends it to App Store Connect |

- **The bucket must not be called `snapsiphon-review`.** nanos3 uses a hostname's first label as the bucket if one has that name. Path-style requests then go wrong, and listing fails.
- **The admin dashboard isn't public.** Only the bucket and `/healthz` can be reached.
- **Cloudflare's Free and Pro plans allow 100 MB per request.** Use a build that sends files over 64 MiB in parts (1.0 or later). 0.2.6 doesn't.
- Don't add Cloudflare Access, challenges, caching or a Host header override. They would break the app's requests.
- Anyone with the key can fill the bucket or download its encrypted files, and all reviewers share it. Never use personal photos for our own tests, and ask reviewers to use a test library.
- If a reviewer reinstalls the app or changes phones, they need a new folder. The notes include two spare folder names.

## Tested privately on 2026-11-30

These used signed requests, without Cloudflare: upload, download, list, refused overwrite (403, or 412 with `If-None-Match`), refused delete, wrong and missing signatures, and a small one-part multipart upload. Completing it again returned `NoSuchUpload`. Admin, metrics, other buckets and several attempts to get around the block were refused. Small files from these checks are still in the bucket.

## Tested through Cloudflare on 2026-11-30

Signed requests to the public address, sent from the review server: upload, download, HEAD (with Content-Length), list, refused overwrites and deletes, and bad or missing signatures. A 65 MiB upload in two parts (64 MiB and 1 MiB) downloaded with every byte intact, and completing it again returned `NoSuchUpload`. A 110 MB single request got a 413 and wasn't stored. `/admin`, its API and `/metrics` return 404, and attempts to get around the admin block failed. The download wasn't cached (`DYNAMIC`). About 66 MB of the 2 GB is now used by these checks.

**Not tested:** the app itself, a phone on mobile data, uploads with more than two parts, the 2 GB limit, or a restore.

## Before submitting

1. Check again that `/healthz` returns 200, and that `/admin` and `/metrics` return 404.
2. With the exact release build, on mobile data with Tailscale and any VPN off: set up storage, back up, verify, then back up again. Include files just under 64 MiB, between 100 and 268 MB, and over 300 MB.
3. Restore that backup on a clean computer.
4. Test the size limit on a separate copy, not this bucket: append-only storage can't be emptied without resetting it.
5. Set up an uptime check on `/healthz`. While the app is in review, check it, disk space and usage every day. If the review server goes down, the app could be rejected.

## Teardown

- The date is **2026-12-30**, 30 days after the storage went online. It's in the private README. Jeff still needs a reminder for 2026-12-23.
- Remove it sooner once 1.0 is approved and no review or appeal is open. If review is still open on that date, Jeff chooses a new one.
- Follow the private README to remove the server. Remove the key from the review notes and the 1Password item, and check that the hostname no longer works.
- Apple may need working storage for later versions. Use a new server setup and a new key each time.
