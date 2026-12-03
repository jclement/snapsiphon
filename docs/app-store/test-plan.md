# Release test plan

**Not run yet.** This is a plan, not a record of results. Use the exact TestFlight build you plan to submit, on a real iPhone. A simulator or test script doesn't replace these tests. Items marked *Simulator* are also covered by `mise run test:ui`. Run them here anyway.

Items marked *Automated* are also checked by `mise run test:live`: the app's storage code on a simulator against a local nanos3 over HTTPS, with a fault proxy, then the exported restore scripts (see "Live-server tests" in the README). That run doesn't replace any test here. Every item still needs the real iPhone and the clean computer.

Use sample photos and a separate test bucket or folder. Never use Jeff's live nanos3 or his real backup. Don't include keys, credentials, restore scripts or personal photos in test results or screenshots.

## Record

| Item | Result |
|---|---|
| Tester and date | |
| App version, build number and git commit | |
| iPhone model and iOS version | |
| Storage provider and version, upload settings (append-only, versioning, Object Lock) and multipart part size | |
| Restore computer, operating system, Python and decryption tool versions | |
| Pass or fail, and where the results are saved | |

For each test, record **pass**, **fail** or **not run**, with notes. Every test is required unless it's marked optional. If the build changes, repeat the affected tests and the full restore.

## Test files

Choose these before backing up:

- **Regular files:** a HEIC photo, a JPEG and a short video.
- **Live Photo:** one with sound and clear movement. Turn on **Live Photo motion clips** before backing up.
- **Large video:** one that's definitely big enough to use multipart upload in this build, and has several parts. Check the engine's threshold, and confirm from the server log that it used multipart. Also test a video as large as you expect to support. Record both sizes. The result only proves those sizes work.
- **Duplicate:** two separate library items with identical original bytes. Compare their exported originals using SHA-256. Don't assume that **Duplicate** in Photos keeps the bytes the same.
- **Same name:** two different files with the same original filename.
- **iCloud:** an original that's in iCloud but not on the phone.

Keep reference copies of the **unmodified originals** on a separate computer. Include both parts of the Live Photo, and list every file's SHA-256 hash, size and original name. Don't use copies converted or edited during sharing. Keep them away from the restore folder, and never use them to fill in missing restored files. Record how you matched them to the resources in Photos. For this set, use unedited items. Test edited photos separately.

## iPhone checks

### Setup and permissions

- [ ] A clean install creates a key, and it can be saved securely. For a true clean start, use a test phone that has never had the app, because Keychain items may survive deletion.
  - *Simulator:* `mise run test:ui` checks that first launch creates and lists this phone's key, keeps it across relaunch, and shows the secret only after Face ID. Keychain survival after deleting the app needs a real phone.
- [ ] Wrong storage details show a useful error and aren't saved unless the tester chooses **Save anyway**. The correct details pass **Save & Test**. A server without HTTPS doesn't work.
  - *Simulator:* `mise run test:ui` checks a closed localhost port, a refused key and a plain-HTTP server (each shows an error and saves nothing), **Save anyway**, and **Save & Test** against a pretend bucket on 127.0.0.1. A real provider still needs testing here.
- [ ] Full, limited and denied photo access all behave correctly. Limited access doesn't mark unselected photos as deleted.
  - *Simulator:* `mise run test:ui` answers the system alert each way and checks what is scanned (all, only the chosen photo, nothing). Not automated: limited access not marking unselected photos as deleted.
- [ ] Settings locks again when the app goes into the background. Exporting a script with secrets asks for Face ID, Touch ID or the passcode again.
  - *Simulator:* `mise run test:ui` checks both with simulated Face ID, including a failed match.
- [ ] The privacy and support links open the right pages. VoiceOver and larger text work on the main screens. The app fits on the smallest and largest supported iPhone screens.
  - *Simulator:* `mise run test:ui` checks each link's address (without loading it), and every main screen at every text size on the smallest and largest iPhones, with Xcode's accessibility audit. VoiceOver use and the pages themselves stay manual.

### Backup

- [ ] The full test set backs up with no failed files, and **Verify all backups** passes. A second backup doesn't upload the files again.
  - *Partly automated:* `mise run test:live` (simulator against local nanos3), with files instead of Photos: a second backup sends only a HEAD (`LiveUploadTests`). Verify isn't run (see the note under Cleanup).
