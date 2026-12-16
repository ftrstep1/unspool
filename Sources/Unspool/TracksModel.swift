import AppKit
import Observation
import UniformTypeIdentifiers
import UnspoolCore

enum TrackSaveState: Equatable {
    case idle
    case saving(Double)
    case done(URL)
    case failed(String)
}

/// The Tracks tab: open one MKV, untick the audio and subtitle tracks you don't want, save.
@Observable
@MainActor
final class TracksModel {
    static let shared = TracksModel()

    var file: TrackFile?
    var isLoading = false
    var loadError: String?
    var keep: Set<Int> = []
    var defaultAudio: Int?
    var defaultSubtitle: Int?
    var saveState: TrackSaveState = .idle
    var replaceOriginal = UserDefaults.standard.bool(forKey: "tracksReplaceOriginal") {
        didSet { UserDefaults.standard.set(replaceOriginal, forKey: "tracksReplaceOriginal") }
    }

    private var task: Task<Void, Never>?

    var isSaving: Bool { if case .saving = saveState { return true } else { return false } }

    // MARK: Opening

    func open(_ urls: [URL]) {
        guard !isSaving else { return }
        guard let url = urls.first(where: TrackEditor.isMKV) else {
            if let first = urls.first { loadError = "\(first.lastPathComponent) isn’t an MKV file. Drop a .mkv file here." }
            return
        }
        load(url)
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let mkv = UTType(filenameExtension: "mkv") { panel.allowedContentTypes = [mkv] }
        panel.message = "Choose an MKV to remove audio or subtitle tracks from."
        if panel.runModal() == .OK { open(panel.urls) }
    }

    private func load(_ url: URL, keepSaveState: Bool = false) {
        guard let tools = AppModel.shared.tools else { loadError = "ffmpeg is missing from this copy of Unspool."; return }
        isLoading = true
        loadError = nil
        if !keepSaveState { saveState = .idle }
        Task {
            do {
                let info = try await TrackEditor(tools: tools).probe(url)
                file = info
                let all = TrackSelection(keepingEverythingIn: info)
                keep = all.keep
                defaultAudio = all.defaultAudio
                defaultSubtitle = all.defaultSubtitle
            } catch {
                loadError = "Couldn’t read \(url.lastPathComponent): \(error.localizedDescription)"
                Diagnostics.shared.record("Tracks: couldn’t open \(url.path)", String(describing: error))
            }
            isLoading = false
        }
    }

    func clear() {
        guard !isSaving else { return }
        file = nil
        loadError = nil
        saveState = .idle
    }

    // MARK: Choosing tracks

    func isKept(_ track: Track) -> Bool { keep.contains(track.index) }

    func setKept(_ track: Track, _ kept: Bool) {
        if kept { keep.insert(track.index) } else { keep.remove(track.index) }
        fixDefaults()
        if case .done = saveState { saveState = .idle }
    }

    /// Ticks only the tracks of this type in `language` (e.g. keep only English audio).
    func keepOnly(_ type: String, language: String?) {
        guard let file else { return }
        for t in file.tracks where t.type == type {
            if t.language == language { keep.insert(t.index) } else { keep.remove(t.index) }
        }
        fixDefaults()
    }

    func setAll(_ type: String, kept: Bool) {
        guard let file else { return }
        for t in file.tracks where t.type == type {
            if kept { keep.insert(t.index) } else { keep.remove(t.index) }
        }
        fixDefaults()
    }

    /// Languages present among tracks of a type, in file order.
    func languages(_ type: String) -> [String?] {
        var seen: [String?] = []
        for t in file?.tracks ?? [] where t.type == type && !seen.contains(t.language) { seen.append(t.language) }
        return seen
    }

    private func fixDefaults() {
        guard let file else { return }
        let keptAudio = file.audio.filter { keep.contains($0.index) }
        if !keptAudio.contains(where: { $0.index == defaultAudio }) { defaultAudio = keptAudio.first?.index }
        if let s = defaultSubtitle, !keep.contains(s) { defaultSubtitle = nil }
    }

    var keptAudio: [Track] { file?.audio.filter { keep.contains($0.index) } ?? [] }
    var keptSubtitles: [Track] { file?.subtitles.filter { keep.contains($0.index) } ?? [] }

    /// "Removing 2 audio tracks and 3 subtitle tracks."
    var changeSummary: String {
        guard let file else { return "" }
        let a = file.audio.count - keptAudio.count
        let s = file.subtitles.count - keptSubtitles.count
        func n(_ c: Int, _ what: String) -> String { "\(c) \(what) track\(c == 1 ? "" : "s")" }
        switch (a, s) {
        case (0, 0): return "Keeping every track."
        case (_, 0): return "Removing \(n(a, "audio"))."
        case (0, _): return "Removing \(n(s, "subtitle"))."
        default: return "Removing \(n(a, "audio")) and \(n(s, "subtitle"))."
        }
    }

    var canSave: Bool {
        guard let file, !isSaving, !isLoading else { return false }
        return !file.video.isEmpty || !keptAudio.isEmpty
    }

    // MARK: Saving

    func save() {
        guard canSave, let file, let tools = AppModel.shared.tools else { return }
        let selection = TrackSelection(keep: keep, defaultAudio: defaultAudio, defaultSubtitle: defaultSubtitle)
        let replace = replaceOriginal
        let output = TrackEditor.suggestedOutput(for: file.url)
        if let free = try? file.url.deletingLastPathComponent()
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           free > 0, free < file.size + (64 << 20) {
            saveState = .failed("Not enough free space on that drive: saving needs about \(Self.bytes(file.size)), "
                                + "and \(Self.bytes(free)) is free.")
            return
        }
        saveState = .saving(0)
        task = Task {
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Saving MKV tracks")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            do {
                let saved = try await TrackEditor(tools: tools).save(
                    file, selection: selection, to: output, replaceOriginal: replace) { p in
                        Task { @MainActor in
                            if case .saving = TracksModel.shared.saveState { TracksModel.shared.saveState = .saving(p) }
                        }
                    }
                saveState = .done(saved)
                NSSound(named: "Glass")?.play()
                load(saved, keepSaveState: true)
            } catch {
                saveState = Task.isCancelled ? .idle : .failed(error.localizedDescription)
            }
            task = nil
        }
    }

    func cancel() {
        task?.cancel()
        saveState = .idle
    }

    func reveal() {
        if case .done(let url) = saveState { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    static func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }
}
