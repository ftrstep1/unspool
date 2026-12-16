import Foundation

/// One stream inside an MKV, as shown in the Tracks tab.
public struct Track: Sendable, Hashable, Identifiable {
    public var index: Int
    public var type: String              // video, audio, subtitle, attachment, data
    public var codec: String
    public var profile: String?
    public var language: String?
    public var title: String?
    public var channels: Int?
    public var width: Int?
    public var height: Int?
    public var isDefault = false
    public var isForced = false
    public var isHearingImpaired = false
    public var isCommentary = false
    public var isVisualImpaired = false
    public var isOriginal = false
    public var isAttachedPicture = false

    public var id: Int { index }

    public init(index: Int, type: String, codec: String) {
        self.index = index
        self.type = type
        self.codec = codec
    }

    /// "English", "French", "Unknown language".
    public var languageName: String { Languages.name(language) }

    /// "Dolby Digital 5.1", "PGS (picture)", "H.264 1920×1080".
    public var formatDescription: String {
        switch type {
        case "audio":
            let layout: String? = channels.map {
                switch $0 {
                case 1: return "mono"
                case 2: return "stereo"
                case 6: return "5.1"
                case 8: return "7.1"
                default: return "\($0) ch"
                }
            }
            return [Self.audioCodecName(codec, profile: profile), layout].compactMap { $0 }.joined(separator: " ")
        case "subtitle":
            return Self.subtitleCodecName(codec)
        case "video":
            var s = Self.videoCodecName(codec)
            if let width, let height { s += " \(width)×\(height)" }
            return s
        default:
            return codec
        }
    }

    /// Default / Forced / SDH / Commentary badges.
    public var flags: [String] {
        var f: [String] = []
        if isForced { f.append("Forced") }
        if isHearingImpaired { f.append("SDH") }
        if isCommentary { f.append("Commentary") }
        if isVisualImpaired { f.append("Audio description") }
        return f
    }

    static func audioCodecName(_ codec: String, profile: String?) -> String {
        switch codec {
        case "ac3": return "Dolby Digital"
        case "eac3": return profile?.contains("Atmos") == true ? "Dolby Digital Plus Atmos" : "Dolby Digital Plus"
        case "truehd": return profile?.contains("Atmos") == true ? "Dolby TrueHD Atmos" : "Dolby TrueHD"
        case "dts":
            switch profile {
            case "DTS-HD MA": return "DTS-HD Master Audio"
            case "DTS-HD MA + DTS:X", "DTS-HD MA + DTS:X IMAX": return "DTS:X"
            case "DTS-HD HRA": return "DTS-HD High Res"
            case "DTS-ES": return "DTS-ES"
            default: return "DTS"
            }
        case "aac": return "AAC"
        case "flac": return "FLAC"
        case "opus": return "Opus"
        case "vorbis": return "Vorbis"
        case "mp3": return "MP3"
        case "mp2": return "MP2"
        case "alac": return "ALAC"
        default: return codec.hasPrefix("pcm_") ? "PCM" : codec.uppercased()
        }
    }

    static func subtitleCodecName(_ codec: String) -> String {
        switch codec {
        case "subrip", "srt": return "SRT (text)"
        case "ass", "ssa": return "ASS (styled text)"
        case "webvtt": return "WebVTT (text)"
        case "mov_text": return "Text"
        case "hdmv_pgs_subtitle": return "PGS (picture)"
        case "dvd_subtitle": return "VobSub (picture)"
        case "dvb_subtitle": return "DVB (picture)"
        default: return codec
        }
    }

    static func videoCodecName(_ codec: String) -> String {
        switch codec {
        case "h264": return "H.264"
        case "hevc": return "HEVC"
        case "av1": return "AV1"
        case "vp9": return "VP9"
        case "mpeg2video": return "MPEG-2"
        case "mpeg4": return "MPEG-4"
        case "vc1": return "VC-1"
        default: return codec.uppercased()
        }
    }
}

/// An MKV opened in the Tracks tab.
public struct TrackFile: Sendable, Hashable {
    public var url: URL
    public var duration: Double
    public var size: Int64
    public var tracks: [Track]

    public var video: [Track] { tracks.filter { $0.type == "video" } }
    public var audio: [Track] { tracks.filter { $0.type == "audio" } }
    public var subtitles: [Track] { tracks.filter { $0.type == "subtitle" } }
    /// Fonts and cover pictures: always kept, so styled subtitles still look right.
    public var attachments: [Track] { tracks.filter { $0.type == "attachment" } }
}

/// What to keep when saving.
public struct TrackSelection: Sendable, Hashable {
    /// Stream indexes of the audio and subtitle tracks to keep. Video and attachments are always kept.
    public var keep: Set<Int>
    /// The audio track players should pick first (nil: first kept one).
    public var defaultAudio: Int?
    /// The subtitle track shown automatically (nil: none).
    public var defaultSubtitle: Int?