- [ ] The duplicates are two items in the backup but share one stored file. The server log confirms it was uploaded once.
  - *Automated:* `mise run test:live` (simulator against local nanos3): two items, one object, one PUT in the proxy log (`LiveRepositoryTests`). Files instead of Photos.
- [ ] The Live Photo's photo and motion clip are both backed up. The iCloud original downloads and backs up.
- [ ] Edit a second Live Photo (crop it and trim its clip) before its first backup. The restored clip is the original, untrimmed one, named like `IMG_1234.MOV`, not `FullSizeRender.mov`.
  - *Partly automated:* `PhotoResourceTests` checks which of the resources Photos reports is chosen. Not Photos itself.
- [ ] Upgrading from 1.0.3 with a Live Photo that was edited before 1.0.3 backed it up (and one whose edit was reverted since): the backup first shows **Checking edited Live Photos**, then uploads the original clip, and the restore has the original clip. Pause during that step stops it. A Live Photo outside the backup settings (not a favorite with Favorites only on, say) isn't checked or uploaded. A second backup checks nothing again.
  - *Partly automated:* `OriginalClipsTests`, with Photos stood in for: names first, then hashing, reverted edits, scope, limits per run, pause during a read, no repeats. Not a real upgrade or a real iCloud download.
- [ ] At the end of a backup, the dashboard shows **SAVING** (Recording the backup) before **DONE**. Turn off the network during that step: the backup ends with a warning that changes aren't recorded yet, Verify doesn't say everything checks out, and the next backup records them.
  - *Partly automated:* `RunEndAndGateTests`: the order of the end of a run and the wording, not the engine's own run or the network.
- [ ] Hidden, favorite, media type and date filters work. Test hidden photos with the Hidden album lock both on and off.
- [ ] Parallel uploads and the speed limit work, including during multipart uploads.
  - *Partly automated:* `mise run test:live` (simulator against local nanos3): the speed limit over a multipart upload (`LiveUploadTests`). Parallel uploads aren't.
- [ ] Wi-Fi-only and low-battery pauses work. Record what happens to a file that's already uploading.

### Interruptions and large videos

- [ ] During a multipart upload, test each of these separately: pause and resume, losing the network, switching networks, locking the phone, switching apps, and force quitting. After each one, the backup finishes, Verify passes and no damaged file is recorded as complete.
  - *Partly automated:* `mise run test:live` (simulator against local nanos3): pausing mid-part and resuming, and connections cut or reset mid-part, with nothing damaged stored and the object decrypting to the original (`LiveFaultTests`, `LiveSwitchingTests`). Not locking, switching apps or networks, or force quitting.
- [ ] The engine's rules for resuming, retrying and cleaning up multipart uploads work as documented. Check the server for unfinished uploads. Don't assume an upload resumes from the last part.
  - *Automated:* `mise run test:live` (simulator against local nanos3): retries, lost replies, refused starts and every B9.1 abort case, each checked against nanos3's ListMultipartUploads (`LiveFaultTests`).
- [ ] A multipart upload works on append-only storage with a key that can't delete files, including when the server finishes it but the phone doesn't get the response. Record whether the provider treats cancelling an upload as a delete.
  - *Automated:* `mise run test:live` (simulator against local nanos3), with nanos3's append key and append-only bucket, including a lost Complete reply. nanos3 treats cancelling as a delete: it refuses the append key's abort with 403 (`LiveFaultTests`).
- [ ] Turn on **Settings → Speed & concurrency → Upload large files in one piece**, then back up a new file that is over 64 MiB and at most 5 GB once encrypted, and that your server and proxy accept in one request. Start with no unfinished uploads. The server log shows a PUT (more if it was retried) and no multipart requests for that file, and Verify passes. Turn it off and back up another new file over 64 MiB. The log shows a multipart upload, and Verify passes. Changing the setting doesn't ask you to attach, take over or reload, and doesn't write a checkpoint by itself.
  - *Partly automated:* `mise run test:live` (simulator against local nanos3): one PUT with the setting on, multipart with it off, at 70 MiB (`LiveUploadTests`). Not through the Settings screen, and not the attach, reload or checkpoint checks.
  - *Simulator:* only that the setting can be turned on and off and survives a relaunch is automated. The uploads need real storage.
