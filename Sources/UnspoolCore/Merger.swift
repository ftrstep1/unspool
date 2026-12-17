import Foundation

/// One video file queued in the Merge tab.
public struct MergeClip: Sendable, Hashable, Identifiable {
    public struct Video: Sendable, Hashable {
        public var index: Int
        public var codec: String
        public var profile: String?
        public var width: Int
        public var height: Int
        public var pixelFormat: String?
        /// Sample (pixel) aspect ratio, e.g. 32:27 for widescreen NTSC DVDs. 1:1 when unknown.
        public var sarNum = 1
        public var sarDen = 1
        public var frameRate: String?
        /// Degrees the player turns the picture (phone videos filmed upright): 0, 90, 180, 270.
        public var rotation = 0
        /// Fingerprint of the codec setup (SPS/PPS for H.264): equal only when files can be joined as-is.
        public var extradata: String?

        /// Picture size as it is shown, after pixel aspect and rotation.
        public var displaySize: (width: Int, height: Int) {
            var w = Double(width) * Double(max(sarNum, 1)) / Double(max(sarDen, 1))
            var h = Double(height)
            if rotation % 180 != 0 { swap(&w, &h) }
            return (Int(w.rounded()), Int(h.rounded()))
        }
    }

    public struct Audio: Sendable, Hashable {
        public var index: Int
        public var codec: String
        public var profile: String?
        public var sampleRate: Int?
        public var channels: Int?
        public var language: String?
        public var isDefault = false
    }

    public struct Subtitle: Sendable, Hashable {
        public var index: Int
        public var codec: String
        public var language: String?
    }

    public var url: URL
    public var duration: Double
    public var size: Int64
    public var video: Video?
    public var audio: [Audio]
    public var subtitles: [Subtitle]

    public var id: URL { url }

    /// The sound used when the files have to be re-encoded: the default track, else the first.
    public var mainAudio: Audio? { audio.first { $0.isDefault } ?? audio.first }

