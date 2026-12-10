import Foundation

/// Video files (AVI, MPG, WMV, MOV, MKV, MP4, ...) that Unspool can convert or subtitle.
public enum MediaFiles {
    public static let extensions: Set<String> = [
        "avi", "divx", "xvid", "mpg", "mpeg", "m2v", "vob", "wmv", "asf", "mov", "qt", "mkv", "mp4", "m4v",
        "flv", "f4v", "webm", "ogv", "3gp", "3g2", "ts", "mts", "m2ts", "dv", "rm", "rmvb", "mxf",
    ]

    public static func isVideoFile(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
    }
}

public struct MediaStream: Sendable, Hashable {
    public var index: Int
    public var type: String          // video, audio, subtitle, data, attachment
    public var codec: String
    public var channels: Int?
    public var language: String?
    public var isAttachedPicture: Bool
    /// MPEG-TS packet id (Blu-ray streams), from ffprobe's "id" field.
    public var pid: Int? = nil
}

public struct MediaInfo: Sendable, Hashable {
    public var url: URL
    public var duration: Double
    public var formatName: String
    public var streams: [MediaStream]
    /// Input arguments when the source isn't a single plain file (e.g. a Blu-ray playlist).
    public var inputArgs: [String]? = nil
    /// Chapter start times to write instead of copying the source's chapters.
    public var chapters: [Double] = []
    /// Output name (without extension) when it shouldn't come from the file name.
    public var title: String? = nil

    public var video: MediaStream? { streams.first { $0.type == "video" && !$0.isAttachedPicture } }
    public var audio: [MediaStream] { streams.filter { $0.type == "audio" } }
    public var subtitles: [MediaStream] { streams.filter { $0.type == "subtitle" } }

