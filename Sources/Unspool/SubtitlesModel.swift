import AppKit
import Observation
import UniformTypeIdentifiers
import UnspoolCore

enum SubtitleJobState {
    case waiting
    case running(SubtitleStage)
    case done(SubtitleResult)
    case failed(String)
    case cancelled

    var isFinished: Bool {
        switch self {
        case .done, .failed, .cancelled: return true
        default: return false
        }
    }
}

struct SubtitleItem: Identifiable {
    let id = UUID()
    var url: URL
    var state: SubtitleJobState = .waiting
}

enum ModelState: Equatable {
    case missing
    case downloading(Double)
    case ready
    case failed(String)
}

@Observable
@MainActor
final class SubtitlesModel {
    static let shared = SubtitlesModel()

    var items: [SubtitleItem] = []
    var isRunning = false
    var whisper: WhisperTools? = WhisperTools.locate()
    var modelState: ModelState = ModelStore.allInstalled ? .ready : .missing
    var startedAt: Date?
    var options: SubtitleOptions {
        didSet {
            if let data = try? JSONEncoder().encode(options) { UserDefaults.standard.set(data, forKey: "subtitleOptions") }
        }
    }

    private var task: Task<Void, Never>?
    /// When each item started its transcription pass, for the time-left estimate.
    private var transcriptionStarted: [UUID: Date] = [:]

    /// "about 12 min left", once enough of the video is done to estimate.
    func timeLeft(for id: UUID, fraction: Double) -> String? {
        guard fraction >= 0.03, fraction < 1, let start = transcriptionStarted[id] else { return nil }
        let elapsed = Date().timeIntervalSince(start)
        let remaining = elapsed / fraction * (1 - fraction)
        if remaining < 90 { return "about a minute left" }
        let minutes = Int((remaining / 60).rounded())
        return minutes >= 90 ? String(format: "about %.1f h left", remaining / 3600) : "about \(minutes) min left"
    }
    private var downloadTask: Task<Void, Never>?

    /// Common spoken languages first; Whisper understands ~100.
    static let languages: [(code: String?, name: String)] = {
        let codes = ["en", "it", "fr", "es", "de", "pt", "ja", "zh", "ko", "ru", "nl", "sv", "no", "da", "fi", "pl",
                     "el", "tr", "ar", "he", "hi", "th", "vi", "id", "uk", "cs", "hu", "ro"]
        let named = codes.map { (code: Optional($0), name: Locale.current.localizedString(forLanguageCode: $0)?.capitalized ?? $0) }
        return [(code: nil, name: "Detect automatically")] + named
    }()

    init() {
        if let data = UserDefaults.standard.data(forKey: "subtitleOptions"),
           let saved = try? JSONDecoder().decode(SubtitleOptions.self, from: data) {
            options = saved
        } else {
            options = SubtitleOptions()
        }
    }

    var canStart: Bool {
        !isRunning && whisper != nil && modelState == .ready && items.contains { !$0.state.isFinished }
            && AppModel.shared.tools != nil
    }

    // MARK: Files

    func add(_ urls: [URL]) {
        guard !isRunning else { return }
        items.removeAll { $0.state.isFinished }
        for url in urls where MediaFiles.isVideoFile(url) && !items.contains(where: { $0.url == url }) {
            items.append(SubtitleItem(url: url))
        }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.movie, .video, .audiovisualContent, .avi, .mpeg2TransportStream]
        panel.message = "Choose videos to make English subtitles for."
        if panel.runModal() == .OK { add(panel.urls) }
    }

    func remove(_ id: UUID) {
        guard !isRunning else { return }
        items.removeAll { $0.id == id }
    }

    func clear() {
        guard !isRunning else { return }
        items = []
    }

    // MARK: Model download

    func downloadModels() {
        if case .downloading = modelState { return }
        modelState = .downloading(0)
        downloadTask = Task {
            do {
                try await ModelStore.installAll { p in
                    Task { @MainActor in
                        if case .downloading = SubtitlesModel.shared.modelState { SubtitlesModel.shared.modelState = .downloading(p) }
                    }
                }
                modelState = ModelStore.allInstalled ? .ready : .failed("The download didn’t complete.")
            } catch is CancellationError {
                modelState = .missing
            } catch {
                modelState = Task.isCancelled ? .missing : .failed(error.localizedDescription)
                Diagnostics.shared.record("Model download failed", String(describing: error))
            }
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
        modelState = .missing
    }

    // MARK: Running

    func start() {
        guard canStart, let tools = AppModel.shared.tools, let whisper else { return }
        isRunning = true
        startedAt = Date()
        let engine = SubtitleEngine(tools: tools, whisper: whisper, options: options)
        let queue = items.filter { !$0.state.isFinished }
        task = Task {
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Creating subtitles")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            for item in queue {
                let id = item.id
                @MainActor func set(_ s: SubtitleJobState) { if let i = items.firstIndex(where: { $0.id == id }) { items[i].state = s } }
                if Task.isCancelled { set(.cancelled); continue }
                set(.running(.preparingAudio))
                let folder = Self.outputFolder(for: item.url)
                do {
                    let result = try await engine.run(item.url, outputFolder: folder) { stage in
                        Task { @MainActor in
                            let m = SubtitlesModel.shared
                            if let i = m.items.firstIndex(where: { $0.id == id }), !m.items[i].state.isFinished {
                                if case .transcribing = stage, m.transcriptionStarted[id] == nil { m.transcriptionStarted[id] = Date() }
                                m.items[i].state = .running(stage)
                            }
                        }
                    }
                    set(.done(result))
                } catch {
                    set(Task.isCancelled ? .cancelled : .failed(error.localizedDescription))
                }
            }
            isRunning = false
            task = nil
            if items.contains(where: { if case .done = $0.state { return true } else { return false } }) {
                NSSound(named: "Glass")?.play()
                NSApp.requestUserAttention(.informationalRequest)
            }
        }
    }

    func cancel() {
        task?.cancel()
        for i in items.indices where !items[i].state.isFinished {
            if case .running = items[i].state { items[i].state = .cancelled }
        }
    }

    /// Subtitles go next to the video (what players like VLC and Plex expect); if that folder
    /// can't be written, they go to the Movies folder.
    static func outputFolder(for video: URL) -> URL {
        let folder = video.deletingLastPathComponent()
        if FileManager.default.isWritableFile(atPath: folder.path) { return folder }
        return FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first ?? folder
    }

    func copyReport(_ item: SubtitleItem) {
        guard case .done(let result) = item.state else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(result.report(fileName: item.url.lastPathComponent), forType: .string)
        AppModel.shared.showToast("Report copied.")
    }

    func reveal(_ item: SubtitleItem) {
        guard case .done(let result) = item.state else { return }
        let urls = [result.srtURL, result.originalSRTURL, result.embeddedURL].compactMap { $0 }
        NSWorkspace.shared.activateFileViewerSelecting(urls.isEmpty ? [item.url] : urls)
    }
}
