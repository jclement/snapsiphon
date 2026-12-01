import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var engine: BackupEngine
    @Environment(\.dynamicTypeSize) private var typeSize
    // Observe directly so the recipient count refreshes the moment a key is
    // added/removed (SettingsView otherwise only observes `engine`).
    @ObservedObject private var keyManager = AgeKeyManager.shared
    /// Identifiable wrapper so the viewer sheet is item-driven — presenting via
    /// a separate Bool raced the @State script and could show an empty sheet
    /// (grey screen) when the closure evaluated before the script landed.
    struct ScriptDocument: Identifiable {
        let id = UUID()
        let text: String
    }

    @State private var showRestoreScriptWarning = false
    @State private var restoreScript: ScriptDocument?
    @State private var compacting = false
    @State private var reloadingIndex = false
    @State private var showReloadConfirm = false
    @State private var showPurgeConfirm = false
    @State private var purgePendingCount = 0
    @State private var pendingGraceDays: Int?
    @State private var showGraceReductionConfirm = false
    @State private var showHiddenZeroAlert = false
    @State private var showResetIndexConfirm = false
    @State private var resetIndexStatus: String?

    /// Initial cutoff when the toggle is first enabled: Jan 1 2000, i.e.
    /// "everything" — predates any phone photo library.
    private static let cutoffSeed = DateComponents(calendar: .current, year: 2000, month: 1, day: 1).date ?? .distantPast

    var body: some View {
        NavigationStack {
            if engine.isConfigured && !engine.settingsUnlocked {
                lockedView
            } else {
                settingsContent
            }
        }
    }

    /// One Face ID at the door covers everything behind it — keys, storage,
    /// deletions, restore script, reset. Re-locks when the app backgrounds.
    /// (Secret reveal and restore-script export still prompt separately —
    /// those EXPORT secrets rather than merely changing settings.)
    private var lockedView: some View {
        FittingScrollView { lockedContent }
            .background(Theme.canvas.ignoresSafeArea())
            .task { await unlockSettings() }   // prompt immediately on entering the tab
    }

    private var lockedContent: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "lock.shield.fill")
                .font(Theme.text(54)).foregroundStyle(Theme.teal)
                .accessibilityHidden(true)
            Text("Settings locked")
                .font(Theme.rounded(22, weight: .bold)).foregroundStyle(Theme.textPrimary)
            Text("Keys, storage, and recovery settings are protected so no one can quietly redirect your backups or add their own key.")
                .font(Theme.text(14)).foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center).padding(.horizontal, 28)
            PrimaryButton(title: "Unlock", systemImage: "faceid") {
                Task { await unlockSettings() }
            }
            .padding(.horizontal, typeSize.isAccessibilitySize ? 16 : 60).padding(.top, 8)
            Spacer()
        }
    }

    private func unlockSettings() async {
        if await DeviceAuth.authenticate(reason: "Unlock SnapSiphon settings") {
            engine.settingsUnlocked = true
        }
    }

    private var settingsContent: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    SectionHeader(caption: "Tune everything", title: "Settings")

                    setupLinks

                    knobGroup("What to back up") {
                        ToggleRow(title: "Photos", subtitle: "Include images (HEIC, JPEG, RAW).",
                                  isOn: $engine.settings.includePhotos)
                        Divider().overlay(Theme.hairline)
                        ToggleRow(title: "Videos", subtitle: "Include video files — these are the big ones.",
                                  isOn: $engine.settings.includeVideos)
                        Divider().overlay(Theme.hairline)
                        ToggleRow(title: "Favorites only", subtitle: "Skip anything you haven't hearted.",
                                  isOn: $engine.settings.favoritesOnly)
                        Divider().overlay(Theme.hairline)
                        ToggleRow(title: "Live Photo motion clips",
                                  subtitle: "Also back up each Live Photo's ~3-second motion clip as its own encrypted file. Turning this on back-fills clips for Live Photos already backed up.",
                                  isOn: Binding(
                                    get: { engine.settings.includeLiveMotion },
                                    set: { engine.settings.backupLivePhotoMovies = $0 }))
                        Divider().overlay(Theme.hairline)
                        ToggleRow(title: engine.hiddenItemCount > 0
                                    ? "Hidden album (\(Format.count(engine.hiddenItemCount)) item\(engine.hiddenItemCount == 1 ? "" : "s"))"
                                    : "Hidden album",
                                  subtitle: "Also back up photos in the Hidden album (everything is encrypted either way). Requires the album's Face ID lock to be OFF while backing up (Settings → Photos → Use Face ID).",
                                  isOn: Binding(
                                    get: { engine.settings.includeHidden },
                                    set: { on in
                                        // Enabling while iOS reports zero is
                                        // almost always the Face ID lock —
                                        // explain instead of silently doing
                                        // nothing.
                                        if on && engine.hiddenItemCount == 0 { showHiddenZeroAlert = true }
                                        engine.settings.backupHiddenPhotos = on
                                    }))
                        .alert("iOS is reporting zero hidden items", isPresented: $showHiddenZeroAlert) {
                            Button("OK") {}
                        } message: {
                            Text("Either you have nothing hidden, or the Hidden album's Face ID lock is on — iOS hides those photos from apps entirely. To back them up: Settings → Photos → turn OFF \"Use Face ID\", run a backup, then turn it back on. Once backed up, re-locking never deletes their backups.")
                        }
                        // The ambiguous state: toggle on, nothing visible.
                        if engine.settings.includeHidden && engine.hiddenItemCount == 0 {
                            Text("iOS is currently showing SnapSiphon no hidden items — either your Hidden album is empty, or its Face ID lock is on (apps can't tell which).")
                                .font(Theme.text(12)).foregroundStyle(.orange)
                        }
                        Divider().overlay(Theme.hairline)
                        VStack(alignment: .leading, spacing: 6) {
                            AdaptiveStack {
                                Text("Back up from")
                                    .font(Theme.rounded(15, weight: .medium))
                                    .foregroundStyle(Theme.textPrimary)
                                    .accessibilityHidden(true)   // each control below names itself
                                if !typeSize.isAccessibilitySize { Spacer() }
                                if let cutoff = engine.settings.backupCutoff {
                                    DatePicker("Back up from",
                                               selection: Binding(
                                                get: { cutoff },
                                                set: { engine.settings.backupCutoff = Calendar.current.startOfDay(for: $0) }),
                                               in: ...Date(),
                                               displayedComponents: .date)
                                        .labelsHidden()
                                        .tint(Theme.teal)
                                    Button {
                                        engine.settings.backupCutoff = nil
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(Theme.text(18))
                                            .foregroundStyle(Theme.textTertiary)
                                            .iconTapTarget()
                                    }
                                    .accessibilityLabel("Clear start date")
                                    .accessibilityHint("Backs up everything, whatever its date")
                                } else {
                                    Button {
                                        // Seeded far in the past, so setting a
                                        // date excludes nothing until it's moved.
                                        engine.settings.backupCutoff = Self.cutoffSeed
                                    } label: {
                                        Text("Everything")
                                            .font(Theme.rounded(14, weight: .medium))
                                            .foregroundStyle(Theme.teal)
                                            .padding(.horizontal, 12).padding(.vertical, 6)
                                            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.surfaceHi))
                                    }
                                    .accessibilityLabel("Back up from")
                                    .accessibilityValue("Everything")
                                    .accessibilityHint("Sets a start date")
                                }
                            }
                            Text(engine.settings.backupCutoff == nil
                                 ? "Will include all photos & videos."
                                 : "Will include only items taken or added after \(engine.settings.backupCutoff!.formatted(date: .abbreviated, time: .omitted)). Earlier items are also left out of the progress ring.")
                                .font(Theme.text(12)).foregroundStyle(Theme.textSecondary)
                        }
                    }

                    knobGroup("Speed & concurrency") {
                        SliderRow(title: "Parallel uploads",
                                  subtitle: "How many files travel at once. Changes apply live as files finish.",
                                  value: Binding(
                                    get: { Double(engine.settings.parallelUploads) },
                                    set: { engine.settings.parallelUploads = Int($0) }),
                                  range: 1...8) { "\(Int($0))" }
                        Divider().overlay(Theme.hairline)
                        SliderRow(title: "Speed limit",
                                  subtitle: "Caps TOTAL upload throughput across all parallel lanes. 0 = unlimited.",
                                  value: $engine.settings.speedLimitMBps,
                                  range: BackupSettings.speedRange, step: 1,
                                  spokenValue: { $0 == 0 ? "Unlimited" : "\(Int($0)) megabytes per second" }) {
                            $0 == 0 ? "∞" : String(format: "%.0f MB/s", $0)
                        }
                        Divider().overlay(Theme.hairline)
                        ToggleRow(title: "Upload large files in one piece",
                                  subtitle: "Only for storage that can't handle uploads in parts. Files up to 5 GB are sent in one go, and sent again in full if interrupted. Some servers and proxies limit upload size. Changes apply when a backup starts or resumes.",
                                  isOn: Binding(
                                    get: { engine.settings.uploadsInOnePiece },
                                    set: { engine.settings.singlePutUploads = $0 }))
                    }

                    knobGroup("Conditions") {
                        ToggleRow(title: "Wi-Fi only",
                                  subtitle: "New uploads wait for Wi-Fi. A file already mid-upload finishes on the current connection rather than wasting the transfer.",
                                  isOn: $engine.settings.wifiOnly)
                        Divider().overlay(Theme.hairline)
                        ToggleRow(title: "Pause on low battery",
                                  subtitle: "No new uploads below \(Int(engine.settings.lowBatteryThreshold * 100))% (unless charging); in-flight files finish.",
                                  isOn: $engine.settings.pauseOnLowBattery)
                        Divider().overlay(Theme.hairline)
                        ToggleRow(title: "Keep screen on",
                                  subtitle: "Prevent auto-lock while uploading.",
                                  isOn: $engine.settings.keepScreenOnWhileUploading)
                        Divider().overlay(Theme.hairline)
                        ToggleRow(title: "Pew pew mode",
                                  subtitle: "Tiny synthesized sound effects for every step — a download blip, an encrypt zzt, an upload pew, a happy ding per finished file. Eight parallel lanes become a small arcade. Respects the silent switch; mixes politely with music.",
                                  isOn: Binding(
                                    get: { engine.settings.pewPew },
                                    set: { engine.settings.pewPewMode = $0 }))
                    }

                    knobGroup("Deletions") {
                        Text("Photos you delete on-device are always recorded as deleted in the encrypted journal, so restores skip them (a disaster restore can still recover un-purged ones with --all).")
                            .font(Theme.text(12)).foregroundStyle(Theme.textSecondary)
                        Divider().overlay(Theme.hairline)
                        ToggleRow(title: "Purge deleted backups automatically",
                                  subtitle: "Garbage-collect on every sync: best-effort removal of deleted photos' blobs after the grace period. Off = blobs are kept forever (marked only). Needs a key with delete permission — pointless on append-only buckets until retention expires.",
                                  isOn: Binding(
                                    get: { engine.settings.propagateDeletes },
                                    set: { on in
                                        // Turning this ON can free blobs on the
                                        // very next automatic sync — confirm
                                        // with the real number first.
                                        if on { purgePendingCount = engine.purgeEligibleCount(); showPurgeConfirm = true }
                                        else { engine.settings.propagateDeletes = false }
                                    }))
                        .alert("Enable automatic purge?", isPresented: $showPurgeConfirm) {
                            Button("Enable", role: .destructive) { engine.settings.propagateDeletes = true }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text(purgePendingCount > 0
                                 ? "\(Format.count(purgePendingCount)) deleted backup\(purgePendingCount == 1 ? " is" : "s are") already past the grace period — their storage is freed on the NEXT sync, permanently. Photos deleted more recently stay recoverable until their grace period ends."
                                 : "Nothing is currently past the grace period. From now on, deleted photos' storage is freed automatically once their grace period ends.")
                        }
                        Divider().overlay(Theme.hairline)
                        // Always visible: the grace period gates BOTH automatic
                        // purging and the manual Clean up now below.
                        SliderRow(title: "Purge grace period",
                                  subtitle: "Accident window for automatic purge AND Clean up now: erase iCloud by mistake and get it back within this many days → nothing is purged.",
                                  value: Binding(
                                    get: { Double(engine.settings.deleteGraceDays) },
                                    set: {
                                        let proposed = Int($0)
                                        if engine.settings.propagateDeletes,
                                           proposed < engine.settings.deleteGraceDays {
                                            pendingGraceDays = proposed
                                            purgePendingCount = engine.purgeEligibleCount(graceDays: proposed)
                                            showGraceReductionConfirm = true
                                        } else {
                                            engine.settings.deleteGraceDays = proposed
                                        }
                                    }),
                                  range: 7...180, step: 1,
                                  spokenValue: { "\(Int($0)) days" }) { "\(Int($0))d" }
                        .alert("Shorten the purge grace period?",
                               isPresented: $showGraceReductionConfirm) {
                            Button("Shorten", role: .destructive) {
                                if let days = pendingGraceDays {
                                    engine.settings.deleteGraceDays = days
                                }
                                pendingGraceDays = nil
                            }
                            Button("Cancel", role: .cancel) { pendingGraceDays = nil }
                        } message: {
                            Text(purgePendingCount > 0
                                 ? "\(Format.count(purgePendingCount)) deleted backup\(purgePendingCount == 1 ? " is" : "s are") already old enough under the shorter window and can be permanently purged on the next sync."
                                 : "No existing tombstones become immediately eligible, but future deletions will have a shorter recovery window.")
                        }
                        if engine.settings.propagateDeletes {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "info.circle.fill")
                                    .foregroundStyle(Theme.teal).font(Theme.text(13))
                                    .accessibilityHidden(true)
                                Text("Blobs are freed only after the grace period AND once Object Lock retention expires, whichever is longer. Photos that reappear are un-marked automatically. A purge is journaled too, so restores know the blob is gone.")
                                    .font(Theme.text(12)).foregroundStyle(Theme.textSecondary)
                            }
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.teal.opacity(0.10)))
                        }
                        Divider().overlay(Theme.hairline)
                        Button {
                            Task { await engine.garbageCollectNow() }
                        } label: {
                            HStack {
                                Image(systemName: "trash.slash").accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Clean up now").font(Theme.rounded(16, weight: .medium))
                                    Text("One-off garbage collection: free blobs of deleted photos past the grace period, even with automatic purging off. The deletion tombstone already exists; physical absence is confirmed before the final purge record is committed. Interrupted cleanup is reconciled on the next run.")
                                        .font(Theme.text(12)).foregroundStyle(Theme.textSecondary)
                                }
                                Spacer()
                            }
                            .multilineTextAlignment(.leading)
                            .foregroundStyle(engine.isConfigured ? Theme.teal : Theme.textTertiary)
                        }
                        .disabled(!engine.isConfigured || engine.phase.isActive)
                        if let status = engine.gcStatus {
                            StatusLine(status)
                        }
                    }

                    knobGroup("Repository") {
                        Text("Every change is committed to an append-only encrypted journal in the bucket — the journal, not this phone, is the source of truth. Checkpoints compact the history into a fresh snapshot; old generations stay untouched (append-only friendly).")
                            .font(Theme.text(12)).foregroundStyle(Theme.textSecondary)
                        Divider().overlay(Theme.hairline)
                        SliderRow(title: "Journal every",
                                  subtitle: "Commit a journal after this many uncommitted changes mid-run (one always lands at the end of a run). Lower = a crash loses less bookkeeping; higher = fewer requests on metered storage.",
                                  value: Binding(
                                    get: { Double(engine.settings.journalFlushEvery) },
                                    set: { engine.settings.journalEvery = Int($0) }),
                                  range: BackupSettings.journalEveryRange, step: 5,
                                  spokenValue: { "\(Int($0)) changes" }) { "\(Int($0))" }
                        Divider().overlay(Theme.hairline)
                        SliderRow(title: "Checkpoint every",
                                  subtitle: "Roll a fresh generation (full snapshot) after this many journals. Lower = faster restores and attach; higher = fewer, larger checkpoint uploads.",
                                  value: Binding(
                                    get: { Double(engine.settings.checkpointEveryJournals) },
                                    set: { engine.settings.checkpointEvery = Int($0) }),
                                  range: BackupSettings.checkpointEveryRange, step: 5,
                                  spokenValue: { "\(Int($0)) journals" }) { "\(Int($0)) jrnl" }
                        Divider().overlay(Theme.hairline)
                        Button {
                            Task {
                                compacting = true
                                await engine.compactNow()
                                compacting = false
                            }
                        } label: {
                            HStack {
                                if compacting {
                                    ProgressView().tint(Theme.teal)
                                } else {
                                    Image(systemName: "archivebox").accessibilityHidden(true)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(compacting ? "Writing checkpoint…" : "Write checkpoint now")
                                        .font(Theme.rounded(16, weight: .medium))
                                    Text("Commit pending changes and start a fresh generation (a full snapshot). Restores get faster; nothing is deleted.")
                                        .font(Theme.text(12)).foregroundStyle(Theme.textSecondary)
                                }
                                Spacer()
                            }
                            .multilineTextAlignment(.leading)
                            .foregroundStyle(engine.isConfigured ? Theme.teal : Theme.textTertiary)
                        }
                        .disabled(!engine.isConfigured || engine.phase.isActive || compacting)
                        if let status = engine.checkpointStatus {
                            StatusLine(status)
                        }
                        Divider().overlay(Theme.hairline)
                        Button { showReloadConfirm = true } label: {
                            HStack {
                                if reloadingIndex {
                                    ProgressView().tint(Theme.teal)
                                } else {
                                    Image(systemName: "arrow.triangle.2.circlepath.doc.on.clipboard").accessibilityHidden(true)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(reloadingIndex ? "Reloading…" : "Reload index from repository")
                                        .font(Theme.rounded(16, weight: .medium))
                                    Text("Rebuild the local cache from the bucket's newest checkpoint + journals (chain-verified). Use after a reinstall or if the cache is suspect. Requires this phone's key.")
                                        .font(Theme.text(12)).foregroundStyle(Theme.textSecondary)
                                }
                                Spacer()
                            }
                            .multilineTextAlignment(.leading)
                            .foregroundStyle(engine.isConfigured ? Theme.teal : Theme.textTertiary)
                        }
                        .disabled(!engine.isConfigured || engine.phase.isActive || reloadingIndex)
                        .alert("Replace the local index?", isPresented: $showReloadConfirm) {
                            Button("Reload from repository", role: .destructive) {
                                Task {
                                    reloadingIndex = true
                                    await engine.restoreIndexFromRepo()
                                    reloadingIndex = false
                                }
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("The local cache is replaced by what the repository says. Nothing in the bucket changes. Photos on this phone that were never journaled will re-queue on the next scan.")
                        }
                        if let status = engine.attachStatus {
                            StatusLine(status)
                        }
                    }

                    knobGroup("Verify backups") {
                        Button {
                            Task { await engine.verifyBackups() }
                        } label: {
                            HStack {
                                if engine.verifying {
                                    ProgressView().tint(Theme.teal)
                                } else {
                                    Image(systemName: "checkmark.shield").accessibilityHidden(true)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(engine.verifying ? "Verifying…" : "Verify all backups")
                                        .font(Theme.rounded(16, weight: .medium))
                                    Text("Egress-free: lists the bucket's blobs and checks every backed-up item exists with the expected size. Anything missing or wrong-sized is repaired by the next backup. If storage won't allow a bad copy to be replaced, a good one is added under a new name.")
                                        .font(Theme.text(12)).foregroundStyle(Theme.textSecondary)
                                }
                                Spacer()
                            }
                            .multilineTextAlignment(.leading)
                            .foregroundStyle(engine.isConfigured ? Theme.teal : Theme.textTertiary)
                        }
                        .disabled(!engine.isConfigured || engine.phase.isActive || engine.verifying)
                        if engine.verifying {
                            verificationProgressCard
                        } else if let status = engine.verifyStatus {
                            StatusLine(status)
                        }
                    }

                    knobGroup("Disaster recovery") {
                        Button { showRestoreScriptWarning = true } label: {
                            HStack {
                                Image(systemName: "cross.case.fill").accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Restore script").font(Theme.rounded(16, weight: .medium))
                                    Text("A single Python file with your bucket credentials\(keyManager.hasIdentity ? " and age secret" : "") baked in — run it on any computer to get your photos back. It needs no app, so you're never locked in. Face ID, then review & copy.")
                                        .font(Theme.text(12)).foregroundStyle(Theme.textSecondary)
                                }
                                Spacer()
                            }
                            .multilineTextAlignment(.leading)
                            .foregroundStyle(engine.isConfigured ? Theme.teal : Theme.textTertiary)
                        }
                        .disabled(!engine.isConfigured)
                    }

                    knobGroup("Automation") {
                        SliderRow(title: "Remind me",
                                  subtitle: "Notify if no backup has run for this many days. Tapping the notification opens the app (pairs well with auto back up).",
                                  value: Binding(
                                    get: { Double(engine.settings.reminderDays) },
                                    set: { engine.settings.reminderDays = Int($0) }),
                                  range: 0...14, step: 1,
                                  spokenValue: { $0 == 0 ? "Off" : "After \(Int($0)) day\($0 == 1 ? "" : "s")" }) { $0 == 0 ? "Off" : "\(Int($0))d" }
                            .onChange(of: engine.settings.reminderDays) { _, _ in
                                engine.rescheduleReminder()
                            }
                        Divider().overlay(Theme.hairline)
                        ToggleRow(title: "Auto back up on open",
                                  subtitle: "Start a backup when the app opens, if the last run finished more than 30 minutes ago. Backups run while the app is open.",
                                  isOn: $engine.settings.autoStartOnLaunch)
                        Divider().overlay(Theme.hairline)
                        Text("Every scan checks your whole library, so old imports, iCloud backfills and changed filters are always picked up. It reads only basic details, so it stays quick.")
                            .font(Theme.text(12)).foregroundStyle(Theme.textSecondary)
                        if let status = engine.scanStatus, engine.phase != .scanning {
                            StatusLine(status)
                        }
                    }

                    knobGroup("Maintenance") {
                        Button(role: .destructive) {
                            resetIndexStatus = nil
                            showResetIndexConfirm = true
                        } label: {
                            HStack {
                                Image(systemName: "trash").accessibilityHidden(true)
                                Text("Reset local index").font(Theme.rounded(16, weight: .medium))
                                    .multilineTextAlignment(.leading)
                                Spacer()
                            }
                            .foregroundStyle(.red)
                        }
                        .disabled(engine.isRunActive)
                        .alert("Reset the local index?", isPresented: $showResetIndexConfirm) {
                            Button("Reset local index", role: .destructive) {
                                switch engine.resetIndex() {
                                case .success:
                                    resetIndexStatus = "✓ Local index cleared. Repository files were not changed."
                                case .failure(let error):
                                    resetIndexStatus = "✗ Could not clear local index: \(error.localizedDescription)"
                                }
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("This clears only the cache on this phone. The next backup will inspect the repository again and may ask you to reload its index.")
                        }
                        if let status = resetIndexStatus {
                            StatusLine(status)
                        }
                    }

                    Text(Self.versionFooter)
                        .font(Theme.mono(10)).foregroundStyle(Theme.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 8)
                }
                .padding(16)
                .containerRelativeFrame(.horizontal)
            }
            .background(Theme.canvas.ignoresSafeArea())
            .navigationBarHidden(true)
            // Keep the Hidden-album count fresh (it can change any time the
            // user flips the iOS Face ID lock).
            .task { await engine.refreshLibraryCounts() }
            .announcesOutcome(engine.verifyStatus)
            .announcesOutcome(engine.gcStatus)
            .announcesOutcome(engine.checkpointStatus)
            .announcesOutcome(engine.attachStatus)
            .announcesOutcome(resetIndexStatus)
            .alert("Restore script", isPresented: $showRestoreScriptWarning) {
                Button("Cancel", role: .cancel) {}
                Button("Without secrets") {
                    Task {
                        if let script = await engine.buildRestoreScript(includeSecrets: false) {
                            restoreScript = ScriptDocument(text: script)
                        }
                    }
                }
                Button("With secrets baked in") {
                    Task {
                        // Face ID / passcode prompt happens inside buildRestoreScript.
                        if let script = await engine.buildRestoreScript(includeSecrets: true) {
                            restoreScript = ScriptDocument(text: script)
                        }
                    }
                }
            } message: {
                Text("A single Python file that rebuilds your whole archive on any computer, without SnapSiphon.\n\n“With secrets baked in” includes your bucket secret key\(keyManager.hasIdentity ? " AND this phone's age secret" : "") in plaintext — one file that just works; store it like a password (Face ID required).\n\n“Without secrets” embeds only the bucket settings; the script shows them at launch and prompts for the two secrets — safe to keep anywhere you'd keep the bucket name.")
            }
            .sheet(item: $restoreScript) { doc in
                RestoreScriptViewer(script: doc.text)
            }
    }

    /// "SnapSiphon v0.2.1 (202607221530 · abc1234) · …" — version/build/hash are
    /// injected by tools/release; dev builds show v0.0.0 (1 · dev).
    static let versionFooter: String = {
        let info = Bundle.main
        let v = info.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let b = info.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let h = info.object(forInfoDictionaryKey: "SnapSiphonGitCommit") as? String ?? ""
        return "SnapSiphon v\(v) (\(b)\(h.isEmpty ? "" : " · \(h)")) · age + S3 · your keys, your bucket"
    }()

    private var keySubtitle: String {
        let n = keyManager.recipients.count
        return n == 0 ? "Not set" : "\(n) recipient\(n == 1 ? "" : "s")"
    }

    /// Sub-screens hide their contents — so problems inside must surface HERE,
    /// as an attention badge + one-line explanation on the summary row.
    private var keyWarning: String? {
        guard keyManager.isConfigured else { return nil }   // "not set" state covers it
        if let mine = keyManager.identityRecipient, keyManager.hasIdentity,
           !keyManager.recipients.contains(mine) {
            return "This phone's key isn't in the recipient list — re-add it"
        }
        if !keyManager.hasIdentity, engine.s3Config.isComplete {
            return "No secret key on this phone — restores and repository attach need one imported"
        }
        return nil
    }

    private var storageWarning: String? {
        if engine.repoConflict != nil {
            return "Repository conflict — backups halted (see Backup tab)"
        }
        return nil
    }

    private var setupLinks: some View {
        VStack(spacing: 12) {
            NavigationLink { KeysView() } label: {
                SetupRow(icon: "key.fill",
                         title: "Encryption key",
                         subtitle: keySubtitle,
                         ok: keyManager.isConfigured,
                         warning: keyWarning)
            }
            NavigationLink { StorageSetupView() } label: {
                SetupRow(icon: "externaldrive.connected.to.line.below.fill",
                         title: "Storage bucket",
                         subtitle: engine.s3Config.isComplete ? "\(engine.s3Config.bucket) @ \(engine.s3Config.endpoint)" : "Not set",
                         ok: engine.s3Config.isComplete && S3CredentialStore.hasCredentials,
                         warning: storageWarning)
            }
        }
    }

    private var verificationProgressCard: some View {
        let progress = engine.verifyProgress
        return VStack(alignment: .leading, spacing: 8) {
            if let total = progress?.total, total > 0 {
                ProgressView(value: Double(progress?.completed ?? 0), total: Double(total))
                    .tint(Theme.teal)
            } else {
                ProgressView().tint(Theme.teal)
            }
            HStack {
                Text(progress?.title ?? "Verifying backups…")
                    .font(Theme.rounded(13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                if let total = progress?.total, total > 0 {
                    Text("\(min(progress?.completed ?? 0, total))/\(total)")
                        .font(Theme.mono(11))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            Text(progress?.detail ?? engine.verifyStatus ?? "Starting…")
                .font(Theme.mono(11))
                .foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.teal.opacity(0.08)))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }

    private func knobGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            GroupCaption(title)
            Card {
                VStack(alignment: .leading, spacing: 14) { content() }
            }
        }
    }
}
