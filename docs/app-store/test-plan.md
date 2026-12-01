# Release test plan

**Not run yet.** This is a plan, not a record of results. Use the exact TestFlight build you plan to submit, on a real iPhone. A simulator or test script doesn't replace these tests.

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
- [ ] Wrong storage details show a useful error and aren't saved unless the tester chooses **Save anyway**. The correct details pass **Save & Test**. A server without HTTPS doesn't work.
- [ ] Full, limited and denied photo access all behave correctly. Limited access doesn't mark unselected photos as deleted.
- [ ] Settings locks again when the app goes into the background. Exporting a script with secrets asks for Face ID, Touch ID or the passcode again.
- [ ] The privacy and support links open the right pages. VoiceOver and larger text work on the main screens. The app fits on the smallest and largest supported iPhone screens.

### Backup

- [ ] The full test set backs up with no failed files, and **Verify all backups** passes. A second backup doesn't upload the files again.
- [ ] The duplicates are two items in the backup but share one stored file. The server log confirms it was uploaded once.
- [ ] The Live Photo's photo and motion clip are both backed up. The iCloud original downloads and backs up.
- [ ] Hidden, favorite, media type and date filters work. Test hidden photos with the Hidden album lock both on and off.
- [ ] Parallel uploads and the speed limit work, including during multipart uploads.
- [ ] Wi-Fi-only and low-battery pauses work. Record what happens to a file that's already uploading.

### Interruptions and large videos

- [ ] During a multipart upload, test each of these separately: pause and resume, losing the network, switching networks, locking the phone, switching apps, and force quitting. After each one, the backup finishes, Verify passes and no damaged file is recorded as complete.
- [ ] The engine's rules for resuming, retrying and cleaning up multipart uploads work as documented. Check the server for unfinished uploads. Don't assume an upload resumes from the last part.
- [ ] A multipart upload works on append-only storage with a key that can't delete files, including when the server finishes it but the phone doesn't get the response. Record whether the provider treats cancelling an upload as a delete.
- [ ] Turn on **Settings → Speed & concurrency → Upload large files in one piece**, then back up a new file that is over 64 MiB and at most 5 GB once encrypted, and that your server and proxy accept in one request. Start with no unfinished uploads. The server log shows a PUT (more if it was retried) and no multipart requests for that file, and Verify passes. Turn it off and back up another new file over 64 MiB. The log shows a multipart upload, and Verify passes. Changing the setting doesn't ask you to attach, take over or reload, and doesn't write a checkpoint by itself.
- [ ] Use a new file that is over 64 MiB and at most 5 GB once encrypted, on storage that clearly accepts or refuses cancelling an upload. (If the result is unclear, such as a timeout or a 5xx error, and SnapSiphon may already have asked storage to finish the upload, the file should fail with that error and not be sent.) Pause during a multipart upload, turn the setting on and resume. If the first upload had already finished on the server, that copy is used and nothing is sent again. Otherwise the file is sent with a normal PUT. Verify passes either way. Check the server for unfinished uploads. Then pause during a single PUT, turn the setting off and resume. Again, a finished copy is used. Otherwise the file uses multipart. Verify passes either way.
- [ ] On separate test storage with sample data, use a proxy that answers 500 to cancelling a multipart upload (a `DELETE` with `uploadId`) and 400 to uploading its second part. With the setting off, back up a new file that is over 64 MiB and at most 5 GB once encrypted, so that it fails. Stop refusing the second part, but keep refusing to cancel. Back up twice more: both fail, and the server log shows no new multipart upload, part or PUT for that file. Turn the setting on and back up again: the file is sent with a PUT (more if it was retried), and Verify passes. Then let cancelling work again and check that a later backup removes the unfinished upload. Skip this if you can't use such a proxy.
- [ ] Full storage and low space on the phone both show an error and don't record a failed file as backed up. After making space, the backup recovers.
- [ ] If you make a test file missing or the wrong size in storage, Verify finds it and the next backup repairs it where the storage allows. Use only the separate test folder.

### Deletion and moving phones