    public init(keep: Set<Int>, defaultAudio: Int?, defaultSubtitle: Int?) {
        self.keep = keep
        self.defaultAudio = defaultAudio
        self.defaultSubtitle = defaultSubtitle
    }

    /// Everything kept, with the file's own default tracks.
    public init(keepingEverythingIn file: TrackFile) {
        keep = Set((file.audio + file.subtitles).map(\.index))
        defaultAudio = (file.audio.first { $0.isDefault } ?? file.audio.first)?.index
        defaultSubtitle = file.subtitles.first { $0.isDefault }?.index
    }
}

public enum TrackEditorError: LocalizedError {
    case notMKV(String)
    case nothingToPlay

    public var errorDescription: String? {
        switch self {
        case .notMKV(let name): return "\(name) isn’t an MKV file. Tracks works with .mkv files."
        case .nothingToPlay: return "Keep at least one video or audio track."
        }
    }
}

/// Removes unwanted audio and subtitle tracks from an MKV without re-encoding anything.
public struct TrackEditor {
    public var tools: FFmpegTools

    public init(tools: FFmpegTools) { self.tools = tools }

    public static func isMKV(_ url: URL) -> Bool { url.pathExtension.lowercased() == "mkv" }

    public func probe(_ url: URL) async throws -> TrackFile {
        guard Self.isMKV(url) else { throw TrackEditorError.notMKV(url.lastPathComponent) }
        let args = ["-v", "error", "-show_entries",
                    "format=duration,size:stream=index,codec_type,codec_name,profile,channels,width,height"
                        + ":stream_tags=language,title"
                        + ":stream_disposition=default,forced,hearing_impaired,visual_impaired,comment,original,attached_pic",
                    "-of", "json", url.path]
        let result = try await ProcessRunner.run(tools.ffprobe, args)
        guard result.status == 0 else {
            throw ProcessFailure(tool: "ffprobe", status: result.status, log: result.stderr, killedBySignal: result.killedBySignal)
        }
        return try Self.parse(result.stdout, url: url)
    }