    public var summary: String {
        var parts: [String] = []
        if let v = video { parts.append(v.codec.uppercased()) }
        if !audio.isEmpty { parts.append("\(audio.count) audio") }
        if !subtitles.isEmpty { parts.append("\(subtitles.count) subtitle\(subtitles.count == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    public var formattedDuration: String {
        guard duration > 0 else { return "—" }
        let t = Int(duration.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t % 3600 / 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}

/// Text subtitle codecs (can be converted between SRT / mov_text); everything else is a picture format.
let textSubtitleCodecs: Set<String> = ["subrip", "srt", "mov_text", "ass", "ssa", "webvtt", "text", "microdvd"]

public enum MediaProbe {
    public static func probe(_ url: URL, tools: FFmpegTools) async throws -> MediaInfo {
        let args = ["-v", "error", "-show_entries",
                    "format=duration,format_name:stream=index,codec_type,codec_name,channels:stream_tags=language:stream_disposition=attached_pic",
                    "-of", "json", url.path]
        let result = try await ProcessRunner.run(tools.ffprobe, args)
        guard result.status == 0 else {
            throw ProcessFailure(tool: "ffprobe", status: result.status, log: result.stderr, killedBySignal: result.killedBySignal)
        }
        return try parse(result.stdout, url: url)
    }

    /// Parses ffprobe's JSON output.
    static func parse(_ data: Data, url: URL) throws -> MediaInfo {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProcessFailure(tool: "ffprobe", status: 0, log: "unreadable output")
        }
        let format = root["format"] as? [String: Any] ?? [:]
        let duration = Double(format["duration"] as? String ?? "") ?? 0
        let streams = (root["streams"] as? [[String: Any]] ?? []).compactMap { s -> MediaStream? in
            guard let index = s["index"] as? Int, let type = s["codec_type"] as? String else { return nil }
            let tags = s["tags"] as? [String: Any]
            let disp = s["disposition"] as? [String: Any]
            var pid: Int?
            if let id = s["id"] as? String {
                pid = id.hasPrefix("0x") ? Int(id.dropFirst(2), radix: 16) : Int(id)
            }
            return MediaStream(index: index, type: type, codec: s["codec_name"] as? String ?? "",
                               channels: s["channels"] as? Int, language: tags?["language"] as? String,
                               isAttachedPicture: (disp?["attached_pic"] as? Int ?? 0) == 1, pid: pid)
        }
        guard streams.contains(where: { $0.type == "video" || $0.type == "audio" }) else {
            throw ProcessFailure(tool: "ffprobe", status: 0, log: "\(url.lastPathComponent) has no video or audio")
        }
        return MediaInfo(url: url, duration: duration, formatName: format["format_name"] as? String ?? "", streams: streams)
    }
}

/// Converts an ordinary video file (e.g. an old AVI) to MKV (no re-encoding) or MP4 (re-encoded).
public struct MediaConverter {
    public var tools: FFmpegTools
    public var options: ConversionOptions

    public init(tools: FFmpegTools, options: ConversionOptions) {
        self.tools = tools
        self.options = options
    }

    public func convert(_ info: MediaInfo, to output: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let partial = output.deletingLastPathComponent()
            .appendingPathComponent(".\(output.deletingPathExtension().lastPathComponent).partial.\(output.pathExtension)")
        try? FileManager.default.removeItem(at: partial)
        let args = arguments(info, output: partial)
        Diagnostics.shared.record("Converting \(info.url.lastPathComponent) → \(output.path)", "streams: " +
            info.streams.map { "#\($0.index) \($0.type) \($0.codec)" }.joined(separator: ", "))
        let duration = max(info.duration, 0.001)
        do {
            let result = try await ProcessRunner.run(tools.ffmpeg, args, onStdoutLine: { line in
                // -progress lines look like out_time_us=12345678
                if line.hasPrefix("out_time_us="), let us = Double(line.dropFirst(12)) {
                    progress(min(max(us / 1_000_000 / duration, 0), 0.999))
                }
            })
            try Task.checkCancellation()
            guard result.status == 0 else {
                throw ProcessFailure(tool: "ffmpeg", status: result.status, log: result.stderr, killedBySignal: result.killedBySignal)
            }
            try? FileManager.default.removeItem(at: output)
            try FileManager.default.moveItem(at: partial, to: output)
            progress(1)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            Diagnostics.shared.record("\(info.url.lastPathComponent) failed", String(describing: error))
            throw error
        }
    }

    func arguments(_ info: MediaInfo, output: URL) -> [String] {
        var a = ["-hide_banner", "-nostats", "-loglevel", "error", "-y", "-progress", "pipe:1",
                 "-fflags", "+genpts"] + (info.inputArgs ?? ["-i", info.url.path])
        var chapterInput = 0
        if info.chapters.count > 1, let meta = chapterMetadata(info) {
            a += ["-f", "ffmetadata", "-i", meta.path]
            chapterInput = 1
        }
        let reencode = options.format.reencodes
        if let v = info.video { a += ["-map", "0:\(v.index)"] }
        for s in info.audio { a += ["-map", "0:\(s.index)"] }
        let subs = info.subtitles.filter { options.includeSubtitles && (!reencode || textSubtitleCodecs.contains($0.codec)) }
        for s in subs { a += ["-map", "0:\(s.index)"] }
        a += ["-map_metadata", "0", "-map_chapters", "\(chapterInput)"]
        if let title = info.title { a += ["-metadata", "title=\(title)"] }
        for (i, s) in info.audio.enumerated() {
            if let lang = s.language { a += ["-metadata:s:a:\(i)", "language=\(lang)"] }
        }
        for (i, s) in subs.enumerated() {
            if let lang = s.language { a += ["-metadata:s:s:\(i)", "language=\(lang)"] }
        }

        if let v = info.video {
            if reencode {
                var filters: [String] = []
                switch options.deinterlace {
                case .auto: filters.append("bwdif=mode=send_frame:deint=interlaced")
                case .always: filters.append("bwdif=mode=send_frame:deint=all")
                case .off: break
                }
                // Even dimensions are required by H.264/H.265 in 4:2:0.
                filters.append("scale=trunc(iw/2)*2:trunc(ih/2)*2")
                a += ["-vf", filters.joined(separator: ",")]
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
                // Old DivX/Xvid AVIs store "packed B-frames", which other containers can't hold.
                if v.codec == "mpeg4" { a += ["-bsf:v", "mpeg4_unpack_bframes"] }
            }
        }
        for (i, s) in info.audio.enumerated() {
            if reencode {
                a += ["-c:a:\(i)", "aac", "-b:a:\(i)", (s.channels ?? 2) > 2 ? "384k" : "192k"]
            } else {
                // Blu-ray/DVD LPCM can't go in MKV as-is; FLAC is lossless.
                a += ["-c:a:\(i)", ["pcm_bluray", "pcm_dvd"].contains(s.codec) ? "flac" : "copy"]
            }
        }
        for (i, s) in subs.enumerated() {
            if reencode {
                a += ["-c:s:\(i)", "mov_text"]
            } else {
                a += ["-c:s:\(i)", s.codec == "mov_text" ? "srt" : "copy"]
            }
        }
        if reencode { a += ["-movflags", "+faststart"] }
        a += ["-max_muxing_queue_size", "4096", output.path]
        return a
    }

    /// Writes the chapter list as an ffmetadata file and returns its location.
    func chapterMetadata(_ info: MediaInfo) -> URL? {
        var text = ";FFMETADATA1\n"
        let starts = info.chapters
        for (i, start) in starts.enumerated() {
            let end = i + 1 < starts.count ? starts[i + 1] : max(info.duration, start + 1)
            text += "[CHAPTER]\nTIMEBASE=1/1000\nSTART=\(Int(start * 1000))\nEND=\(Int(end * 1000))\ntitle=Chapter \(i + 1)\n"
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("unspool-chapters-\(UUID().uuidString).txt")
        do { try text.write(to: url, atomically: true, encoding: .utf8) } catch { return nil }
        return url
    }
}
