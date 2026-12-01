# SnapSiphon

Encrypted iPhone photo & video backup to your own S3-compatible storage.
Polished and nerdy. Your keys, your bucket, zero trust in the provider.

<p align="center"><em>age encryption · Backblaze B2 / Cloudflare R2 · SwiftUI</em></p>

## What it does

SnapSiphon walks your photo library, encrypts every original **on-device** with
[age](https://age-encryption.org), and uploads the ciphertext to an
S3-compatible bucket you control. The storage provider never sees a decrypted
byte — or a filename, or even a recognizable content hash: blobs are named by
a **salted content address** (HMAC of the file's hash, keyed with a secret
per-repository salt), and an encrypted checkpoint + journal repository maps
them back. Deterministic for dedup and idempotent uploads; opaque to outsiders.

- **End-to-end encryption with age.** Paste an `age1…` public key you already
  own (SnapSiphon can then *encrypt but never decrypt* — the safest mode), or
  generate a fresh X25519 pair on-device. The implementation is native
  CryptoKit and is **byte-compatible with the reference `age` tool**: you can
  restore anywhere with `age -d -i key.txt photo.age`.
- **Bring your own bucket.** One generic S3 form that works with **Backblaze
  B2**, **Cloudflare R2**, AWS, Wasabi, MinIO, or self-hosted — with an
  in-app per-provider cheat sheet for endpoints/regions. Requests are signed
  with AWS Signature V4; credentials live only in the iOS Keychain.
- **The bucket is the source of truth.** The repository layout is
  `objects/ab/<salted-content-address>` for blobs (sharded, filesystem-friendly) plus `checkpoints/NNNNNN/` generations, each
  holding an encrypted SQLite snapshot (`checkpoint.age`) and append-only
  encrypted journals of every change (adds, deletions, purges). Journals chain
  by ciphertext hash (tamper-evident), blobs upload **before** their journal
  entry commits (a crash strands only an ignorable orphan), and the phone's
  SQLite is just a rebuildable cache. Every scan walks the whole library once
  (cheap PhotoKit properties only, no resource lookups) against a single
  known-identifier set — no incremental mark that can fall behind a widened
  filter or an iCloud backfill.
- **One writer per folder.** Multi-device writing to one repository is not
  supported. Attaching to an existing folder requires an explicit choice
  (take over / verify match / new folder), while unexpected advances, gaps,
  rollbacks, or replaced metadata trigger a hard conflict. Those checks are
  safety fuses, not a coordination protocol; every active device gets its own
  prefix or bucket.
- **Protection against late requests.** Recovery starts from the newest
  generation, so a request that lands long after the app gave up on it could
  hide newer changes. Only one metadata write may be outstanding. Its exact
  bytes are saved first, and nothing else is written until it's confirmed or
  those same bytes are re-sent. If that's impossible (a reset, reload, change
  of destination or damaged saved copy), the next write is a full checkpoint
  that skips a generation and goes past anything this install tried to write.
  After a reload or take-over, it also goes past what an earlier install may
  have tried, using the newest generation and the clock. That's a very large
  margin, not a guarantee: wrong clocks, or several reloads or take-overs
  within minutes of each other, can defeat it. Generation numbers can
  therefore have large gaps and be longer than six digits. Restore scripts
  exported by 0.2 or later handle both. Earlier ones use another format and
  can't read checkpoints. Reload looks for changes hidden by older app
  versions only one generation back. See `ChainPlan`, `TakeOverMargin` and
  `RepositoryReplay`.
- **Repairs don't hide photos.** While a stored photo is being repaired,
  checkpoints list it as it was last stored, so restore scripts still try it
  and report an error if its file is missing.
- **Plaintext is only used while unlocked.** Exported originals and other
  plaintext work files can't be used while the phone is locked, so no new
  photo can be prepared then. Work files that are always encrypted can be used
  after the first unlock. See `WorkFolders`.
- **Lots of knobs — all enforced.** Photos/videos/favorites filters,
  parallel-upload count, **mid-stream speed limit** (a throttled bound-stream
  body, not just a per-file average), **Wi-Fi-only** and **pause-on-low-battery**
  (the run loop parks on a closed gate and resumes automatically), and
  keep-screen-on. Uploads HEAD-skip blobs that already exist (dedup + crash
  recovery) with no knob to remember.