- [ ] Use a new file that is over 64 MiB and at most 5 GB once encrypted, on storage that clearly accepts or refuses cancelling an upload. (If the result is unclear, such as a timeout or a 5xx error, and SnapSiphon may already have asked storage to finish the upload, the file should fail with that error and not be sent.) Pause during a multipart upload, turn the setting on and resume. If the first upload had already finished on the server, that copy is used and nothing is sent again. Otherwise the file is sent with a normal PUT. Verify passes either way. Check the server for unfinished uploads. Then pause during a single PUT, turn the setting off and resume. Again, a finished copy is used. Otherwise the file uses multipart. Verify passes either way.
  - *Automated, below the engine:* `mise run test:live` (simulator against local nanos3): paused during a multipart upload then sent with a PUT, paused during a PUT then sent with multipart, and a finished copy used without sending again, at 70 MiB (`LiveSwitchingTests`). The pause is a cancelled upload, as Pause does; the engine itself isn't run.
- [ ] On separate test storage with sample data, use a proxy that answers 500 to cancelling a multipart upload (a `DELETE` with `uploadId`) and 400 to uploading its second part. With the setting off, back up a new file that is over 64 MiB and at most 5 GB once encrypted, so that it fails. Stop refusing the second part, but keep refusing to cancel. Back up twice more: both fail, and the server log shows no new multipart upload, part or PUT for that file. Turn the setting on and back up again: the file is sent with a PUT (more if it was retried), and Verify passes. Then let cancelling work again and check that a later backup removes the unfinished upload. Skip this if you can't use such a proxy.
  - *Automated:* `mise run test:live` (simulator against local nanos3): exactly this sequence through `tools/live/faultproxy`, at 70 MiB and with small parts, also with aborts that time out or are reset (`LiveSwitchingTests`, `LiveFaultTests`).
- [ ] Full storage and low space on the phone both show an error and don't record a failed file as backed up. After making space, the backup recovers.
- [ ] If you make a test file missing or the wrong size in storage, Verify finds it and the next backup repairs it where the storage allows. Use only the separate test folder.
  - *Partly automated:* `mise run test:live` (simulator against local nanos3): a missing and a wrong-size object are repaired by the next backup, and on the append-only bucket a damaged object goes under another name (`LiveRepositoryTests`). Verify's own check isn't run.

### Deletion and moving phones

- [ ] Deleting a test photo marks it as deleted but keeps its backup. A normal restore skips it, and `--all` restores it. If the photo is recovered in Photos, SnapSiphon includes it again.
  - *Partly automated:* `mise run test:live` (simulator against local nanos3): an item marked deleted is kept, a normal restore skips it and `--all` restores it. Not deleting or recovering it in Photos.
- [ ] While **Clean up now** runs, Back Up Now, Resume, Verify, Reload, Reset local index and saving storage settings are all unavailable.
  - *Automated:* `RunEndAndGateTests` (unit tests), with the clean-up's storage work replaced.
- [ ] Cleanup waits for the full waiting period and keeps a shared file if another item still needs it. A key that can't delete, or Object Lock, stops cleanup without damaging the backup. If you can't wait that long, mark this **not run**. Don't change the phone's clock on a personal device.
  - *Not automated yet:* `LiveEngineTests` covers this (and Verify) through the whole engine, but skips: the simulator doesn't give the app Photos access from `simctl privacy`, and a unit test can't answer the prompt. nanos3 has no Object Lock.
- [ ] On a second test phone, import the saved key, choose **Verify match first**, then **Take over this repository**. Check that existing matching files aren't uploaded again. Stop using the first phone, and never let both write to the same folder.
  - *Partly automated:* `mise run test:live` (simulator against local nanos3): a second install with the same key takes over, doesn't upload matching files again, and the first one can no longer commit (`LiveRepositoryTests`). Not the screens.

### Running backups, reminders and updating

- [ ] The app has nothing to buy, and no background backup setting.
  - *Simulator:* `mise run test:ui` reads every label in Settings for purchases and background backup. Check the App Store listing here.
- [ ] A backup finishes with the app open and **Keep screen on** turned on. **Auto back up on open** and the **Back Up Now** quick action each start a backup, both when the app was closed and when it was already running.
- [ ] **Updating from 0.2.6:** before updating, use a phone or Apple test account that has background backups unlocked. Turn that setting on, change several other settings, and put the app in the background so it schedules a task. Then install this build. Leave the phone locked and charging overnight **before opening the app**, and check for crash reports. Then open it twice. It must not crash, and the other settings and the backup must be unchanged. A simulator can't test this.
- [ ] Reminders appear after the chosen number of days, and stop when turned off. Denying notifications doesn't affect backups.

## Full restore on a clean computer (required)

