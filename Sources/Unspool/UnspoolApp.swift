import AppKit
import SwiftUI
import UnspoolCore

@main
struct UnspoolApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Unspool", id: "main") {
            ContentView()
                .environment(AppModel.shared)
                .frame(minWidth: 680, minHeight: 560)
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { AppModel.shared.checkForUpdates(userInitiated: true) }
            }
            CommandGroup(replacing: .newItem) {
                Button("Open…") {
                    switch AppModel.shared.selectedTab {
                    case .tracks: TracksModel.shared.choose()
                    case .merge: MergeModel.shared.choose()
                    default: AppModel.shared.chooseFolder()
                    }
                }
                    .keyboardShortcut("o")
            }
            CommandGroup(replacing: .help) {
                Button("Copy Diagnostics") { AppModel.shared.copyDiagnostics() }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare executable (swift run) rather than from the .app bundle.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Folders dropped on the Dock icon or opened with "Open With".
    func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        Task { @MainActor in AppModel.shared.open(urls) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = MainActor.assumeIsolated { AppModel.shared }
        let converting = MainActor.assumeIsolated { model.isConverting || TracksModel.shared.isSaving || MergeModel.shared.isMerging }
        guard converting else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Stop converting and quit?"
        alert.informativeText = "The file being converted right now won’t be finished."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Keep Converting")
        if alert.runModal() == .alertFirstButtonReturn {
            MainActor.assumeIsolated {
                model.cancel()
                TracksModel.shared.cancel()
                MergeModel.shared.cancel()
            }
            return .terminateNow
        }
        return .terminateCancel
    }
}