- **Multiple recipients, incl. hardware keys.** Encrypts to every recipient at
  once (any one decrypts). Native X25519 (`age1…`) plus **Secure Enclave**
  (`age1se1…`) and **YubiKey** (`age1yubikey1…`) plugin recipients via the
  `piv-p256` stanza — implemented in CryptoKit, so no plugin binary or hardware
  is needed to *encrypt*; only the hardware can decrypt.
- **Forever archive with safe deletes.** No retention/expiry — backups are kept
  indefinitely. Purging is off by default (pure append-only). A photo deleted
  on-device is always **journaled as a tombstone**; its blob is physically freed
  only if purging is on (or via the manual *Clean up now* garbage collection),
  after a **grace period** and once Object Lock retention expires. Photos that
  reappear within the window are **resurrected** — an accidental iCloud wipe
  can't cascade into the bucket.
- **Restore on any computer, without the app.** This is a deliberate feature:
  your photos never depend on SnapSiphon still existing. A generated single-file
  Python script (secrets baked in, or prompted for when it runs) uses the newest
  readable checkpoint and journals, verifies each restored or resumed file's
  SHA-256, and needs no SnapSiphon or S3 SDK. Even the checkpoint is just an age
  file holding SQLite.
- **Egress-free verification.** One tap lists the bucket's blobs and checks
  every backup exists at the expected size — ~10 requests per 10k objects,
  zero downloads.
- **Repair that never relies on overwriting.** The next backup repairs anything
  Verify flags. If this phone holds its secret key, it first downloads and
  decrypts the flagged blob, and keeps it if the content is right. Otherwise it
  replaces the blob where storage allows, or stores a good copy under a new name
  where it doesn't (append-only or locked buckets). Restores use the recorded
  name.
- **Free.** Backups run while the app is open. They can start when you open
  it or from a home-screen quick action, and optional notifications remind you
  after N days without one.
- **Scoped + locked.** An optional "back up from" cutoff date bounds what's
  in scope (and the progress ring); the Settings tab sits behind a Face ID
  gate so nobody can quietly redirect the bucket or add a key.
- **Detailed progress & stats.** A live dashboard: dual-ring (file-count
  progress + stored-bytes-by-type), per-stream upload bars, live gauges
  (speed / ETA / last-backup), and a running activity log.
- **Accessible.** Labelled for VoiceOver, follows Dynamic Type up to the
  accessibility sizes, and respects Reduce Motion.