    /// "H.264 1920×1080 · 2 audio · 1 subtitle"
    public var summary: String {
        var parts: [String] = []
        if let v = video {
            let (w, h) = v.displaySize
            parts.append("\(Track.videoCodecName(v.codec)) \(w)×\(h)")
        }
        if audio.isEmpty { parts.append("no sound") } else if audio.count > 1 { parts.append("\(audio.count) audio") }
        if !subtitles.isEmpty { parts.append("\(subtitles.count) subtitle\(subtitles.count == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }
}

/// How the files will be joined.
public struct MergePlan: Sendable, Equatable {
    /// nil: the files match, so they are joined without re-encoding. Otherwise why they must be re-encoded.
    public var reencodeReason: String?
    /// Subtitles survive only when the files are joined as-is and all have the same subtitle tracks.
    public var keepsSubtitles: Bool
    /// Picture size and frame rate of the result when re-encoding.
    public var width: Int
    public var height: Int
    public var frameRate: String
    public var surround: Bool
    public var hasAudio: Bool

    public var reencodes: Bool { reencodeReason != nil }
}

public enum MergeError: LocalizedError {
    case notEnoughFiles
    case noVideo(String)

    public var errorDescription: String? {
        switch self {
        case .notEnoughFiles: return "Add at least two videos to merge."
        case .noVideo(let name): return "\(name) has no picture, so it can’t be merged into a video."
        }
    }
}

/// Joins several videos, one after another, into a single MKV with a chapter at the start of each.
///
/// When every file has the same video and audio format, the files are joined without re-encoding
/// (each is first copied into a temporary MKV so their timestamps line up, then the MKVs are joined).
/// Otherwise everything is re-encoded to H.264 + AAC at the size of the largest video, with smaller
/// ones centred on black bars and silence added where a file has no sound.
public struct VideoMerger {
    public var tools: FFmpegTools

    public init(tools: FFmpegTools) { self.tools = tools }

    // MARK: Reading files

    public func probe(_ url: URL) async throws -> MergeClip {
        let args = ["-v", "error", "-show_data_hash", "CRC32", "-show_entries",
                    "format=duration,size:stream=index,codec_type,codec_name,profile,width,height,pix_fmt,sample_aspect_ratio"
                        + ",avg_frame_rate,r_frame_rate,sample_rate,channels,extradata_hash"
                        + ":stream_tags=language:stream_disposition=default,attached_pic:stream_side_data=rotation",
                    "-of", "json", url.path]
        let result = try await ProcessRunner.run(tools.ffprobe, args)
        guard result.status == 0 else {
            throw ProcessFailure(tool: "ffprobe", status: result.status, log: result.stderr, killedBySignal: result.killedBySignal)
        }
        return try Self.parse(result.stdout, url: url)
    }

    static func parse(_ data: Data, url: URL) throws -> MergeClip {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProcessFailure(tool: "ffprobe", status: 0, log: "unreadable output")
        }
        let format = root["format"] as? [String: Any] ?? [:]
        var video: MergeClip.Video?
        var audio: [MergeClip.Audio] = []
        var subtitles: [MergeClip.Subtitle] = []
        for s in root["streams"] as? [[String: Any]] ?? [] {
            guard let index = s["index"] as? Int, let type = s["codec_type"] as? String else { continue }
            let codec = s["codec_name"] as? String ?? ""
            let tags = s["tags"] as? [String: Any] ?? [:]
            let disp = s["disposition"] as? [String: Any] ?? [:]
            let language = (tags.first { $0.key.lowercased() == "language" }?.value as? String).flatMap { $0.isEmpty ? nil : $0 }
            func int(_ k: String) -> Int? { (s[k] as? Int) ?? (s[k] as? String).flatMap { Int($0) } }
            switch type {
            case "video":
                guard video == nil, (disp["attached_pic"] as? Int ?? 0) == 0,
                      let w = int("width"), let h = int("height"), w > 0, h > 0 else { continue }
                var v = MergeClip.Video(index: index, codec: codec, width: w, height: h)
                v.profile = s["profile"] as? String
                v.pixelFormat = s["pix_fmt"] as? String
                if let sar = s["sample_aspect_ratio"] as? String {
                    let p = sar.split(separator: ":").compactMap { Int($0) }
                    if p.count == 2, p[0] > 0, p[1] > 0 { v.sarNum = p[0]; v.sarDen = p[1] }
                }
                v.frameRate = [s["avg_frame_rate"], s["r_frame_rate"]].compactMap { $0 as? String }.first { Self.rate($0) != nil }
                v.extradata = s["extradata_hash"] as? String
                let sideData = s["side_data_list"] as? [[String: Any]] ?? []
                if let r = sideData.compactMap({ ($0["rotation"] as? Int) ?? ($0["rotation"] as? Double).map { Int($0) } }).first {
                    v.rotation = ((r % 360) + 360) % 360
                }
                video = v
            case "audio":
                var a = MergeClip.Audio(index: index, codec: codec)
                a.profile = s["profile"] as? String
                a.sampleRate = int("sample_rate")
                a.channels = int("channels")
                a.language = language
                a.isDefault = (disp["default"] as? Int ?? 0) == 1
                audio.append(a)
            case "subtitle":
                subtitles.append(MergeClip.Subtitle(index: index, codec: codec, language: language))
            default:
                continue
            }
        }
        guard video != nil else { throw MergeError.noVideo(url.lastPathComponent) }
        return MergeClip(url: url, duration: Double(format["duration"] as? String ?? "") ?? 0,
                         size: Int64(format["size"] as? String ?? "") ?? 0,
                         video: video, audio: audio, subtitles: subtitles)
    }

    /// "30000/1001" → 29.97; nil when missing, zero or silly.
    static func rate(_ s: String) -> Double? {
        let p = s.split(separator: "/").compactMap { Double($0) }
        guard let n = p.first else { return nil }
        let r = p.count == 2 ? (p[1] > 0 ? n / p[1] : 0) : n
        return r > 0 && r <= 240 ? r : nil
    }

    // MARK: Planning

    public static func plan(_ clips: [MergeClip]) -> MergePlan {
        let videos = clips.compactMap(\.video)
        // The largest picture sets the size; its frame rate is used for everything.
        let biggest = videos.max { a, b in
            let (aw, ah) = a.displaySize, (bw, bh) = b.displaySize
            return aw * ah < bw * bh
        }
        let (bw, bh) = biggest?.displaySize ?? (1280, 720)
        let fps = biggest?.frameRate.flatMap { rate($0) != nil ? $0 : nil } ?? "30"
        let hasAudio = clips.contains { !$0.audio.isEmpty }
        let surround = hasAudio && clips.allSatisfy { ($0.mainAudio?.channels ?? 0) >= 6 }
        var plan = MergePlan(reencodeReason: reencodeReason(clips), keepsSubtitles: false,
                             width: even(bw), height: even(bh), frameRate: fps, surround: surround, hasAudio: hasAudio)
        if !plan.reencodes, let first = clips.first {
            let key = subtitleKey(first)
            plan.keepsSubtitles = !first.subtitles.isEmpty && clips.allSatisfy { subtitleKey($0) == key }
        }
        return plan
    }

    /// Why the files can't simply be joined, in plain words; nil when they can.
    static func reencodeReason(_ clips: [MergeClip]) -> String? {
        guard let first = clips.first, let v0 = first.video else { return nil }
        let videos = clips.compactMap(\.video)
        if videos.contains(where: { $0.rotation != 0 }) {
            return "Some were filmed on their side (a phone held upright), so the picture is turned the right way up."
        }
        if videos.contains(where: { $0.codec != v0.codec }) {
            return "They use different video formats (\(Set(videos.map { Track.videoCodecName($0.codec) }).sorted().joined(separator: ", ")))."
        }
        if videos.contains(where: { $0.width != v0.width || $0.height != v0.height || $0.sarNum * v0.sarDen != v0.sarNum * $0.sarDen }) {
            return "They have different picture sizes, so the smaller ones get black bars."
        }
        if clips.contains(where: { $0.audio.isEmpty != first.audio.isEmpty }) {
            return "Some have no sound, so silence is added for those."
        }
        if clips.contains(where: { audioKey($0) != audioKey(first) }) {
            return "Their sound is in different formats or has a different number of tracks."
        }
        if videos.contains(where: { $0.pixelFormat != v0.pixelFormat || $0.profile != v0.profile || $0.extradata != v0.extradata }) {
            return "They were made with different video settings."
        }
        return nil
    }

    static func audioKey(_ c: MergeClip) -> [String] {
        c.audio.map { "\(normalizedAudioCodec($0.codec))|\($0.profile ?? "")|\($0.sampleRate ?? 0)|\($0.channels ?? 0)" }
    }

    static func subtitleKey(_ c: MergeClip) -> [String] {
        c.subtitles.map { normalizedSubtitleCodec($0.codec) }
    }

    /// Codecs as they end up in the temporary MKVs.
    static func normalizedAudioCodec(_ c: String) -> String { ["pcm_dvd", "pcm_bluray"].contains(c) ? "flac" : c }
    static func normalizedSubtitleCodec(_ c: String) -> String { ["mov_text", "srt", "subrip"].contains(c) ? "subrip" : c }

    static func even(_ n: Int) -> Int { max(2, n - n % 2) }

    /// Fits a picture inside the output size, keeping its shape.
    static func fit(_ size: (width: Int, height: Int), into w: Int, _ h: Int) -> (Int, Int) {
        let s = min(Double(w) / Double(max(size.width, 1)), Double(h) / Double(max(size.height, 1)))
        return (min(w, even(Int(Double(size.width) * s))), min(h, even(Int(Double(size.height) * s))))
    }

    // MARK: Merging

    public enum Result: Sendable, Equatable { case joined, reencoded }

    /// Writes all clips, in order, to `output` (an MKV). Progress 0...1.
    @discardableResult
    public func merge(_ clips: [MergeClip], to output: URL, quality: Quality = .balanced, hardwareEncoder: Bool = false,
                      forceReencode: Bool = false, progress: @escaping @Sendable (Double) -> Void) async throws -> Result {
        guard clips.count >= 2 else { throw MergeError.notEnoughFiles }
        let fm = FileManager.default
        let plan = Self.plan(clips)
        let work = output.deletingLastPathComponent().appendingPathComponent(".unspool-merge-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let partial = output.deletingLastPathComponent()
            .appendingPathComponent(".\(output.deletingPathExtension().lastPathComponent).partial.mkv")
        try? fm.removeItem(at: partial)
        Diagnostics.shared.record("Merging \(clips.count) videos → \(output.path)",
                                  clips.map { "\($0.url.lastPathComponent): \($0.summary), \(String(format: "%.1f", $0.duration)) s" }
                                    .joined(separator: "\n")
                                    + "\nplan: " + (plan.reencodeReason.map { "re-encode (\($0))" } ?? "join as-is")
                                    + (forceReencode ? " [re-encode requested]" : ""))
        do {
            var result = Result.reencoded
            if !plan.reencodes && !forceReencode {
                do {
                    try await join(clips, plan: plan, work: work, output: partial, title: output.title, progress: progress)
                    result = .joined
                } catch where !(error is CancellationError) && !Task.isCancelled {
                    // Some files look alike but still don't join cleanly; re-encoding always works.
                    Diagnostics.shared.record("Joining as-is failed; re-encoding instead", String(describing: error))
                    try? fm.removeItem(at: partial)
                    progress(0)
                    try await reencode(clips, plan: plan, quality: quality, hardwareEncoder: hardwareEncoder,
                                       work: work, output: partial, title: output.title, progress: progress)
                }
            } else {
                try await reencode(clips, plan: plan, quality: quality, hardwareEncoder: hardwareEncoder,
                                   work: work, output: partial, title: output.title, progress: progress)
            }
            try Task.checkCancellation()
            try? fm.removeItem(at: output)
            try fm.moveItem(at: partial, to: output)
            progress(1)
            return result
        } catch {
            try? fm.removeItem(at: partial)
            Diagnostics.shared.record("Merging into \(output.lastPathComponent) failed", String(describing: error))
            throw error
        }
    }

    private func run(_ args: [String], duration: Double, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        let total = max(duration, 0.001)
        let result = try await ProcessRunner.run(tools.ffmpeg, args, onStdoutLine: { line in
            if line.hasPrefix("out_time_us="), let us = Double(line.dropFirst(12)) {
                onProgress(min(max(us / 1_000_000 / total, 0), 1))
            }
        })
        try Task.checkCancellation()
        guard result.status == 0 else {
            throw ProcessFailure(tool: "ffmpeg", status: result.status, log: result.stderr, killedBySignal: result.killedBySignal)
        }
    }

    /// Copies each file into a temporary MKV (so every part has the same timestamps), then joins those.
    private func join(_ clips: [MergeClip], plan: MergePlan, work: URL, output: URL, title: String,
                      progress: @escaping @Sendable (Double) -> Void) async throws {
        let total = max(clips.map(\.duration).reduce(0, +), 0.001)
        var parts: [URL] = []
        var durations: [Double] = []
        var done = 0.0
        for (i, clip) in clips.enumerated() {
            let part = work.appendingPathComponent("part\(i).mkv")
            let before = done
            try await run(Self.remuxArguments(clip, keepSubtitles: plan.keepsSubtitles, output: part), duration: clip.duration) { p in
                progress(min((before + p * clip.duration) / total * 0.5, 0.5))
            }
            done += clip.duration
            // The joined file places each part by its own length, so chapters must use the same numbers.
            durations.append((try? await probeDuration(part)) ?? clip.duration)
            parts.append(part)
        }
        let list = work.appendingPathComponent("list.txt")
        try parts.map { "file '\($0.path.replacingOccurrences(of: "'", with: "'\\''"))'" }
            .joined(separator: "\n").write(to: list, atomically: true, encoding: .utf8)
        let meta = work.appendingPathComponent("chapters.txt")
        try Self.chapterMetadata(clips, durations: durations, title: title).write(to: meta, atomically: true, encoding: .utf8)
        try await run(Self.joinArguments(list: list, metadata: meta, output: output), duration: durations.reduce(0, +)) { p in
            progress(min(0.5 + p * 0.5, 0.999))
        }
    }

    private func probeDuration(_ url: URL) async throws -> Double? {
        let r = try await ProcessRunner.run(tools.ffprobe, ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", url.path])
        return Double(String(decoding: r.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func reencode(_ clips: [MergeClip], plan: MergePlan, quality: Quality, hardwareEncoder: Bool, work: URL, output: URL,
                          title: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        let meta = work.appendingPathComponent("chapters.txt")
        try Self.chapterMetadata(clips, durations: clips.map(\.duration), title: title)
            .write(to: meta, atomically: true, encoding: .utf8)
        let args = Self.reencodeArguments(clips, plan: plan, quality: quality, hardwareEncoder: hardwareEncoder, metadata: meta, output: output)
        try await run(args, duration: clips.map(\.duration).reduce(0, +)) { p in progress(min(p, 0.999)) }
    }

    // MARK: ffmpeg arguments

    static let common = ["-hide_banner", "-nostats", "-loglevel", "error", "-y", "-progress", "pipe:1"]

    static func remuxArguments(_ clip: MergeClip, keepSubtitles: Bool, output: URL) -> [String] {
        var a = common + ["-fflags", "+genpts", "-i", clip.url.path]
        guard let v = clip.video else { return a }
        a += ["-map", "0:\(v.index)"]
        for s in clip.audio { a += ["-map", "0:\(s.index)"] }
        let subs = keepSubtitles ? clip.subtitles : []
        for s in subs { a += ["-map", "0:\(s.index)"] }
        a += ["-map_chapters", "-1", "-c", "copy"]
        // Old DivX/Xvid AVIs store "packed B-frames", which MKV can't hold.
        if v.codec == "mpeg4" { a += ["-bsf:v", "mpeg4_unpack_bframes"] }
        for (i, s) in clip.audio.enumerated() where normalizedAudioCodec(s.codec) != s.codec { a += ["-c:a:\(i)", "flac"] }
        for (i, s) in subs.enumerated() where s.codec == "mov_text" { a += ["-c:s:\(i)", "srt"] }
        a += ["-max_muxing_queue_size", "4096", output.path]
        return a
    }

    static func joinArguments(list: URL, metadata: URL, output: URL) -> [String] {
        common + ["-f", "concat", "-safe", "0", "-i", list.path, "-f", "ffmetadata", "-i", metadata.path,
                  "-map", "0", "-map_metadata", "1", "-map_chapters", "1", "-c", "copy",
                  "-max_muxing_queue_size", "4096", output.path]
    }

    static func reencodeArguments(_ clips: [MergeClip], plan: MergePlan, quality: Quality, hardwareEncoder: Bool,
                                  metadata: URL, output: URL) -> [String] {
        var a = common
        for c in clips { a += ["-i", c.url.path] }
        let metaInput = clips.count
        a += ["-f", "ffmetadata", "-i", metadata.path]

        let W = plan.width, H = plan.height
        let layout = plan.surround ? "5.1" : "stereo"
        let audioFormat = "aformat=sample_fmts=fltp:sample_rates=48000:channel_layouts=\(layout)"
        var graph: [String] = []
        var segments = ""
        for (i, c) in clips.enumerated() {
            guard let v = c.video else { continue }
            let (w, h) = fit(v.displaySize, into: W, H)
            graph.append("[\(i):\(v.index)]bwdif=mode=send_frame:deint=interlaced,scale=\(w):\(h),setsar=1,"
                         + "pad=\(W):\(H):(ow-iw)/2:(oh-ih)/2:black,fps=\(plan.frameRate),format=yuv420p,setpts=PTS-STARTPTS[v\(i)]")
            segments += "[v\(i)]"
            guard plan.hasAudio else { continue }
            if let s = c.mainAudio {
                graph.append("[\(i):\(s.index)]aresample=48000:async=1,\(audioFormat),asetpts=PTS-STARTPTS[a\(i)]")
            } else {
                graph.append("anullsrc=r=48000:cl=\(layout),atrim=duration=\(String(format: "%.3f", max(c.duration, 0.04))),\(audioFormat)[a\(i)]")
            }
            segments += "[a\(i)]"
        }
        graph.append("\(segments)concat=n=\(clips.count):v=1:a=\(plan.hasAudio ? 1 : 0)[vout]\(plan.hasAudio ? "[aout]" : "")")
        a += ["-filter_complex", graph.joined(separator: ";"), "-map", "[vout]"]
        if plan.hasAudio { a += ["-map", "[aout]"] }
        a += ["-map_metadata", "\(metaInput)", "-map_chapters", "\(metaInput)"]

        if hardwareEncoder {
            a += ["-c:v", "h264_videotoolbox", "-q:v", "\(quality.videoToolboxQ)"]
        } else {
            a += ["-c:v", "libx264", "-preset", "slow", "-crf", "\(quality.x264CRF)", "-profile:v", "high"]
        }
        if plan.hasAudio {
            a += ["-c:a", "aac", "-b:a", plan.surround ? "384k" : "192k"]
            if let lang = clips.lazy.compactMap({ $0.mainAudio?.language }).first(where: { $0 != "und" }) {
                a += ["-metadata:s:a:0", "language=\(lang)"]
            }
        }
        a += ["-max_muxing_queue_size", "4096", output.path]
        return a
    }

    /// One chapter per file, named after it.
    static func chapterMetadata(_ clips: [MergeClip], durations: [Double], title: String) -> String {
        func esc(_ s: String) -> String {
            var out = ""
            for ch in s {
                if "=;#\\\n".contains(ch) { out.append("\\") }
                out.append(ch)
            }
            return out
        }
        var text = ";FFMETADATA1\ntitle=\(esc(title))\n"
        var start = 0.0
        for (clip, d) in zip(clips, durations) {
            let end = start + max(d, 0.001)
            text += "[CHAPTER]\nTIMEBASE=1/1000\nSTART=\(Int((start * 1000).rounded()))\nEND=\(Int((end * 1000).rounded()))\n"
            text += "title=\(esc(clip.url.deletingPathExtension().lastPathComponent))\n"
            start = end
        }
        return text
    }

    /// "Holiday (merged).mkv" next to the first file, numbered if that's taken.
    public static func suggestedOutput(for clips: [MergeClip]) -> URL? {
        guard let first = clips.first?.url else { return nil }
        let folder = first.deletingLastPathComponent()
        let base = first.deletingPathExtension().lastPathComponent
        var candidate = folder.appendingPathComponent("\(base) (merged).mkv")
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(base) (merged \(n)).mkv")
            n += 1
        }
        return candidate
    }
}

private extension URL {
    var title: String { deletingPathExtension().lastPathComponent }
}
