import Foundation

/// Keeps a record of what Unspool did (every ffmpeg/ffprobe run, its exit code and error output)
/// so a full report can be copied with one click when something goes wrong.
public final class Diagnostics: @unchecked Sendable {
    public static let shared = Diagnostics()

    public struct Entry {
        public var date: Date
        public var title: String
        public var body: String
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private let maxEntries = 40
    private let maxBody = 24_000

    public func record(_ title: String, _ body: String = "") {
        lock.lock(); defer { lock.unlock() }
        var text = body
        if text.count > maxBody {
            text = "…(trimmed \(text.count - maxBody) characters)…\n" + String(text.suffix(maxBody))
        }
        entries.append(Entry(date: Date(), title: title, body: text))
        if entries.count > maxEntries { entries.removeFirst(entries.count - maxEntries) }
    }

    public func clear() {
        lock.lock(); entries.removeAll(); lock.unlock()
    }

    public var log: [Entry] {
        lock.lock(); defer { lock.unlock() }
        return entries
    }

    // MARK: - Report

    /// Builds the plain-text report. `disc` and `extra` are optional context from the app.
    public static func report(disc: DVDDisc?, tools: FFmpegTools?, outputFolder: URL?, extra: [String] = []) -> String {
        var r: [String] = []
        let iso = ISO8601DateFormatter()
        r.append("=== Unspool diagnostics ===")
        r.append("Generated: \(iso.string(from: Date()))")

        // Environment
        r.append("")
        r.append("--- Environment ---")
        let info = Bundle.main.infoDictionary ?? [:]
        r.append("App version: \(info["CFBundleShortVersionString"] ?? "dev") (\(info["CFBundleVersion"] ?? "?"))")
        r.append("macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        r.append("CPU architecture of this build: \(buildArchitecture)")
        r.append("App location: \(Bundle.main.bundlePath)")
        if Bundle.main.bundlePath.contains("/AppTranslocation/") {
            r.append("NOTE: macOS is running the app from a temporary 'translocated' copy. Move Unspool to Applications.")
        }
        if let tools {
            r.append("ffmpeg: \(tools.ffmpeg.path)")
            r.append("ffprobe: \(tools.ffprobe.path)")
            for url in [tools.ffmpeg, tools.ffprobe] {
                if let q = quarantine(url) { r.append("  quarantine flag on \(url.lastPathComponent): \(q)") }
            }
            r.append("ffmpeg -version: \(toolVersion(tools.ffmpeg))")
        } else {
            r.append("ffmpeg: NOT FOUND")
        }
        if let w = WhisperTools.locate() {
            r.append("whisper-cli: \(w.whisper.path)")
        } else {
            r.append("whisper-cli: not included")
        }
        r.append("Speech model: \(ModelStore.isInstalled(.largeV3) ? "installed" : "not installed") (\(ModelStore.path(.largeV3).path))")
        r.append("Voice-detection model: \(ModelStore.isInstalled(.vad) ? "installed" : "not installed")")
        if let outputFolder {
            let fm = FileManager.default
            r.append("Output folder: \(outputFolder.path) (writable: \(fm.isWritableFile(atPath: outputFolder.path)))")
            if let free = try? outputFolder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage {
                r.append("Free space there: \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file))")
            }
        }
        r += extra

        // Disc
        r.append("")
        r.append("--- Disc ---")
        if let disc {
            r.append(contentsOf: discReport(disc))
        } else {
            r.append("No disc loaded.")
        }

        // Log
        r.append("")
        r.append("--- Activity log (most recent last) ---")
        let entries = shared.log
        if entries.isEmpty { r.append("(empty)") }
        let time = DateFormatter()
        time.dateFormat = "HH:mm:ss"
        for e in entries {
            r.append("[\(time.string(from: e.date))] \(e.title)")
            if !e.body.isEmpty {
                r.append(e.body.split(separator: "\n", omittingEmptySubsequences: false).map { "    " + $0 }.joined(separator: "\n"))
            }
        }
        r.append("")
        r.append("=== end ===")
        return r.joined(separator: "\n")
    }

    static func discReport(_ disc: DVDDisc) -> [String] {
        var r: [String] = []
        r.append("Name: \(disc.name)")
        r.append("VIDEO_TS: \(disc.videoTSURL.path)")
        let fm = FileManager.default
        let readable = fm.isReadableFile(atPath: disc.videoTSURL.path)
        r.append("Folder readable: \(readable)")
        if let items = try? fm.contentsOfDirectory(at: disc.videoTSURL, includingPropertiesForKeys: [.fileSizeKey]) {
            r.append("Files:")
            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let size = (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
                let note = size >= 0 && size % 2048 != 0 && item.pathExtension.uppercased() == "VOB" ? "  (not a whole number of sectors)" : ""
                r.append("  \(item.lastPathComponent)  \(size) bytes\(note)")
            }
        } else {
            r.append("Files: (could not list the folder)")
        }
        for w in disc.warnings { r.append("Warning: \(w)") }
        for t in disc.titles {
            r.append("Title \(t.number): set \(t.titleSet), \(t.formattedDuration) (\(String(format: "%.2f", t.duration)) s), \(t.cells.count) cells, \(t.totalBytes) bytes, angles \(t.angles)\(t.isFallback ? ", FALLBACK (no index)" : "")")
            r.append("  video: \(t.standard?.rawValue ?? "?") \(t.width.map(String.init) ?? "?")x\(t.height.map(String.init) ?? "?") \(t.aspect?.rawValue ?? "?")")
            r.append("  chapters: " + t.chapterStarts.map { String(format: "%.1f", $0) }.joined(separator: ", "))
            for a in t.audioTracks {
                r.append("  audio id 0x\(String(a.ffmpegStreamID, radix: 16)): \(a.codec.rawValue) \(a.channels)ch lang=\(a.languageCode ?? "-")")
            }
            for s in t.subtitleTracks {
                r.append("  subtitle id 0x\(String(s.ffmpegStreamID, radix: 16)): lang=\(s.languageCode ?? "-")")
            }
            r.append("  palette: \(t.subtitlePalette == nil ? "none" : "yes")")
            let cells = t.cells.prefix(12).map { "\($0.firstSector)-\($0.lastSector) (\(String(format: "%.1f", $0.duration))s)" }
            r.append("  cells: " + cells.joined(separator: ", ") + (t.cells.count > 12 ? ", …" : ""))
        }
        return r
    }

    static var buildArchitecture: String {
        #if arch(arm64)
        return "arm64 (Apple Silicon)"
        #elseif arch(x86_64)
        return "x86_64 (Intel)" + (isTranslated ? " running under Rosetta" : "")
        #else
        return "unknown"
        #endif
    }

    public static var isTranslated: Bool {
        #if canImport(Darwin)
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("sysctl.proc_translated", &value, &size, nil, 0) == 0 && value == 1
        #else
        return false
        #endif
    }

    static func quarantine(_ url: URL) -> String? {
        #if canImport(Darwin)
        let name = "com.apple.quarantine"
        let length = getxattr(url.path, name, nil, 0, 0, 0)
        guard length > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: length)
        _ = getxattr(url.path, name, &buffer, length, 0, 0)
        return String(decoding: buffer, as: UTF8.self)
        #else
        return nil
        #endif
    }

    /// Runs `tool -version` synchronously (quick) and returns the first line or the failure.
    static func toolVersion(_ tool: URL) -> String {
        let p = Process()
        p.executableURL = tool
        p.arguments = ["-hide_banner", "-version"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        do {
            try p.run()
        } catch {
            return "FAILED TO LAUNCH: \(error.localizedDescription)"
        }
        try? out.fileHandleForWriting.close()
        let data = (try? out.fileHandleForReading.readToEnd()) ?? Data()
        p.waitUntilExit()
        let first = String(decoding: data, as: UTF8.self).split(separator: "\n").first.map(String.init) ?? ""
        if p.terminationReason == .uncaughtSignal {
            return "KILLED by signal \(p.terminationStatus) (macOS may be blocking it). Output: \(first)"
        }
        return p.terminationStatus == 0 ? first : "exit \(p.terminationStatus): \(first)"
    }
}
