import Foundation

/// One playlist (.mpls / .MPL) of a Blu-ray or AVCHD folder: what a player plays as a "title".
public struct BluRayPlaylist: Sendable, Hashable {
    public var number: String              // e.g. "00800"
    public var clips: [URL]                // .m2ts / .MTS files, in play order
    public var duration: Double
    public var chapterStarts: [Double]
    /// Stream languages by MPEG-TS PID, from the playlist's stream table.
    public var languages: [Int: String]
    public var isMultiAngle: Bool
}

public struct BluRayDisc: Sendable {
    public var name: String
    public var root: URL                   // folder that contains BDMV
    public var playlists: [BluRayPlaylist] // unique, longest first
    public var mainPlaylist: BluRayPlaylist? { playlists.first }
    public var isEncrypted: Bool
}

public enum BluRayError: LocalizedError {
    case notABluRay
    case missingFolders
    case noPlaylists

    public var errorDescription: String? {
        switch self {
        case .notABluRay: return "This doesn’t look like a Blu-ray folder (no BDMV folder inside)."
        case .missingFolders: return "The BDMV folder has no PLAYLIST or STREAM folder, so the backup looks incomplete."
        case .noPlaylists: return "No playable movie was found in this Blu-ray folder."
        }
    }
}

public enum BluRayScanner {
    /// The folder holding BDMV, if `url` is a Blu-ray/AVCHD folder, its BDMV folder, or a file inside it.
    public static func locateRoot(_ url: URL) -> URL? {
        var candidate = url
        for _ in 0..<4 {
            if candidate.lastPathComponent.uppercased() == "BDMV" { return candidate.deletingLastPathComponent() }
            if child(candidate, "BDMV") != nil { return candidate }
            candidate = candidate.deletingLastPathComponent()
            if candidate.path == "/" { break }
        }
        return nil
    }

    static func child(_ dir: URL, _ name: String) -> URL? {
        let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return items.first { $0.lastPathComponent.uppercased() == name.uppercased() }
    }

