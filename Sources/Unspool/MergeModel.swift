import AppKit
import Observation
import UniformTypeIdentifiers
import UnspoolCore

/// A video waiting in the Merge tab's list.
struct MergeItem: Identifiable, Equatable {
    let id = UUID()
    var url: URL
    var clip: MergeClip?
    var problem: String?
}

enum MergeState: Equatable {
    case idle
    case merging(Double)
    case done(URL, joined: Bool)
    case failed(String)
}

/// The Merge tab: drop several videos, put them in order, get one MKV.
@Observable
@MainActor
final class MergeModel {
    static let shared = MergeModel()

    var items: [MergeItem] = []
    var state: MergeState = .idle
    var quality: Quality = Quality(rawValue: UserDefaults.standard.string(forKey: "mergeQuality") ?? "") ?? .balanced {
        didSet { UserDefaults.standard.set(quality.rawValue, forKey: "mergeQuality") }
    }
    var hardwareEncoder = UserDefaults.standard.bool(forKey: "mergeHardwareEncoder") {
        didSet { UserDefaults.standard.set(hardwareEncoder, forKey: "mergeHardwareEncoder") }
    }

    private var task: Task<Void, Never>?

    var isMerging: Bool { if case .merging = state { return true } else { return false } }
    var isLoading: Bool { items.contains { $0.clip == nil && $0.problem == nil } }
    var clips: [MergeClip] { items.compactMap(\.clip) }
    var plan: MergePlan? { clips.count >= 2 ? VideoMerger.plan(clips) : nil }
    var totalDuration: Double { clips.map(\.duration).reduce(0, +) }
    var totalSize: Int64 { clips.map(\.size).reduce(0, +) }

    var canMerge: Bool { !isMerging && !isLoading && clips.count >= 2 && !items.contains { $0.problem != nil } }

    // MARK: Adding files

    func add(_ urls: [URL]) {
        guard !isMerging else { return }
        if case .done = state { state = .idle }
        if case .failed = state { state = .idle }
        let videos = urls.flatMap { expand($0) }.filter(MediaFiles.isVideoFile)
        for url in videos where !items.contains(where: { $0.url == url }) {
            items.append(MergeItem(url: url))
        }
        probePending()
    }

    /// A dropped folder adds the videos inside it, sorted by name.
    private func expand(_ url: URL) -> [URL] {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return [url] }
        let contents = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil,
                                                                     options: [.skipsHiddenFiles])) ?? []
        return contents.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private func probePending() {
        guard let tools = AppModel.shared.tools else { return }
        for item in items where item.clip == nil && item.problem == nil {
            let id = item.id, url = item.url
            Task {
                do {
                    let clip = try await VideoMerger(tools: tools).probe(url)
                    if let i = items.firstIndex(where: { $0.id == id }) { items[i].clip = clip }
                } catch {
                    Diagnostics.shared.record("Merge: couldn’t read \(url.path)", String(describing: error))
                    if let i = items.firstIndex(where: { $0.id == id }) {
                        items[i].problem = (error as? MergeError)?.localizedDescription ?? "Couldn’t read this file: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.movie, .video, .audiovisualContent, .folder, .mpeg2TransportStream, .avi]
        panel.message = "Choose the videos to merge. You can change their order afterwards."
        panel.prompt = "Add"
        if panel.runModal() == .OK { add(panel.urls) }
    }

    // MARK: Ordering

    func move(from source: IndexSet, to destination: Int) {
        guard !isMerging else { return }
        items.move(fromOffsets: source, toOffset: destination)
        resetResult()
    }

    func move(_ id: UUID, by offset: Int) {
        guard !isMerging, let i = items.firstIndex(where: { $0.id == id }) else { return }
        let j = i + offset
        guard items.indices.contains(j) else { return }
        items.swapAt(i, j)
        resetResult()
    }

    func sortByName() {
        guard !isMerging else { return }
        items.sort { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
        resetResult()
    }

    func remove(_ id: UUID) {
        guard !isMerging else { return }
        items.removeAll { $0.id == id }
        resetResult()
    }

    func clear() {
        guard !isMerging else { return }
        items = []
        state = .idle
    }

    private func resetResult() {
        if case .done = state { state = .idle }
    }

    // MARK: Merging

    func merge() {
        guard canMerge, let tools = AppModel.shared.tools, let suggested = VideoMerger.suggestedOutput(for: clips) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "mkv") ?? .movie]
        panel.directoryURL = suggested.deletingLastPathComponent()
        panel.nameFieldStringValue = suggested.lastPathComponent
        panel.message = "Save the merged video as"
        panel.prompt = "Merge"
        guard panel.runModal() == .OK, var output = panel.url else { return }
        if output.pathExtension.lowercased() != "mkv" { output = output.appendingPathExtension("mkv") }
        if clips.contains(where: { $0.url.standardizedFileURL == output.standardizedFileURL }) {
            state = .failed("Choose a different name: that’s one of the videos being merged.")
            return
        }
        let toMerge = self.clips, chosenQuality = self.quality, hardware = hardwareEncoder
        let needed = (plan?.reencodes == false ? 2 : 1) * totalSize + (64 << 20)
        if let free = try? output.deletingLastPathComponent()
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           free > 0, free < needed {
            state = .failed("Not enough free space on that drive: merging needs about \(TracksModel.bytes(needed)), "
                            + "and \(TracksModel.bytes(free)) is free.")
            return
        }
        state = .merging(0)
        task = Task {
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Merging videos")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            do {
                let result = try await VideoMerger(tools: tools).merge(toMerge, to: output, quality: chosenQuality, hardwareEncoder: hardware) { p in
                    Task { @MainActor in
                        if case .merging = MergeModel.shared.state { MergeModel.shared.state = .merging(p) }
                    }
                }
                state = .done(output, joined: result == .joined)
                NSSound(named: "Glass")?.play()
            } catch {
                state = Task.isCancelled ? .idle : .failed(error.localizedDescription)
            }
            task = nil
        }
    }

    func cancel() {
        task?.cancel()
        state = .idle
    }

    func reveal() {
        if case .done(let url, _) = state { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }
}
