import AppKit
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
            }
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a VIDEO_TS folder, or the folder or disc that contains one."
        panel.prompt = "Open"
        if panel.runModal() == .OK, let url = panel.url { load(url) }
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

    func startConversion() {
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
    }

    func revealOutputs() {
        let done = jobs.values.filter { $0.state == .done }.map(\.output)
        if done.isEmpty {
            NSWorkspace.shared.open(outputFolder)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(done)
        }
    }

    var overallProgress: Double {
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
