import AppKit
import UniformTypeIdentifiers
import Observation
import SwiftUI
import UnspoolCore

enum JobState: Equatable {
    case waiting
    case analyzing
    case converting(Double)
    case done
    case failed(String)
    case cancelled

    var isFinished: Bool {
        switch self {
        case .done, .failed, .cancelled: return true
        default: return false
        }
    }
}

enum UpdateState: Equatable {
    case idle
    case checking
    case upToDate
    case available(UpdateInfo)
    case installing(UpdateInfo)
    case failed(String)
}

enum AppTab: Hashable { case convert, subtitles }

/// An ordinary video file queued in the Convert tab.
struct FileItem: Identifiable, Equatable {
    let id = UUID()
    var url: URL
    var info: MediaInfo?
    var problem: String?
    var output: URL?
    var state: JobState = .waiting
}

struct Job: Identifiable, Equatable {
    var id: Int { titleNumber }
    var titleNumber: Int
    var output: URL
    var state: JobState = .waiting
}

@Observable
@MainActor
final class AppModel {
    static let shared = AppModel()

    var disc: DVDDisc?
    var files: [FileItem] = []
    var selectedTab: AppTab = .convert
    var isLoading = false
    var loadError: String?
    var selected: Set<Int> = []
    var jobs: [Int: Job] = [:]
    var isConverting = false
    var tools: FFmpegTools? = FFmpegTools.locate()

    var options: ConversionOptions {
        didSet { save() }
    }
    var outputFolder: URL {
        didSet { UserDefaults.standard.set(outputFolder.path, forKey: "outputFolder") }
    }

    private var conversionTask: Task<Void, Never>?
    var toast: String?
    var updateState: UpdateState = .idle
    var showUpdateSheet = false
    var installStep = ""
    private var installTask: Task<Void, Never>?
    var isCollectingDiagnostics = false

    init() {
        if let data = UserDefaults.standard.data(forKey: "options"),
           let saved = try? JSONDecoder().decode(ConversionOptions.self, from: data) {
            options = saved
        } else {
            options = ConversionOptions()
        }
        if let path = UserDefaults.standard.string(forKey: "outputFolder"),
           FileManager.default.fileExists(atPath: path) {
            outputFolder = URL(fileURLWithPath: path)
        } else {
            outputFolder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(options) {
            UserDefaults.standard.set(data, forKey: "options")
        }
    }

    // MARK: - Loading

    func load(_ url: URL) {
        guard !isConverting else { return }
        isLoading = true
        loadError = nil
        Task {
            let result = await Task.detached { Result { try DVDScanner.scan(url) } }.value
            isLoading = false
            switch result {
            case .success(let disc):
                self.disc = disc
                self.jobs = [:]
                self.selected = disc.mainTitle.map { [$0.number] } ?? []
                NSDocumentController.shared.noteNewRecentDocumentURL(url)
            case .failure(let error):
                self.loadError = error.localizedDescription
                Diagnostics.shared.record("Couldn’t open \(url.path)", String(describing: error))
            }
        }
    }

    /// Drops and Open: a folder is treated as a DVD, video files are queued for conversion.
    func open(_ urls: [URL]) {
        guard !isConverting else { return }
        let videos = urls.filter { MediaFiles.isVideoFile($0) }
        if !videos.isEmpty {
            addFiles(videos)
        } else if let first = urls.first {
            load(first)
        }
    }

    func addFiles(_ urls: [URL]) {
        disc = nil
        jobs = [:]
        loadError = nil
        files.removeAll { $0.state.isFinished }
        for url in urls where !files.contains(where: { $0.url == url }) {
            files.append(FileItem(url: url))
        }
        guard let tools else { return }
        for item in files where item.info == nil && item.problem == nil {
            let id = item.id, url = item.url
            Task {
                do {
                    let info = try await MediaProbe.probe(url, tools: tools)
                    if let i = files.firstIndex(where: { $0.id == id }) { files[i].info = info }
                } catch {
                    if let i = files.firstIndex(where: { $0.id == id }) { files[i].problem = error.localizedDescription }
                }
            }
        }
    }

    func removeFile(_ id: UUID) {
        guard !isConverting else { return }
        files.removeAll { $0.id == id }
    }

    func clearFiles() {
        guard !isConverting else { return }
        files = []
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.movie, .video, .audiovisualContent, .folder, .mpeg2TransportStream, .avi]
        panel.message = "Choose a VIDEO_TS folder (or the disc containing one), or video files to convert."
        panel.prompt = "Open"
        if panel.runModal() == .OK { open(panel.urls) }
    }