    public static func scan(_ url: URL) throws -> BluRayDisc {
        guard let root = locateRoot(url), let bdmv = child(root, "BDMV") else { throw BluRayError.notABluRay }
        guard let playlistDir = child(bdmv, "PLAYLIST"), let streamDir = child(bdmv, "STREAM") else {
            throw BluRayError.missingFolders
        }
        let fm = FileManager.default
        let streamFiles = (try? fm.contentsOfDirectory(at: streamDir, includingPropertiesForKeys: nil)) ?? []
        var streams: [String: URL] = [:]
        for f in streamFiles where ["M2TS", "MTS"].contains(f.pathExtension.uppercased()) {
            streams[f.deletingPathExtension().lastPathComponent] = f
        }
        let playlistFiles = ((try? fm.contentsOfDirectory(at: playlistDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["MPLS", "MPL"].contains($0.pathExtension.uppercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var playlists: [BluRayPlaylist] = []
        var seen: Set<[String]> = []
        for file in playlistFiles {
            guard let data = try? Data(contentsOf: file), let parsed = try? parseMPLS(ByteBuffer(data, name: file.lastPathComponent)) else {
                Diagnostics.shared.record("Skipped unreadable playlist \(file.lastPathComponent)")
                continue
            }
            let clips = parsed.clipNames.compactMap { streams[$0] }
            guard clips.count == parsed.clipNames.count, !clips.isEmpty, parsed.duration >= 10 else { continue }
            // Discs often repeat the same clip list under several playlist numbers.
            if !seen.insert(parsed.clipNames).inserted { continue }
            playlists.append(BluRayPlaylist(number: file.deletingPathExtension().lastPathComponent, clips: clips,
                                            duration: parsed.duration, chapterStarts: parsed.chapters,
                                            languages: parsed.languages, isMultiAngle: parsed.multiAngle))
        }
        playlists.sort { $0.duration > $1.duration }
        guard !playlists.isEmpty else { throw BluRayError.noPlaylists }

        // Commercial discs keep their AACS keys in an AACS folder; a decrypted backup doesn't need it.
        let encrypted = child(root, "AACS") != nil || child(bdmv, "AACS") != nil
        var name = root.lastPathComponent
        if name.isEmpty || name == "/" { name = "Blu-ray" }
        let disc = BluRayDisc(name: name, root: root, playlists: playlists, isEncrypted: encrypted)
        Diagnostics.shared.record("Opened Blu-ray \(root.path)", playlists.map {
            "\($0.number): \(String(format: "%.0f", $0.duration)) s, \($0.clips.count) clip(s), \($0.chapterStarts.count) chapters"
        }.joined(separator: "\n") + (encrypted ? "\nAACS folder present (may be encrypted)" : ""))
        return disc
    }

    struct ParsedMPLS {
        var clipNames: [String]
        var duration: Double
        var chapters: [Double]
        var languages: [Int: String]
        var multiAngle: Bool
    }

    /// Reads the parts of an MPLS playlist Unspool needs: clips, in/out times, chapter marks, languages.
    static func parseMPLS(_ b: ByteBuffer) throws -> ParsedMPLS {
        let magic = try b.ascii(0, 4)
        guard magic == "MPLS" else { throw DVDError.badIFO("not a playlist") }
        let listStart = Int(try b.u32(0x08))
        let markStart = Int(try b.u32(0x0C))
        let itemCount = try b.u16(listStart + 6)

        var names: [String] = []
        var inTimes: [Double] = []
        var lengths: [Double] = []
        var languages: [Int: String] = [:]
        var multiAngle = false
        var o = listStart + 10
        for item in 0..<itemCount {
            let length = try b.u16(o)
            let p = o + 2
            names.append(try b.ascii(p, 5))
            let flags = try b.u16(p + 9)
            let isMultiAngle = (flags >> 4) & 1 == 1
            multiAngle = multiAngle || isMultiAngle
            let inTime = Double(try b.u32(p + 12)) / 45000
            let outTime = Double(try b.u32(p + 16)) / 45000
            inTimes.append(inTime)
            lengths.append(max(outTime - inTime, 0))
            if item == 0 { languages = (try? parseSTN(b, itemStart: p, multiAngle: isMultiAngle)) ?? [:] }
            o = p + length
        }

        var chapters: [Double] = []
        if markStart > 0, let count = try? b.u16(markStart + 4) {
            for i in 0..<count {
                let m = markStart + 6 + i * 14
                guard let type = try? b.u8(m + 1), type == 1,
                      let ref = try? b.u16(m + 2), ref < lengths.count,
                      let stamp = try? b.u32(m + 4) else { continue }
                let before = lengths[..<ref].reduce(0, +)
                chapters.append(before + max(Double(stamp) / 45000 - inTimes[ref], 0))
            }
        }
        let duration = lengths.reduce(0, +)
        return ParsedMPLS(clipNames: names, duration: duration,
                          chapters: DVDScanner.cleanChapters(chapters, duration: duration),
                          languages: languages, multiAngle: multiAngle)
    }

    /// Stream number table of the first play item: maps audio/subtitle PIDs to ISO 639-2 languages.
    static func parseSTN(_ b: ByteBuffer, itemStart p: Int, multiAngle: Bool) throws -> [Int: String] {
        var stn = p + 32
        if multiAngle {
            let angles = Int(try b.u8(stn))
            stn += 2 + max(angles - 1, 0) * 10
        }
        var counts: [Int] = []
        for i in 0..<7 { counts.append(Int(try b.u8(stn + 4 + i))) }
        var o = stn + 16
        var result: [Int: String] = [:]
        for _ in 0..<counts.reduce(0, +) {
            let entryLength = Int(try b.u8(o))
            let type = try b.u8(o + 1)
            var pid: Int?
            switch type {
            case 1: pid = try b.u16(o + 2)
            case 2, 4: pid = try b.u16(o + 4)
            case 3: pid = try b.u16(o + 3)
            default: break
            }
            o += 1 + entryLength
            let attrLength = Int(try b.u8(o))
            let coding = try b.u8(o + 1)
            var lang: String?
            switch coding {
            case 0x80...0x86, 0xA1, 0xA2: lang = try b.ascii(o + 3, 3)
            case 0x90, 0x91: lang = try b.ascii(o + 2, 3)
            case 0x92: lang = try b.ascii(o + 3, 3)
            default: break
            }
            o += 1 + attrLength
            if let pid, let lang, lang.allSatisfy({ $0.isLetter }) { result[pid] = lang.lowercased() }
        }
        return result
    }
}

extension BluRayPlaylist {
    /// ffmpeg input for this playlist: the clips joined with the concat protocol.
    var ffmpegInput: String {
        clips.count == 1 ? clips[0].path : "concat:" + clips.map(\.path).joined(separator: "|")
    }

    public var formattedDuration: String {
        let t = Int(duration.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t % 3600 / 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }

    /// Probes the playlist and returns a MediaInfo that MediaConverter can convert like any file.
    public func mediaInfo(discName: String, isMain: Bool, tools: FFmpegTools) async throws -> MediaInfo {
        let args = ["-v", "error", "-probesize", "100000000", "-analyzeduration", "100000000",
                    "-show_entries", "stream=index,id,codec_type,codec_name,channels:stream_tags=language:stream_disposition=attached_pic",
                    "-of", "json", ffmpegInput]
        let result = try await ProcessRunner.run(tools.ffprobe, args)
        guard result.status == 0 else {
            throw ProcessFailure(tool: "ffprobe", status: result.status, log: result.stderr, killedBySignal: result.killedBySignal)
        }
        var info = try MediaProbe.parse(result.stdout, url: clips[0])
        info.duration = duration
        info.inputArgs = ["-probesize", "100000000", "-analyzeduration", "100000000", "-i", ffmpegInput]
        info.chapters = chapterStarts
        // Streams the probe couldn't read (no packets in the first part) would make ffmpeg fail.
        info.streams.removeAll { $0.codec.isEmpty || $0.codec == "none" || ($0.type == "audio" && ($0.channels ?? 0) == 0) }
        info.title = isMain ? discName : "\(discName) - Playlist \(number)"
        for i in info.streams.indices {
            if info.streams[i].language == nil, let pid = info.streams[i].pid, let lang = languages[pid] {
                info.streams[i].language = lang
            }
        }
        return info
    }
}