    static func parse(_ data: Data, url: URL) throws -> TrackFile {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProcessFailure(tool: "ffprobe", status: 0, log: "unreadable output")
        }
        let format = root["format"] as? [String: Any] ?? [:]
        let tracks = (root["streams"] as? [[String: Any]] ?? []).compactMap { s -> Track? in
            guard let index = s["index"] as? Int, let type = s["codec_type"] as? String else { return nil }
            let tags = s["tags"] as? [String: Any] ?? [:]
            let disp = s["disposition"] as? [String: Any] ?? [:]
            func flag(_ k: String) -> Bool { (disp[k] as? Int ?? 0) == 1 }
            // Tag names are case-insensitive in MKV; ffprobe may report LANGUAGE / TITLE.
            func tag(_ k: String) -> String? {
                let v = tags.first { $0.key.lowercased() == k }?.value as? String
                return v?.isEmpty == false ? v : nil
            }
            var t = Track(index: index, type: type, codec: s["codec_name"] as? String ?? "")
            t.profile = s["profile"] as? String
            t.language = tag("language")
            t.title = tag("title")
            t.channels = s["channels"] as? Int
            t.width = s["width"] as? Int
            t.height = s["height"] as? Int
            t.isDefault = flag("default")
            t.isForced = flag("forced")
            t.isHearingImpaired = flag("hearing_impaired")
            t.isVisualImpaired = flag("visual_impaired")
            t.isCommentary = flag("comment")
            t.isOriginal = flag("original")
            t.isAttachedPicture = flag("attached_pic")
            return t
        }
        guard tracks.contains(where: { $0.type == "video" || $0.type == "audio" }) else {
            throw ProcessFailure(tool: "ffprobe", status: 0, log: "\(url.lastPathComponent) has no video or audio")
        }
        return TrackFile(url: url, duration: Double(format["duration"] as? String ?? "") ?? 0,
                         size: Int64(format["size"] as? String ?? "") ?? 0, tracks: tracks)
    }

    /// Writes the kept tracks to `output` (stream copy), reporting progress 0...1.
    /// With `replaceOriginal`, the original goes to the Trash and the new file takes its name.
    @discardableResult
    public func save(_ file: TrackFile, selection: TrackSelection, to output: URL, replaceOriginal: Bool = false,
                     progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let keptAV = file.video.count + file.audio.filter { selection.keep.contains($0.index) }.count
        guard keptAV > 0 else { throw TrackEditorError.nothingToPlay }
        let fm = FileManager.default
        let destination = replaceOriginal ? file.url : output
        let partial = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.deletingPathExtension().lastPathComponent).partial.mkv")
        try? fm.removeItem(at: partial)
        let args = Self.arguments(file, selection: selection, output: partial)
        Diagnostics.shared.record("Saving tracks of \(file.url.lastPathComponent) → \(destination.path)",
                                  "keep: \(selection.keep.sorted()), default audio: \(selection.defaultAudio.map(String.init) ?? "-"), "
                                    + "default subtitle: \(selection.defaultSubtitle.map(String.init) ?? "none")")
        let duration = max(file.duration, 0.001)
        do {
            let result = try await ProcessRunner.run(tools.ffmpeg, args, onStdoutLine: { line in
                if line.hasPrefix("out_time_us="), let us = Double(line.dropFirst(12)) {
                    progress(min(max(us / 1_000_000 / duration, 0), 0.999))
                }
            })
            try Task.checkCancellation()
            guard result.status == 0 else {
                throw ProcessFailure(tool: "ffmpeg", status: result.status, log: result.stderr, killedBySignal: result.killedBySignal)
            }
            if replaceOriginal {
                #if os(macOS)
                try fm.trashItem(at: file.url, resultingItemURL: nil)
                #else
                try fm.removeItem(at: file.url)
                #endif
            } else {
                try? fm.removeItem(at: destination)
            }
            try fm.moveItem(at: partial, to: destination)
            progress(1)
            return destination
        } catch {
            try? fm.removeItem(at: partial)
            Diagnostics.shared.record("Saving tracks of \(file.url.lastPathComponent) failed", String(describing: error))
            throw error
        }
    }

    static func arguments(_ file: TrackFile, selection: TrackSelection, output: URL) -> [String] {
        var a = ["-hide_banner", "-nostats", "-loglevel", "error", "-y", "-progress", "pipe:1", "-i", file.url.path]
        let audio = file.audio.filter { selection.keep.contains($0.index) }
        let subs = file.subtitles.filter { selection.keep.contains($0.index) }
        // Original order: video, then audio, then subtitles, then fonts/cover art.
        for t in file.video + audio + subs + file.attachments { a += ["-map", "0:\(t.index)"] }
        a += ["-map_metadata", "0", "-map_chapters", "0", "-c", "copy"]

        let defaultAudio = audio.contains { $0.index == selection.defaultAudio } ? selection.defaultAudio : audio.first?.index
        let defaultSub = subs.contains { $0.index == selection.defaultSubtitle } ? selection.defaultSubtitle : nil
        func disposition(_ t: Track, isDefault: Bool) -> String {
            var d: [String] = []
            if isDefault { d.append("default") }
            if t.isForced { d.append("forced") }
            if t.isHearingImpaired { d.append("hearing_impaired") }
            if t.isVisualImpaired { d.append("visual_impaired") }
            if t.isCommentary { d.append("comment") }
            if t.isOriginal { d.append("original") }
            return d.isEmpty ? "0" : d.joined(separator: "+")
        }
        for (i, t) in audio.enumerated() { a += ["-disposition:a:\(i)", disposition(t, isDefault: t.index == defaultAudio)] }
        for (i, t) in subs.enumerated() { a += ["-disposition:s:\(i)", disposition(t, isDefault: t.index == defaultSub)] }
        a += ["-default_mode", "passthrough", "-max_muxing_queue_size", "4096", output.path]
        return a
    }

    /// "Movie (edited).mkv" next to the original, numbered if that's taken.
    public static func suggestedOutput(for url: URL) -> URL {
        let folder = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        var candidate = folder.appendingPathComponent("\(base) (edited).mkv")
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(base) (edited \(n)).mkv")
            n += 1
        }
        return candidate
    }
}

/// Language names for MKV/ISO 639 codes.
public enum Languages {
    /// MKV commonly uses ISO 639-2/B codes, which macOS doesn't name; map them to 639-2/T.
    static let bibliographic: [String: String] = [
        "fre": "fra", "ger": "deu", "chi": "zho", "dut": "nld", "cze": "ces", "gre": "ell", "per": "fas",
        "rum": "ron", "slo": "slk", "ice": "isl", "alb": "sqi", "arm": "hye", "baq": "eus", "bur": "mya",
        "geo": "kat", "mac": "mkd", "mao": "mri", "may": "msa", "tib": "bod", "wel": "cym",
    ]

    public static func name(_ code: String?) -> String {
        guard var code = code?.lowercased(), !code.isEmpty, code != "und", code != "zxx", code != "mis" else {
            return "Unknown language"
        }
        code = bibliographic[code] ?? code
        var base = code.split(separator: "-").first.map(String.init) ?? code
        if base.count == 3, let alpha2 = Locale.LanguageCode(base).identifier(.alpha2) { base = alpha2 }
        return Locale(identifier: "en").localizedString(forLanguageCode: base)?.capitalized ?? code
    }
}