    func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = outputFolder
        panel.prompt = "Save Here"
        if panel.runModal() == .OK, let url = panel.url { outputFolder = url }
    }

    func closeDisc() {
        guard !isConverting else { return }
        disc = nil
        jobs = [:]
        selected = []
    }

    // MARK: - Converting

    func outputURL(for title: DVDTitle, in disc: DVDDisc, taken: Set<String>) -> URL {
        let ext = options.format.fileExtension
        let isOnlyMain = selected.count == 1 && title.number == disc.mainTitle?.number
        let base = isOnlyMain ? disc.name : String(format: "%@ - Title %02d", disc.name, title.number)
        let safe = base.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        var name = "\(safe).\(ext)"
        var n = 2
        while FileManager.default.fileExists(atPath: outputFolder.appendingPathComponent(name).path) || taken.contains(name) {
            name = "\(safe) (\(n)).\(ext)"
            n += 1
        }
        return outputFolder.appendingPathComponent(name)
    }

    var canConvert: Bool {
        if disc != nil { return !selected.isEmpty }
        return files.contains { $0.info != nil }
    }

    var convertCount: Int {
        disc != nil ? selected.count : files.filter { $0.info != nil }.count
    }

    func fileOutputURL(for item: FileItem, taken: Set<String>) -> URL {
        let ext = options.format.fileExtension
        let stem = item.url.deletingPathExtension().lastPathComponent
        var name = "\(stem).\(ext)"
        var n = 2
        func clash(_ name: String) -> Bool {
            let candidate = outputFolder.appendingPathComponent(name)
            return candidate.standardizedFileURL == item.url.standardizedFileURL
                || FileManager.default.fileExists(atPath: candidate.path) || taken.contains(name)
        }
        if clash(name) { name = "\(stem) (converted).\(ext)" }
        while clash(name) {
            name = "\(stem) (converted \(n)).\(ext)"
            n += 1
        }
        return outputFolder.appendingPathComponent(name)
    }

    func startFileConversion() {
        guard let tools, !isConverting else { return }
        var taken: Set<String> = []
        for i in files.indices {
            files[i].state = .waiting
            files[i].output = nil
            guard files[i].info != nil else { continue }
            let out = fileOutputURL(for: files[i], taken: taken)
            taken.insert(out.lastPathComponent)
            files[i].output = out
        }
        isConverting = true
        let converter = MediaConverter(tools: tools, options: options)
        let queue = files.filter { $0.info != nil && $0.output != nil }

        conversionTask = Task {
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Converting videos")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            for item in queue {
                let id = item.id
                @MainActor func set(_ s: JobState) { if let i = files.firstIndex(where: { $0.id == id }) { files[i].state = s } }
                if Task.isCancelled { set(.cancelled); continue }
                set(.converting(0))
                do {
                    try await converter.convert(item.info!, to: item.output!) { f in
                        Task { @MainActor in
                            let model = AppModel.shared
                            if let i = model.files.firstIndex(where: { $0.id == id }), !model.files[i].state.isFinished {
                                model.files[i].state = .converting(f)
                            }
                        }
                    }
                    set(.done)
                } catch {
                    set(Task.isCancelled ? .cancelled : .failed(error.localizedDescription))
                }
            }
            isConverting = false
            conversionTask = nil
            if files.contains(where: { $0.state == .done }) {
                NSSound(named: "Glass")?.play()
                NSApp.requestUserAttention(.informationalRequest)
            }
        }
    }

    func startConversion() {
        if disc == nil { startFileConversion(); return }
        guard let disc, let tools, !selected.isEmpty, !isConverting else { return }
        let titles = disc.titles.filter { selected.contains($0.number) }
        var taken: Set<String> = []
        var newJobs: [Int: Job] = [:]
        for t in titles {
            let url = outputURL(for: t, in: disc, taken: taken)
            taken.insert(url.lastPathComponent)
            newJobs[t.number] = Job(titleNumber: t.number, output: url)
        }
        jobs = newJobs
        isConverting = true
        let converter = Converter(tools: tools, options: options)

        conversionTask = Task {
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Converting DVD titles")
            defer { ProcessInfo.processInfo.endActivity(activity) }

            for t in titles {
                guard let job = jobs[t.number] else { continue }
                if Task.isCancelled { jobs[t.number]?.state = .cancelled; continue }
                do {
                    try await converter.convert(title: t, disc: disc, to: job.output) { stage in
                        Task { @MainActor in
                            let model = AppModel.shared
                            guard model.jobs[t.number]?.state.isFinished == false else { return }
                            switch stage {
                            case .analyzing: model.jobs[t.number]?.state = .analyzing
                            case .converting(let f): model.jobs[t.number]?.state = .converting(f)
                            }
                        }
                    }
                    jobs[t.number]?.state = .done
                } catch is CancellationError {
                    jobs[t.number]?.state = .cancelled
                } catch {
                    jobs[t.number]?.state = Task.isCancelled ? .cancelled : .failed(error.localizedDescription)
                }
            }
            isConverting = false
            conversionTask = nil
            if jobs.values.contains(where: { $0.state == .done }) {
                NSSound(named: "Glass")?.play()
                NSApp.requestUserAttention(.informationalRequest)
            }
        }
    }

    func cancel() {
        conversionTask?.cancel()
        for (k, job) in jobs where !job.state.isFinished { jobs[k]?.state = .cancelled }
        for i in files.indices where !files[i].state.isFinished && files[i].output != nil { files[i].state = .cancelled }
    }

    func revealOutputs() {
        let done = jobs.values.filter { $0.state == .done }.map(\.output)
            + files.filter { $0.state == .done }.compactMap(\.output)
        if done.isEmpty {
            NSWorkspace.shared.open(outputFolder)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(done)
        }
    }

    // MARK: - Updates

    var availableUpdate: UpdateInfo? {
        switch updateState {
        case .available(let info), .installing(let info): return info
        default: return nil
        }
    }

    /// `userInitiated` shows the result even when there's nothing new; the automatic check at launch stays quiet.
    func checkForUpdates(userInitiated: Bool) {
        if case .checking = updateState { return }
        if case .installing = updateState { return }
        updateState = .checking
        if userInitiated { showUpdateSheet = true }
        Task {
            do {
                if let info = try await Updater.check(token: nil) {
                    updateState = .available(info)
                } else {
                    updateState = .upToDate
                }
            } catch {
                Diagnostics.shared.record("Update check failed", String(describing: error))
                updateState = userInitiated ? .failed(error.localizedDescription) : .idle
            }
        }
    }

    func installUpdate() {
        guard case .available(let info) = updateState, !isConverting else { return }
        updateState = .installing(info)
        installStep = "Downloading…"
        installTask = Task {
            do {
                let zip = try await Updater.download(info, token: nil)
                try Task.checkCancellation()
                installStep = "Unpacking…"
                let app = try await Task.detached { try Updater.extract(zip) }.value
                try Task.checkCancellation()
                installStep = "Restarting Unspool…"
                try AppInstaller.installAndRelaunch(app)
            } catch is CancellationError {
                updateState = .available(info)
            } catch {
                if Task.isCancelled { updateState = .available(info); return }
                Diagnostics.shared.record("Update install failed", String(describing: error))
                updateState = .failed(error.localizedDescription)
            }
        }
    }

    func cancelUpdateInstall() {
        installTask?.cancel()
        installTask = nil
        if case .installing(let info) = updateState { updateState = .available(info) }
    }

    // MARK: - Diagnostics

    /// Copies a full plain-text report (environment, disc structure, every ffmpeg command and its
    /// error output) to the clipboard, ready to paste into a chat or email.
    func copyDiagnostics() {
        guard !isCollectingDiagnostics else { return }
        isCollectingDiagnostics = true
        let disc = self.disc, tools = self.tools, folder = self.outputFolder
        var extra: [String] = []
        extra.append("Selected titles: \(selected.sorted().map(String.init).joined(separator: ", "))")
        extra.append("Options: \(options.format.rawValue), quality \(options.quality.rawValue), deinterlace \(options.deinterlace.rawValue), hardware \(options.hardwareEncoder), subtitles \(options.includeSubtitles)")
        for job in jobs.values.sorted(by: { $0.titleNumber < $1.titleNumber }) {
            extra.append("Job title \(job.titleNumber) → \(job.output.lastPathComponent): \(job.state)")
        }
        if let loadError { extra.append("Last open error: \(loadError)") }
        Task {
            let report = await Task.detached {
                Diagnostics.report(disc: disc, tools: tools, outputFolder: folder, extra: extra)
            }.value
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(report, forType: .string)
            isCollectingDiagnostics = false
            showToast("Diagnostics copied. Paste them into the chat with ⌘V.")
        }
    }

    func showToast(_ text: String) {
        toast = text
        Task {
            try? await Task.sleep(for: .seconds(4))
            if toast == text { toast = nil }
        }
    }

    var overallProgress: Double {
        if disc == nil {
            let active = files.filter { $0.output != nil }
            guard !active.isEmpty else { return 0 }
            return active.reduce(0.0) { sum, f in
                switch f.state {
                case .converting(let p): return sum + p
                case .done, .failed, .cancelled: return sum + 1
                default: return sum
                }
            } / Double(active.count)
        }
        let active = jobs.values
        guard !active.isEmpty else { return 0 }
        let sum = active.reduce(0.0) { sum, job in
            switch job.state {
            case .converting(let f): return sum + f
            case .done, .failed, .cancelled: return sum + 1
            default: return sum
            }
        }
        return sum / Double(active.count)
    }
}
