import AppKit
import UnspoolCore

/// Swaps the running app for a freshly downloaded copy and relaunches it.
enum AppInstaller {
    @MainActor
    static func installAndRelaunch(_ newApp: URL) throws {
        let fm = FileManager.default
        var target = Bundle.main.bundleURL
        // A quarantined app run from Downloads runs from a read-only "translocated" copy; install to Applications instead.
        if target.path.contains("/AppTranslocation/") || target.pathExtension != "app" {
            target = URL(fileURLWithPath: "/Applications/Unspool.app")
        }
        let parent = target.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: parent.path) else {
            throw UpdateError.install("Unspool can’t write to \(parent.path). Drag Unspool into Applications, then try again.")
        }

        // Downloads made by the app aren't quarantined, but clear the flag in case.
        let x = Process()
        x.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        x.arguments = ["-dr", "com.apple.quarantine", newApp.path]
        try? x.run()
        x.waitUntilExit()

        // A tiny script waits for this app to quit, swaps the bundles, and opens the new one.
        let script = """
        while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.2; done
        /bin/rm -rf "$2.old"
        if [ -e "$2" ]; then /bin/mv "$2" "$2.old" || exit 1; fi
        if /bin/mv "$3" "$2"; then /bin/rm -rf "$2.old"; else /bin/mv "$2.old" "$2"; fi
        /usr/bin/open "$2"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, "unspool-update", "\(ProcessInfo.processInfo.processIdentifier)", target.path, newApp.path]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        Diagnostics.shared.record("Installing update and relaunching", "\(newApp.path) → \(target.path)")
        quitForUpdate()
    }

    /// Quits so the helper script can swap the app. A polite terminate first; if something
    /// (such as an open sheet) keeps the app alive, exit anyway after two seconds.
    @MainActor
    static func quitForUpdate() {
        for window in NSApp.windows {
            for sheet in window.sheets { window.endSheet(sheet) }
        }
        DispatchQueue.main.async { NSApp.terminate(nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { exit(0) }
    }
}
