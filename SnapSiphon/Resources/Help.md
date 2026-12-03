# SnapSiphon Help

## Why

SnapSiphon exists because of a NAS. A shiny new network-storage box arrived, its photo-backup app was switched on with great optimism, and — let's just say the optimism did not survive the week.

Which forced the actual question: photos are the one dataset that's truly irreplaceable, and the two standard answers are both uncomfortable. Trusting everything to a single vendor alone is a single point of failure with a monthly fee. Syncing my private photo collection in plaintext to somebody else's cloud is a hard nope.

So — *SnapSiphon*:

- Always encrypted **phone-side** (age encryption, multiple keys, obfuscated file names — the bucket never learns what anything is).
- Pushed to **S3-compatible storage you control** — Backblaze B2, Cloudflare R2, MinIO, even a self-hosted box over Tailscale.
- **Soft deletes** that respect append-only buckets: nothing is ever silently destroyed.
- A one-tap **verify** that checks every expected blob is present with the expected size, and queues a repair for any that isn't.
- **Parallel uploads** with actual knobs.
- A **Python restore script** you export from the app and run on any computer — your photos come back with no SnapSiphon required.
- **Backups while the app is open**, with an option to start one when you open it, and a nudge when you haven't backed up in a while.

The rule underneath all of it: your photos should outlive any app, any provider, and any NAS. Including this one.

## Who