- [ ] Deleting a test photo marks it as deleted but keeps its backup. A normal restore skips it, and `--all` restores it. If the photo is recovered in Photos, SnapSiphon includes it again.
- [ ] Cleanup waits for the full waiting period and keeps a shared file if another item still needs it. A key that can't delete, or Object Lock, stops cleanup without damaging the backup. If you can't wait that long, mark this **not run**. Don't change the phone's clock on a personal device.
- [ ] On a second test phone, import the saved key, choose **Verify match first**, then **Take over this repository**. Check that existing matching files aren't uploaded again. Stop using the first phone, and never let both write to the same folder.

### Running backups, reminders and updating

- [ ] The app has nothing to buy, and no background backup setting.
- [ ] A backup finishes with the app open and **Keep screen on** turned on. **Auto back up on open** and the **Back Up Now** quick action each start a backup, both when the app was closed and when it was already running.
- [ ] **Updating from 0.2.6:** before updating, use a phone or Apple test account that has background backups unlocked. Turn that setting on, change several other settings, and put the app in the background so it schedules a task. Then install this build. Leave the phone locked and charging overnight **before opening the app**, and check for crash reports. Then open it twice. It must not crash, and the other settings and the backup must be unchanged. A simulator can't test this.
- [ ] Reminders appear after the chosen number of days, and stop when turned off. Denying notifications doesn't affect backups.

## Full restore on a clean computer (required)

Use a new computer, or one that's been erased. It must never have had SnapSiphon, this test's files or keys, or a storage login. A new user account or folder on your usual computer isn't enough. A new virtual machine is fine if it shares nothing with the host computer. **Don't use the SnapSiphon app to restore.**

1. [ ] Finish and verify the backup. Export the final `restore.py`, then transfer it securely. Record whether it includes secrets. If not, also transfer the two secrets securely. Keep the reference copies off this computer until step 6.
2. [ ] Turn the iPhone off, or make sure it's offline. Check that the computer has no restored files, then install only Python 3.8 or later and the age tool. Record the versions and where you downloaded them.
3. [ ] Follow only the public support page. Restore to a new, empty folder: `python3 restore.py ~/Restored`
4. [ ] Save the output after removing any private details. It must exit with code 0, say **0 failed** and have no unexplained warnings. Compare the number of restored files with the list. Count both Live Photo files and both duplicates.
5. [ ] Check every file that should be there, including the files with the same name. Each restored file must be there, even if its name was changed to avoid a clash. Record any name changes.
6. [ ] Compare each file's SHA-256 hash and size with its reference copy. **Every one must match exactly.** Check this separately, without relying on the script's own hash check.
7. [ ] **Open the files**, not just their thumbnails:
   - [ ] **Regular files:** the HEIC and JPEG open at full size, and the short video plays. Check the date, camera and location information saved in the files.
   - [ ] **Live Photo:** the photo opens, and the separate motion clip plays from start to finish with sound. They aren't expected to become a Live Photo again automatically.
   - [ ] **Large videos:** both play from start to finish with picture and sound. Also jump to the start, middle and end, and across a boundary between upload parts. Check that the length matches the original.
   - [ ] **Duplicates:** there are two separate files. Both open, and both hashes match the original.
   - [ ] **Same name:** both different files are there. Both open, and each matches its own original.
   - [ ] **iCloud:** the restored original opens and matches its reference.
8. [ ] Run the command again. It must check and skip the finished files. Damage one restored copy, run it again, and confirm only that file is restored. Interrupt a separate new restore, then run it again and confirm it finishes correctly.
9. [ ] Without exposing secrets, check that a wrong key fails safely and that an altered copy of an encrypted file is rejected. Use copies in a separate test folder only.
10. [ ] Repeat steps 2 to 7 on another clean computer using Python's `cryptography` package, without the age tool. If you advertise Windows or Linux restores specifically, test those too.
11. [ ] Repeat a restore with the kind of export you didn't use in step 1. Test each type of hardware key on a real device, or don't claim that SnapSiphon's support for it has been tested on hardware.
12. [ ] Securely remove the test secrets and restored files. Revoke the storage key when testing is finished.

**A download, successful Verify or matching hash alone isn't a pass.** The required files must be restored without the app, match the originals and open correctly.

## Sign-off

- [ ] Every required test passed on the exact build being submitted.
- [ ] Every failure or test not run is listed, and any effect on the website, listing or privacy policy has been fixed. **A failed or missing full restore blocks submission.**
- [ ] **Jeff:** reviewed the results and approved the build.