iPhone only, iOS 17 or later.
[Privacy policy](https://www.straybits.ca/snapsiphon/privacy) ·
[Support](https://www.straybits.ca/snapsiphon/support)

## Architecture

| Area | Files | Notes |
|------|-------|-------|
| Crypto | `Crypto/Age.swift`, `Bech32.swift`, `AgeKeyManager.swift` | Native age v1 (X25519 + ChaCha20-Poly1305 STREAM), Keychain-backed keys |
| Storage | `Storage/SigV4.swift`, `S3Client.swift`, `S3CredentialStore.swift` | SigV4 signing, streaming `URLSession` uploads, `UNSIGNED-PAYLOAD` |
| Repository | `Repo/Repository.swift` | Bucket format: naming, journal model, chain hashing, age-encrypted encode/decode |
| Index | `Index/SQLiteDatabase.swift`, `BackupIndex.swift` | libsqlite3 (WAL), serialized — a cache of the repository |
| Photos | `Photos/PhotoLibrary.swift` | PhotoKit auth + original-resource export |
| Engine | `Engine/BackupEngine.swift`, `AssetProcessor.swift`, `ConditionsMonitor.swift`, `ThroughputMeter.swift` | Orchestration, bounded concurrency, network/battery gates, throttling |
| UI | `UI/*`, `App/*` | SwiftUI, dark "polished and nerdy" theme; Help rendered from bundled markdown |

## Data flow per asset

```
PhotoKit original ─▶ temp file ─▶ sha256 ─▶ HEAD objects/<addr>? ──▶ skip (dedup)
                                    │              │miss
                                    ▼              ▼
                          salted content addr   age.Encryptor ─▶ *.age ─▶ SigV4 PUT
                                                                             │
                                     BackupIndex (SQLite cache) ◀────────────┘
                                                │  every ~25 changes / end of run
                                                ▼
                     journal NNNNNN.age ─▶ bucket (chained, append-only)
                                 └─ every ~20 journals: checkpoint.age (snapshot)
```

Everything streams through temp files in 64 KiB chunks, so a 4K video never sits
in memory in the clear — and the bucket, not the phone, holds the truth.

## Building

Requires Xcode 26+ and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
brew install xcodegen
xcodegen generate
open SnapSiphon.xcodeproj
```

Select a signing team in the target's *Signing & Capabilities* (Photos access
and Keychain work on device; the simulator has no photo originals to export).

The `SnapSiphonTests` scheme target covers age streaming/tamper/multiple
recipients, AWS SigV4 and session tokens, S3 version pagination/XML failures,
grace-period shared-blob safety, SQLite failure surfacing, and restore-script
resume guards. Xcode coverage collection is enabled for the test action.

## Verifying the crypto

The age output is checked against the real tool. With `age`/`age-keygen`
installed you can reproduce the interop test:

```sh
age-keygen -o key.txt                 # note the printed age1… recipient
# encrypt something with SnapSiphon's Age.swift, then:
age -d -i key.txt photo.age > photo   # decrypts byte-for-byte
```

## Security model

- Photos are encrypted **before** they leave the device. The provider stores
  opaque `*.age` blobs.
- In public-key-only mode SnapSiphon holds **no** decryption key — losing the
  phone cannot expose the archive.
- **If you generate a pair, the secret key is the only thing that can restore
  your photos.** Back it up in a password manager. Lose it and the backups are
  unrecoverable — that's the point.

## Status

In TestFlight, not yet on the App Store. See [RELEASING.md](RELEASING.md) for
how releases are tested, built, uploaded, prepared and submitted.

Crypto is verified against the reference toolchain: age output decrypts
byte-for-byte with `age`; multi-recipient files decrypt with any key; and the
`piv-p256` output decrypts on a real **Secure Enclave** via `age-plugin-se`
(YubiKey uses the identical stanza — the user's exact recipient produces the
correct tag). The speed-limit throttle holds its cap (±3%), and the
Content-MD5 matches `openssl`.

`mise run test` also runs real exported restore scripts offline, against
buckets the tests saved (`scripts/check-restore.py`). Each one runs with and
without `--all`, and must restore exactly the files expected and report any
missing ones. Listing and downloading are replaced with local files, so each
script's own listing code is also run on saved listings. It must find every
metadata key in the ones the app accepts, and miss some in the ones it refuses.
This needs `age` or Python's `cryptography` package. A few
buckets record known limits, where the expected result leaves out hidden
changes. `scripts/check-old-restore.sh` runs the 0.2.0 and 0.2.6 scripts on
the same buckets. It needs their git tags, so it isn't part of `mise run check`.

The repository format is exercised end-to-end in a harness: a repo built with
the app's own format code (checkpoint snapshot, chained journals, deletes,
purges, and a dedup twin sharing one blob) restores correctly through the
generated Python script — both decrypt backends, `--all` semantics, integrity
hashes, path-traversal guards, and the tamper-evidence warning. The sync
design has been through a 118-agent adversarial review (six dimensions, every
finding independently attacked before being accepted).

A possible next step is a pluggable backend protocol, so non-S3 targets
(SFTP/Borg/Restic) could sit beside `S3Client`.

## App Store screenshots

```sh
mise run screenshots
```

This builds the Debug app and captures each screen from made-up demo data, using
temporary simulators that it deletes afterwards. It then adds captions, and
saves the final images in `fastlane/screenshots/`. Demo mode (`SNAPSIPHON_DEMO`) is only in
Debug builds for the simulator, so it can't run on a phone. It can't reach the
network, uses a temporary index, and doesn't change saved keys, credentials or
settings. The one exception is adding made-up keys and credentials where there
aren't any.

## App Store copy

The listing text is in [`fastlane/metadata`](fastlane/metadata), and that's the
only copy. [The listing notes](docs/app-store/listing.md) explain it.

## License

MIT — see [LICENSE](LICENSE).
