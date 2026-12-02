import SwiftUI

struct RootView: View {
    @EnvironmentObject var engine: BackupEngine
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab = Tab.initial

    private enum Tab {
        case backup, activity, settings, help

        static var initial: Tab {
            #if DEBUG && targetEnvironment(simulator)
            switch DemoMode.screen {
            case .activity: return .activity
            case .settings, .keys, .storage: return .settings
            case .help: return .help
            case .backup, .setup, .restore, nil: return .backup
            }
            #else
            return .backup
            #endif
        }
    }

    @ViewBuilder private var settingsTab: some View {
        #if DEBUG && targetEnvironment(simulator)
        if let screen = DemoMode.screen {
            DemoSettingsTab(screen: screen)
        } else {
            SettingsView()
        }
        #else
        SettingsView()
        #endif
    }

    var body: some View {
        ZStack {
            Theme.canvas.ignoresSafeArea()
            TabView(selection: $tab) {
                DashboardView()
                    .tabItem { Label("Backup", systemImage: "arrow.up.circle.fill") }
                    .tag(Tab.backup)
                ActivityView()
                    .tabItem { Label("Activity", systemImage: "waveform.path.ecg") }
                    .tag(Tab.activity)
                settingsTab
                    .tabItem { Label("Settings", systemImage: "slider.horizontal.3") }
                    .tag(Tab.settings)
                // Deliberately OUTSIDE the Face-ID-gated Settings tab: restore
                // documentation must be readable by anyone holding the phone.
                NavigationStack { AboutView() }
                    .tabItem { Label("Help", systemImage: "book.closed.fill") }
                    .tag(Tab.help)
            }
        }
        #if DEBUG && targetEnvironment(simulator)
        .modifier(UITestLinkRecorder())   // only with SNAPSIPHON_UITEST_RECORD_LINKS=1
        .defaultScrollAnchor(DemoMode.scrollAnchor)
        .sheet(isPresented: .constant(DemoMode.screen == .restore)) {
            RestoreScriptViewer(script: RestoreScript.build(
                config: DemoMode.storage, credentials: DemoMode.credentials,
                ageSecret: nil, includeSecrets: false))
        }
        #endif
        .task {
            if QuickActions.takeBackupRequest() {
                engine.backUpNow()          // icon quick action, cold launch
            } else {
                engine.autoBackupIfDue()
            }
        }
        // Speak the moments that matter from any tab. Progress is never
        // announced: it changes too fast to listen to.
        .onChange(of: engine.spokenStatus) { _, status in
            guard engine.statusNeedsAnnouncement else { return }
            AccessibilityNotification.Announcement(status).post()
        }
        .onChange(of: scenePhase) { _, phase in
            // Re-lock the settings gate whenever the app leaves the foreground.
            if phase == .background {
                engine.settingsUnlocked = false
            }
            // Coming back to the foreground: refresh the "to back up" numbers
            // and kick an auto backup if one is due.
            if phase == .active {
                Task {
                    await engine.refreshLibraryCounts()
                    if QuickActions.takeBackupRequest() {
                        engine.backUpNow()  // icon quick action, warm resume
                    } else {
                        engine.autoBackupIfDue()
                    }
                }
            }
        }
    }
}

// MARK: - Spoken status

extension BackupEngine {
    /// The dashboard's status pill in plain words, for VoiceOver.
    var spokenStatus: String {
        if repoConflict != nil { return "Repository conflict, backups halted" }
        if waitingReason != nil { return "Backup waiting" }
        switch phase {
        case .idle: return "Ready"
        case .scanning: return "Scanning library"
        case .preparing: return "Checking repository"
        case .running: return "Uploading"
        case .committing: return "Recording the backup"
        case .paused: return "Backup paused"
        case .finished: return "Backup finished"
        case .failed: return "Backup stopped with an error"
        }
    }

    /// True when the user needs to know without looking: the backup finished,
    /// stopped, or can't continue. Routine phase changes stay silent.
    var statusNeedsAnnouncement: Bool {
        if repoConflict != nil || waitingReason != nil { return true }
        switch phase {
        case .finished, .failed, .paused: return true
        case .idle, .scanning, .preparing, .running, .committing: return false
        }
    }
}