SnapSiphon is made by **Straybits Corp** — [straybits.ca](https://straybits.ca).

Source is on [GitHub](https://github.com/jclement/snapsiphon) under the MIT license.

## Encryption

Every photo and video is encrypted **on this device** with [age](https://age-encryption.org) (X25519 key agreement + ChaCha20-Poly1305 in 64 KiB authenticated STREAM chunks), implemented on Apple CryptoKit. Files are encrypted to *all* of your configured recipients at once — a software key, this phone's key, a Secure Enclave (`age1se1…`) or YubiKey (`age1yubikey1…`) — and any one matching secret can decrypt.

Your storage provider only ever sees ciphertext. Output is byte-compatible with the reference `age` tool.

## How your backups are stored

Inside your bucket, under your chosen prefix, lives a **repository**:

- **Blobs** → `objects/ab/<name>` (sharded by the address's first two characters, so filesystem-backed storage and local mirrors never face one giant directory) — every photo/video, encrypted, under a *salted content address*: an HMAC of the file's hash keyed with a secret per-repository salt (stored inside the encrypted checkpoint). Deterministic, so identical files normally share one blob, and a file that finished uploading isn't sent again — but without the salt the name reveals nothing, and no outsider can hash a known photo to probe whether you have it. No extensions either.
- **Checkpoints** → `checkpoints/000001/checkpoint.age` — an encrypted SQLite snapshot of the whole index, starting a *generation*. Each generation is restorable on its own. Restores use the newest one. Generation numbers can skip: if SnapSiphon can't tell whether an earlier upload will still arrive, it starts a newer generation past it, so a late arrival doesn't hide newer changes. After a reload or take-over, the gap can be large, and generation numbers can be longer than six digits. That gap is a very large margin, not a guarantee: a wrong clock, or several reloads or take-overs within minutes of each other, could still let a late upload hide changes. Let one phone finish and stop using the folder before another takes over, and make sure both clocks are correct. Restore scripts exported by version 0.2 or later handle these gaps. Older scripts can't read checkpoints.
- **Journals** → `checkpoints/000001/journal000001.age`, … — append-only encrypted change logs (adds, deletions, purges). Every journal records the hash of its predecessor, so rollback, deletion, or reordering of history is detectable.
- **The bucket is the source of truth** — the app's local database is just a cache and can be rebuilt from the repository at any time (Settings → Repository).
- Blobs upload **before** their journal entry commits: a crash mid-backup strands at most an unreferenced blob, never a phantom journal entry.
- **Deletions** are journaled immediately; blobs are physically removed only by garbage collection — the automatic "Purge deleted backups" toggle or the manual *Clean up now* button — after the grace period (and Object Lock permitting).
- **Integrity**: the repository stores sha256 hashes of both the original file and the ciphertext; restores verify end-to-end. Uploads also carry Content-MD5.
- **Live Photos**: the full-quality still is always backed up; turn on *Live Photo motion clips* (Settings → What to back up) to also store each ~3-second clip as its own encrypted file — enabling it later back-fills clips for everything already backed up. The clip is the original, even for an edited Live Photo. Versions up to 1.0.3 stored an edited Live Photo's edited clip; the next backup adds its original clip, and keeps the edited one in storage.
- **Large files** (over 64 MiB) upload in parts, up to 5 TiB if your storage provider allows it. Providers without multipart uploads are limited to 5 GB per file. If large files fail because your storage can't handle uploads in parts, turn on *Upload large files in one piece* (Settings → Speed & concurrency). Files up to 5 GB are then sent in one go, and sent again in full if interrupted. Some servers and proxies limit upload size. Larger files still use parts. If a large file fails because “an earlier upload of this file couldn't be confirmed as cancelled”, this setting may also help with files up to 5 GB once encrypted. It can't if that upload was started by version 1.0.2 or earlier, or if SnapSiphon may already have asked your storage to finish it. Those have to be cancelled first, unless your storage clearly refuses. Changes apply when a backup starts or resumes. Your iPhone needs free space for a temporary encrypted copy, and more if a stored file has to be checked. If an upload is interrupted, SnapSiphon tries to remove its unfinished parts straight away or during a later backup to the same place. Some access keys, such as append-only ones, don't allow that. The parts then stay in your storage until it expires them; on some providers you need to add a rule that aborts incomplete multipart uploads. On storage that refuses this cleanup, interrupting a large upload can occasionally leave a second copy of that file.

## Verify and repair

**Verify all backups** (Settings → Verify backups) lists your bucket and checks that every backed-up item is there with the expected size. It downloads nothing. It compares sizes, not contents: the restore script checks the contents, using SHA-256.

Anything missing or the wrong size is queued, and the **next backup** repairs it. The original must still be on this phone or in iCloud:

- **If a stored copy exists and this phone holds its secret key**, SnapSiphon downloads that one file, decrypts it, and compares it with your original. A good copy is kept and nothing is uploaded.
- **If the copy is bad, or this phone has only public keys** and so can't check it, SnapSiphon uploads a new one. It replaces the old copy where storage allows.
- **If storage refuses to replace it** (append-only or locked buckets), SnapSiphon stores a good copy under a new name and records that name. The old object stays where it is, and the restore script uses the good copy.

A network error during a check never counts as a bad copy. The item stays flagged until it is repaired, even if the app closes partway through, or it is set aside for a while (by a change to what you back up, say). Identical photos share one stored copy, so once one of them is repaired, the others use the same good copy.

## Exactly one writer per folder

- **Multi-device writing is not supported. Two devices must never back up into the same folder** — give each its own prefix (or bucket). The checks below are safety fuses, not a coordination protocol.
- Pointing a fresh install at a folder that already holds a repository raises a prompt: **take over** (reload the index from the bucket — right after a reinstall or when the old phone is retired), **verify match first** (read-only comparison against the actual Apple Photos library, plus remote blob presence/size checks), or **use a different folder**. Exact PhotoKit IDs are checked first; unique filename + capture-time + media-type metadata provides a best-effort match if IDs changed during migration. Limited Photos access or a Face ID-locked Hidden album can make unmatched results inconclusive.
- If the repository advances unexpectedly, falls behind local history, has a chain gap, or a foreign journal replaces the expected head, backups stop with a hard conflict. **Reload index from repository** (Settings → Repository) can help if no other device uses the folder. It needs this phone's private key. It reads the newest generation and looks one generation back for changes that an older app version let a late upload hide. If an older version already built on an affected backup, it may not find everything. If it can't read something it needs, it stops and leaves this phone's index as it was. **Run a backup after reloading.** That writes a new checkpoint. Until then, restore scripts can't see any recovered changes. Afterwards, scripts exported by version 0.2 or later can. Providers supporting conditional PUTs enforce journal create-once atomically; other providers get best-effort head/read-back checks.
- After taking over on a **new** phone, the repository's history is preserved and nothing re-uploads (identical content is recognized by its address). The new phone's own library is re-indexed alongside; deletion tracking applies only to photos this phone has actually seen.

## What to back up

- **Photos / Videos / Favorites-only** filters, plus **Back up from** — an optional cutoff date: content captured before it is skipped and left out of the progress ring. Handy for testing, or when older content already lives in another backup.
- **Live Photo motion clips** (optional): store each Live Photo's ~3-second clip as its own encrypted file; enabling it back-fills clips for stills already backed up.
- **Hidden album** (optional, off by default): hidden photos are often the most sensitive, so they're excluded unless you opt in. **iOS caveat**: since iOS 16, apps can only see the Hidden album when its Face ID lock is off (Settings → Photos → *Use Face ID*). The practical recipe: turn the lock off, run a backup, turn it back on. Items backed up as hidden are recorded as hidden in the repository, so **re-locking never marks them deleted** — they're simply retained. (A photo hidden *before* it was ever backed up, with the lock on, is invisible to SnapSiphon and looks like a deletion if it was previously visible — tombstoned, grace-protected, and resurrected automatically if it reappears.)
- **Photo access**: with *full* access everything works. Under *limited* access (only selected photos shared), backup works but **deletion tracking is disabled** — an unselected photo is indistinguishable from a deleted one, so nothing is ever tombstoned in that mode.
- **Mass-deletion fuse**: if a huge fraction of the archive suddenly reads as deleted (an iCloud hiccup, a signed-out account), SnapSiphon refuses to record the deletions and says so, instead of tombstoning your whole archive.

## Running backups

- **Backups run while SnapSiphon is open.** Tap **Back Up Now** and keep the app open until it finishes. *Keep screen on* (on by default) stops auto-lock while it uploads. If a backup is interrupted, the next one continues with whatever is left.
- **Auto back up on open** (Settings → Automation, off by default) starts a backup when you open the app, if the last one finished more than 30 minutes ago. You can also touch and hold the app icon and choose **Back Up Now**.
- **Reminders**: optional notification when no backup has finished for N days. Tap it to open the app.
- **SnapSiphon is free.** Your storage provider may charge you for storage.

## Face ID lock

Once configured, the Settings tab locks behind Face ID / passcode, so nobody holding your unlocked phone can quietly redirect the bucket, add their own key, or export the restore script. Revealing the secret key and exporting a with-secrets restore script each require a separate confirmation on top.

## Getting your photos back

**You restore on a computer, not in this app. That is deliberate.** Your photos should never depend on SnapSiphon still existing, so restoring needs no app, no account and nothing from us: just your bucket, your key and standard tools. There are two ways to do it:

1. **Restore script** (Settings → Disaster recovery): one Python file. `python3 restore.py` shows its configuration for review (ENTER to confirm, or pick a number to change a value), reads the newest readable checkpoint, replays the journals, and rebuilds everything with original filenames and SHA-256 integrity checks — including verified resume of existing output files. If part of the backup's history can't be read, it still restores what it can, then lists what was left out and exits with status 3 (1 means some files failed, or it stopped because a download kept failing — run it again). Export it **with secrets baked in** (one file that just works — store it like a password) or **without secrets** (the script prompts for the bucket secret key and X25519 age secret at run time — safe to keep anywhere). Needs the `age` CLI *or* `pip3 install cryptography` (on a Mac, the system `python3` or Homebrew's — a python.org install needs its "Install Certificates.command" run once first). The embedded Python backend supports X25519; hardware/plugin identities require the `age` CLI and their corresponding plugin.
2. **age CLI** anywhere: `age -d -i key.txt file.age` — even the checkpoint is just an age file holding a SQLite database.

**Moving to a new phone?** You can carry on with the same backup: import your secret key, point SnapSiphon at the bucket, and choose *Take over*. This reloads the backup's index so that files already stored aren't uploaded again. It doesn't put photos back on the phone.

## Setting up storage

Any S3-compatible provider works — Backblaze B2, Cloudflare R2, AWS, Wasabi, MinIO, or fully self-hosted with [picos3](https://github.com/jclement/picos3) over Tailscale (compose file in the repo's docs/). The Storage screen has a per-provider cheat sheet for endpoints and regions (paste the endpoint with or without `https://` — it's cleaned up on save; a bucket name containing a dot needs path-style addressing on AWS and Wasabi). What makes a *great* bucket:

- **Append-only key** — SnapSiphon only needs read/write/list for backups. Delete permission is used only by garbage collection — version deletion on versioned buckets, ordinary object deletion on unversioned ones. A key that cannot delete means malware or a stolen phone cannot physically erase the archive; cleanup reports “blocked” until retention expires or you deliberately use a fuller key.
- **Object Lock / retention** (B2) — makes objects immutable until the lock expires. Tamper-proof, even with delete rights.
- **Keep all versions, no lifecycle expiry** — this is a forever archive; nothing should age out on its own.
- **One bucket, one key** — scope the application key to just this bucket.

## Credits

- [age encryption](https://age-encryption.org) — format by Filippo Valsorda (C2SP spec).
- Apple CryptoKit, PhotoKit, SwiftUI.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (build tooling).

No third-party code is bundled in the app — the crypto, S3 client, and storage layer are implemented directly on Apple frameworks so every byte is auditable in the repo.
