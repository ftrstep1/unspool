import Foundation

public enum OutputFormat: String, CaseIterable, Identifiable, Sendable, Codable {
    case mkvCopy, mp4H264, mp4HEVC

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .mkvCopy: return "MKV · Original quality"
        case .mp4H264: return "MP4 · H.264"
        case .mp4HEVC: return "MP4 · H.265 (smaller)"
        }
    }

    public var detail: String {
        switch self {
        case .mkvCopy: return "Copies video and every audio and subtitle track without re-encoding. Takes about as long as copying the files."
        case .mp4H264: return "Re-encodes for phones, TVs and anything else. Slower. DVD subtitles aren’t kept, since MP4 can’t hold them."
        case .mp4HEVC: return "Re-encodes to about half the size of H.264. Slowest. DVD subtitles aren’t kept, since MP4 can’t hold them."
        }
    }

    public var fileExtension: String { self == .mkvCopy ? "mkv" : "mp4" }
    public var reencodes: Bool { self != .mkvCopy }
}

public enum Deinterlace: String, CaseIterable, Identifiable, Sendable, Codable {
    case auto, always, off
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .auto: return "Automatic"
        case .always: return "Always"
        case .off: return "Off"
        }
    }
}

public enum Quality: String, CaseIterable, Identifiable, Sendable, Codable {
    case high, balanced, small
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .high: return "High"
        case .balanced: return "Balanced"
        case .small: return "Smaller file"
        }
    }
    var x264CRF: Int { [Quality.high: 18, .balanced: 20, .small: 23][self]! }
    var x265CRF: Int { [Quality.high: 20, .balanced: 23, .small: 26][self]! }
    var videoToolboxQ: Int { [Quality.high: 70, .balanced: 62, .small: 52][self]! }
}

public struct ConversionOptions: Sendable, Codable, Equatable {
    public var format: OutputFormat = .mkvCopy
    public var deinterlace: Deinterlace = .auto
    public var quality: Quality = .balanced
    public var hardwareEncoder: Bool = false
    public var includeSubtitles: Bool = true

    public init() {}
}

public enum ConversionStage: Sendable, Equatable {
    case analyzing
    case converting(fraction: Double)
}

/// A stream ffprobe found in the title's program stream.
struct ProbedStream {
    var id: Int
    var type: String
    var codec: String
    var channels: Int?
}

public struct Converter {
    public var tools: FFmpegTools
    public var options: ConversionOptions

    public init(tools: FFmpegTools, options: ConversionOptions) {
        self.tools = tools
        self.options = options
    }

    static let probeBytes: Int64 = 200_000_000
    static let probeArgs = ["-probesize", "200000000", "-analyzeduration", "200000000"]