Use a new computer, or one that's been erased. It must never have had SnapSiphon, this test's files or keys, or a storage login. A new user account or folder on your usual computer isn't enough. A new virtual machine is fine if it shares nothing with the host computer. **Don't use the SnapSiphon app to restore.**

1. [ ] Finish and verify the backup. Export the final `restore.py`, then transfer it securely. Record whether it includes secrets. If not, also transfer the two secrets securely. Keep the reference copies off this computer until step 6.
   - *Partly automated:* `mise run test:live` (simulator against local nanos3) builds the script with the app's export code, with secrets. Not the export screen, or a script without secrets.
2. [ ] Turn the iPhone off, or make sure it's offline. Check that the computer has no restored files, then install only Python 3.8 or later and the age tool. Record the versions and where you downloaded them.
3. [ ] Follow only the public support page. Restore to a new, empty folder: `python3 restore.py ~/Restored`
4. [ ] Save the output after removing any private details. It must exit with code 0, say **0 failed** and have no unexplained warnings. Compare the number of restored files with the list. Count both Live Photo files and both duplicates.
   - *Automated:* `mise run test:live` (simulator against local nanos3): exit code 0, "0 failed", no warnings, file counts, both duplicates (`tools/live/check-live-restores.py`). No Live Photo.
5. [ ] Check every file that should be there, including the files with the same name. Each restored file must be there, even if its name was changed to avoid a clash. Record any name changes.
   - *Automated:* `mise run test:live` (simulator against local nanos3), including both same-name files under the script's names. Names that differ only in upper and lower case, or in Unicode form, are checked by `scripts/check-restore-script.py` in `mise run test`.
6. [ ] Compare each file's SHA-256 hash and size with its reference copy. **Every one must match exactly.** Check this separately, without relying on the script's own hash check.
   - *Automated:* `mise run test:live` (simulator against local nanos3): hashed by the checker from the originals, not by the script.
7. [ ] **Open the files**, not just their thumbnails:
   - [ ] **Regular files:** the HEIC and JPEG open at full size, and the short video plays. Check the date, camera and location information saved in the files.
   - [ ] **Live Photo:** the photo opens, and the separate motion clip plays from start to finish with sound. They aren't expected to become a Live Photo again automatically.
   - [ ] **Large videos:** both play from start to finish with picture and sound. Also jump to the start, middle and end, and across a boundary between upload parts. Check that the length matches the original.
   - [ ] **Duplicates:** there are two separate files. Both open, and both hashes match the original.
   - [ ] **Same name:** both different files are there. Both open, and each matches its own original.
   - [ ] **iCloud:** the restored original opens and matches its reference.
8. [ ] Run the command again. It must check and skip the finished files. Damage one restored copy, run it again, and confirm only that file is restored. Interrupt a separate new restore, then run it again and confirm it finishes correctly.
   - *Automated:* `mise run test:live` (simulator against local nanos3): rerun skips everything, a damaged copy is the only file restored again, and a killed restore leaves no bad file and finishes when run again.
9. [ ] Without exposing secrets, check that a wrong key fails safely and that an altered copy of an encrypted file is rejected. Use copies in a separate test folder only.
   - *Automated:* `mise run test:live` (simulator against local nanos3): a wrong key restores nothing and exits with an error; an object altered on the server is rejected and the rest restore. `scripts/check-restore-script.py` in `mise run test`: a cut-short download is retried, a download that keeps failing stops the restore, and an unreadable generation, journal or chain restores what it can and exits 3 with a summary.
10. [ ] Repeat steps 2 to 7 on another clean computer using Python's `cryptography` package, without the age tool. If you advertise Windows or Linux restores specifically, test those too.
   - *Partly automated:* `mise run test:live` (simulator against local nanos3) runs steps 4–6, 8 and 9 again with `cryptography` and no `age` on the `PATH`, on this Mac, not a clean computer.
11. [ ] Repeat a restore with the kind of export you didn't use in step 1. Test each type of hardware key on a real device, or don't claim that SnapSiphon's support for it has been tested on hardware.
12. [ ] Securely remove the test secrets and restored files. Revoke the storage key when testing is finished.

**A download, successful Verify or matching hash alone isn't a pass.** The required files must be restored without the app, match the originals and open correctly.

## Sign-off

- [ ] Every required test passed on the exact build being submitted.
- [ ] Every failure or test not run is listed, and any effect on the website, listing or privacy policy has been fixed. **A failed or missing full restore blocks submission.**
- [ ] **Jeff:** reviewed the results and approved the build.