    /// Converts one title to `output`. Writes to a temporary name first and moves into place when done,
    /// so a cancelled or failed run never leaves a half-written file with the real name.
    public func convert(
        title: DVDTitle,
        disc: DVDDisc,
        to output: URL,
        stage: @escaping @Sendable (ConversionStage) -> Void
    ) async throws {
        stage(.analyzing)
        Diagnostics.shared.record("Converting title \(title.number) → \(output.path)",
                                  "options: \(options.format.rawValue), quality \(options.quality.rawValue), deinterlace \(options.deinterlace.rawValue), hardware \(options.hardwareEncoder), subtitles \(options.includeSubtitles)")
        let streams: [ProbedStream]
        do {
            streams = try await probe(title: title, disc: disc)
        } catch {
            Diagnostics.shared.record("Title \(title.number) failed while analyzing", String(describing: error))
            throw error
        }
        guard let video = streams.first(where: { $0.type == "video" }) else {
            throw DVDError.badIFO("no video stream was found in title \(title.number)")
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("Unspool-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let metadataFile = tmpDir.appendingPathComponent("chapters.txt")
        try Self.ffmetadata(title: title, discName: disc.name).write(to: metadataFile, atomically: true, encoding: .utf8)

        let partial = output.deletingLastPathComponent()
            .appendingPathComponent(".\(output.deletingPathExtension().lastPathComponent).partial.\(output.pathExtension)")
        try? FileManager.default.removeItem(at: partial)

        let args = arguments(title: title, video: video, streams: streams, metadataFile: metadataFile, output: partial)
        let stream = try TitleStream(title: title, videoTSURL: disc.videoTSURL)
        let total = max(stream.totalBytes, 1)
        stage(.converting(fraction: 0))

        do {
            let result = try await ProcessRunner.run(tools.ffmpeg, args, input: stream) { sent in
                stage(.converting(fraction: min(Double(sent) / Double(total), 0.999)))
            }
            try Task.checkCancellation()
            guard result.status == 0 else {
                throw ProcessFailure(tool: "ffmpeg", status: result.status, log: result.stderr, killedBySignal: result.killedBySignal)
            }
            try? FileManager.default.removeItem(at: output)
            try FileManager.default.moveItem(at: partial, to: output)
            stage(.converting(fraction: 1))
        } catch {
            try? FileManager.default.removeItem(at: partial)
            Diagnostics.shared.record("Title \(title.number) failed", String(describing: error))
            throw error
        }
    }

    func probe(title: DVDTitle, disc: DVDDisc) async throws -> [ProbedStream] {
        let stream = try TitleStream(title: title, videoTSURL: disc.videoTSURL)
        let args = ["-v", "error", "-fflags", "+genpts"] + Self.probeArgs +
            ["-f", "mpeg", "-i", "pipe:0", "-show_entries", "stream=id,codec_type,codec_name,channels", "-of", "json"]
        let result = try await ProcessRunner.run(tools.ffprobe, args, input: stream, inputLimit: Self.probeBytes)
        try Task.checkCancellation()
        guard result.status == 0 else {
            throw ProcessFailure(tool: "ffprobe", status: result.status, log: result.stderr, killedBySignal: result.killedBySignal)
        }
        let streams = Self.parseProbe(result.stdout)
        Diagnostics.shared.record("Streams found in title \(title.number)",
            streams.map { "0x\(String($0.id, radix: 16)) \($0.type) \($0.codec)\($0.channels.map { " \($0)ch" } ?? "")" }.joined(separator: "\n"))
        return streams
    }

    static func parseProbe(_ json: Data) -> [ProbedStream] {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let streams = root["streams"] as? [[String: Any]] else { return [] }
        return streams.compactMap { s in
            guard let idString = s["id"] as? String, let type = s["codec_type"] as? String else { return nil }
            let hex = idString.lowercased().hasPrefix("0x") ? String(idString.dropFirst(2)) : idString
            guard let id = Int(hex, radix: 16) else { return nil }
            return ProbedStream(id: id, type: type, codec: s["codec_name"] as? String ?? "", channels: s["channels"] as? Int)
        }
    }

    // MARK: - Argument building

    func arguments(title: DVDTitle, video: ProbedStream, streams: [ProbedStream], metadataFile: URL, output: URL) -> [String] {
        var a = ["-hide_banner", "-nostats", "-loglevel", "error", "-y", "-fflags", "+genpts"] + Self.probeArgs

        let palette = title.subtitlePalette?.map { String(format: "%06x", $0) }.joined(separator: ",")
        let keepSubs = options.includeSubtitles && !options.format.reencodes

        // Audio and subtitles in disc menu order; anything the menu doesn't list goes last.
        func ordered(_ type: String, _ known: [Int]) -> [ProbedStream] {
            let found = streams.filter { $0.type == type }
            let listed = known.compactMap { id in found.first { $0.id == id } }
            return listed + found.filter { s in !known.contains(s.id) }.sorted { $0.id < $1.id }
        }
        let audio = ordered("audio", title.audioTracks.map(\.ffmpegStreamID))
        let subs = keepSubs ? ordered("subtitle", title.subtitleTracks.map(\.ffmpegStreamID)) : []

        // The palette is a subtitle-decoder option. Newer ffmpeg refuses to start if it's given
        // and no subtitle stream uses it, so only pass it when subtitles are actually converted.
        if !subs.isEmpty, let palette { a += ["-palette:s", palette] }

        a += ["-f", "mpeg", "-i", "pipe:0", "-f", "ffmetadata", "-i", metadataFile.path]

        a += ["-map", "0:i:\(hex(video.id))"]
        for s in audio { a += ["-map", "0:i:\(hex(s.id))"] }
        for s in subs { a += ["-map", "0:i:\(hex(s.id))"] }
        a += ["-map_chapters", "1", "-map_metadata", "1"]

        // Video.
        if options.format.reencodes {
            var filters: [String] = []
            switch options.deinterlace {
            case .auto: filters.append("bwdif=mode=send_frame:deint=interlaced")
            case .always: filters.append("bwdif=mode=send_frame:deint=all")
            case .off: break
            }
            if let aspect = title.aspect { filters.append("setdar=\(aspect == .widescreen ? "16/9" : "4/3")") }
            if !filters.isEmpty { a += ["-vf", filters.joined(separator: ",")] }

            switch (options.format, options.hardwareEncoder) {
            case (.mp4HEVC, true):
                a += ["-c:v", "hevc_videotoolbox", "-q:v", "\(options.quality.videoToolboxQ)", "-tag:v", "hvc1"]
            case (.mp4HEVC, false):
                a += ["-c:v", "libx265", "-preset", "medium", "-crf", "\(options.quality.x265CRF)", "-tag:v", "hvc1",
                      "-x265-params", "log-level=error"]
            case (_, true):
                a += ["-c:v", "h264_videotoolbox", "-q:v", "\(options.quality.videoToolboxQ)"]
            default:
                a += ["-c:v", "libx264", "-preset", "slow", "-crf", "\(options.quality.x264CRF)", "-profile:v", "high"]
            }
            a += ["-pix_fmt", "yuv420p"]
        } else {
            a += ["-c:v", "copy"]
            if let aspect = title.aspect { a += ["-aspect", aspect.rawValue] }
        }

        // Audio.
        for (i, s) in audio.enumerated() {
            if options.format.reencodes {
                let channels = s.channels ?? 2
                a += ["-c:a:\(i)", "aac", "-b:a:\(i)", channels > 2 ? "384k" : "192k"]
            } else if s.codec.hasPrefix("pcm") {
                a += ["-c:a:\(i)", "flac"]   // MKV can't carry DVD LPCM as is; FLAC is lossless.
            } else {
                a += ["-c:a:\(i)", "copy"]
            }
            let track = title.audioTracks.first { $0.ffmpegStreamID == s.id }
            if let lang = Languages.alpha3(track?.languageCode) { a += ["-metadata:s:a:\(i)", "language=\(lang)"] }
            if let track { a += ["-metadata:s:a:\(i)", "title=\(track.displayName)"] }
            a += ["-disposition:a:\(i)", i == 0 ? "default" : "0"]
        }

        // Subtitles: re-encoded with the disc's colour palette, which MKV needs to show the right colours.
        for (i, s) in subs.enumerated() {
            if let palette {
                a += ["-c:s:\(i)", "dvdsub", "-palette:s:\(i)", palette]
            } else {
                a += ["-c:s:\(i)", "copy"]
            }
            let track = title.subtitleTracks.first { $0.ffmpegStreamID == s.id }
            if let lang = Languages.alpha3(track?.languageCode) { a += ["-metadata:s:s:\(i)", "language=\(lang)"] }
            a += ["-disposition:s:\(i)", "0"]
        }

        a += ["-max_muxing_queue_size", "4096"]
        if options.format.reencodes { a += ["-movflags", "+faststart"] }
        a.append(output.path)
        return a
    }

    private func hex(_ id: Int) -> String { "0x" + String(id, radix: 16) }

    static func ffmetadata(title: DVDTitle, discName: String) -> String {
        func esc(_ s: String) -> String {
            var r = ""
            for c in s {
                if "=;#\\\n".contains(c) { r.append("\\") }
                r.append(c)
            }
            return r
        }
        var lines = [";FFMETADATA1", "title=\(esc(discName))"]
        let starts = title.chapterStarts
        if starts.count > 1 {
            for (i, start) in starts.enumerated() {
                let end = i + 1 < starts.count ? starts[i + 1] : max(title.duration, start + 1)
                lines += ["[CHAPTER]", "TIMEBASE=1/1000",
                          "START=\(Int((start * 1000).rounded()))",
                          "END=\(Int((end * 1000).rounded()))",
                          "title=Chapter \(i + 1)"]
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
