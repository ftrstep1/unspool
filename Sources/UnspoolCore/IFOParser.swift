import Foundation

public enum DVDError: LocalizedError {
    case notADVDFolder(URL)
    case badIFO(String)
    case noTitles

    public var errorDescription: String? {
        switch self {
        case .notADVDFolder(let url):
            return "“\(url.lastPathComponent)” doesn’t look like a DVD. Drop a VIDEO_TS folder, or the folder that contains it."
        case .badIFO(let why):
            return "The disc’s index file is damaged: \(why)"
        case .noTitles:
            return "No video was found in this VIDEO_TS folder."
        }
    }
}

/// Bounds-checked big-endian reader for IFO files.
struct ByteBuffer {
    let bytes: [UInt8]
    let name: String

    init(_ data: Data, name: String) {
        self.bytes = [UInt8](data)
        self.name = name
    }

    var count: Int { bytes.count }

    func u8(_ o: Int) throws -> UInt8 {
        guard o >= 0, o < bytes.count else { throw DVDError.badIFO("\(name) is too short") }
        return bytes[o]
    }

    func u16(_ o: Int) throws -> Int {
        Int(try u8(o)) << 8 | Int(try u8(o + 1))
    }

    func u32(_ o: Int) throws -> UInt32 {
        UInt32(try u8(o)) << 24 | UInt32(try u8(o + 1)) << 16 | UInt32(try u8(o + 2)) << 8 | UInt32(try u8(o + 3))
    }

    func ascii(_ o: Int, _ n: Int) throws -> String {
        guard o >= 0, o + n <= bytes.count else { throw DVDError.badIFO("\(name) is too short") }
        return String(decoding: bytes[o..<o + n], as: UTF8.self)
    }

    /// DVD playback time: 4 BCD bytes hh mm ss ff, the top two bits of ff give the frame rate.
    func playbackTime(_ o: Int) throws -> Double {
        func bcd(_ v: UInt8) -> Double { Double((v >> 4) * 10 + (v & 0x0F)) }
        let h = try u8(o), m = try u8(o + 1), s = try u8(o + 2), f = try u8(o + 3)
        let fps: Double = (f >> 6) == 3 ? 30000.0 / 1001.0 : 25.0
        return bcd(h) * 3600 + bcd(m) * 60 + bcd(s) + bcd(f & 0x3F) / fps
    }
}

/// Finds files in a VIDEO_TS folder regardless of upper/lower case.
struct VideoTSDirectory {
    let url: URL
    private let names: [String: URL]

    init(url: URL) throws {
        self.url = url
        let items = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey])
        var map: [String: URL] = [:]
        for item in items { map[item.lastPathComponent.uppercased()] = item }
        self.names = map
    }

    func file(_ name: String) -> URL? { names[name.uppercased()] }

    func vobFiles(titleSet: Int) -> [URL] {
        var result: [URL] = []
        for part in 1...9 {
            guard let f = file(String(format: "VTS_%02d_%d.VOB", titleSet, part)) else { break }
            result.append(f)
        }
        return result
    }

    var titleSetsWithVideo: [Int] {
        (1...99).filter { file(String(format: "VTS_%02d_1.VOB", $0)) != nil }
    }

    /// Reads an IFO, falling back to its .BUP backup copy if the IFO is missing or unreadable.
    func readIFO(_ base: String, magic: String) throws -> ByteBuffer {
        var lastError: Error = DVDError.badIFO("\(base).IFO is missing")
        for ext in ["IFO", "BUP"] {
            guard let f = file("\(base).\(ext)") else { continue }
            do {
                let buf = ByteBuffer(try Data(contentsOf: f), name: f.lastPathComponent)
                guard try buf.ascii(0, 12) == magic else {
                    throw DVDError.badIFO("\(f.lastPathComponent) has the wrong header")
                }
                return buf
            } catch {
                lastError = error
            }
        }
        throw lastError
    }
}

public enum DVDScanner {
    /// Accepts a VIDEO_TS folder, the folder (or mounted disc) containing one,
    /// or a renamed folder that holds VIDEO_TS.IFO directly.
    public static func locateVideoTS(_ url: URL) throws -> (videoTS: URL, discName: String) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { throw DVDError.notADVDFolder(url) }
        let folder = isDir.boolValue ? url : url.deletingLastPathComponent()

        func hasIFO(_ dir: URL) -> Bool {
            ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).contains { $0.uppercased() == "VIDEO_TS.IFO" }
        }

        if folder.lastPathComponent.uppercased() == "VIDEO_TS" || hasIFO(folder) {
            let name = folder.lastPathComponent.uppercased() == "VIDEO_TS"
                ? folder.deletingLastPathComponent().lastPathComponent
                : folder.lastPathComponent
            return (folder, name.isEmpty || name == "/" ? "DVD" : name)
        }
        let children = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        if let child = children.first(where: { $0.lastPathComponent.uppercased() == "VIDEO_TS" }) {
            return (child, folder.lastPathComponent)
        }
        throw DVDError.notADVDFolder(url)
    }

    public static func scan(_ url: URL) throws -> DVDDisc {
        let (videoTSURL, discName) = try locateVideoTS(url)
        let dir = try VideoTSDirectory(url: videoTSURL)
        var warnings: [String] = []
        var titles: [DVDTitle] = []

        do {
            titles = try parseTitles(dir, warnings: &warnings)
        } catch {
            warnings.append("Couldn’t read the disc menu (\(error.localizedDescription)). Showing each video set as one title instead, without chapters.")
            titles = []
        }

        // Title sets the menu doesn't reach, or whose IFO was unreadable, still get converted.
        let covered = Set(titles.map(\.titleSet))
        var next = (titles.map(\.number).max() ?? 0) + 1
        for vts in dir.titleSetsWithVideo where !covered.contains(vts) {
            if let t = fallbackTitle(dir, titleSet: vts, number: next) {
                titles.append(t)
                next += 1
            }
        }

        titles.removeAll { $0.totalBytes == 0 }
        Diagnostics.shared.record("Opened \(videoTSURL.path)", "\(titles.count) titles; warnings: \(warnings.isEmpty ? "none" : warnings.joined(separator: " | "))")
        guard !titles.isEmpty else { throw DVDError.noTitles }
        return DVDDisc(name: discName, videoTSURL: videoTSURL, titles: titles, warnings: warnings)
    }

    // MARK: - Fallback

    static func fallbackTitle(_ dir: VideoTSDirectory, titleSet: Int, number: Int) -> DVDTitle? {
        let size = dir.vobFiles(titleSet: titleSet).reduce(Int64(0)) { sum, url in
            sum + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        let sectors = size / dvdSectorSize
        guard sectors > 0 else { return nil }
        return DVDTitle(
            number: number, titleSet: titleSet,
            cells: [DVDCell(firstSector: 0, lastSector: UInt32(sectors - 1), duration: 0)],
            chapterStarts: [], duration: 0, aspect: nil, standard: nil, width: nil, height: nil,
            audioTracks: [], subtitleTracks: [], subtitlePalette: nil, angles: 1, isFallback: true)
    }

    // MARK: - IFO parsing

    struct TitleEntry {
        var number: Int
        var angles: Int
        var titleSet: Int
        var titleInSet: Int
    }

    static func parseTitles(_ dir: VideoTSDirectory, warnings: inout [String]) throws -> [DVDTitle] {
        let vmg = try dir.readIFO("VIDEO_TS", magic: "DVDVIDEO-VMG")
        let tt = Int(try vmg.u32(0xC4)) * 2048
        let count = try vmg.u16(tt)
        guard count > 0, count < 100 else { throw DVDError.badIFO("title table is empty") }

        var entries: [TitleEntry] = []
        for i in 0..<count {
            let o = tt + 8 + i * 12
            entries.append(TitleEntry(
                number: i + 1,
                angles: Int(try vmg.u8(o + 1)),
                titleSet: Int(try vmg.u8(o + 6)),
                titleInSet: Int(try vmg.u8(o + 7))))
        }

        var vtsCache: [Int: ByteBuffer] = [:]
        var failedSets: Set<Int> = []
        var titles: [DVDTitle] = []
        for e in entries {
            if failedSets.contains(e.titleSet) { continue }
            do {
                let vts: ByteBuffer
                if let cached = vtsCache[e.titleSet] {
                    vts = cached
                } else {
                    vts = try dir.readIFO(String(format: "VTS_%02d_0", e.titleSet), magic: "DVDVIDEO-VTS")
                    vtsCache[e.titleSet] = vts
                }
                titles.append(try parseTitle(vts, entry: e))
            } catch {
                failedSets.insert(e.titleSet)
                warnings.append("Title set \(e.titleSet) has a damaged index (\(error.localizedDescription)); it will be converted without chapters.")
            }
        }
        return titles
    }

    struct PGC {
        var programEntryCells: [Int]   // 1-based cell number where each program starts
        var cells: [(cell: DVDCell, angleBlockMode: UInt8, angleBlockType: UInt8)]
        var playbackTime: Double
        var audioControl: [Int]
        var subpictureControl: [UInt32]
        var palette: [UInt32]
    }

    static func parsePGC(_ vts: ByteBuffer, pgciStart: Int, number: Int) throws -> PGC {
        let count = try vts.u16(pgciStart)
        guard number >= 1, number <= count else { throw DVDError.badIFO("program chain \(number) is missing") }
        let p = pgciStart + Int(try vts.u32(pgciStart + 8 + (number - 1) * 8 + 4))
        let programs = Int(try vts.u8(p + 2))
        let cellCount = Int(try vts.u8(p + 3))
        let programMap = p + (try vts.u16(p + 0xE6))
        let cellTable = p + (try vts.u16(p + 0xE8))

        var entryCells: [Int] = []
        for i in 0..<programs { entryCells.append(Int(try vts.u8(programMap + i))) }

        var cells: [(cell: DVDCell, angleBlockMode: UInt8, angleBlockType: UInt8)] = []
        for i in 0..<cellCount {
            let c = cellTable + i * 24
            let flags = try vts.u8(c)
            let cell = DVDCell(
                firstSector: try vts.u32(c + 0x08),
                lastSector: try vts.u32(c + 0x14),
                duration: try vts.playbackTime(c + 0x04))
            cells.append((cell, flags >> 6, (flags >> 4) & 0x3))
        }

        let audio = try (0..<8).map { try vts.u16(p + 0x0C + $0 * 2) }
        let subs = try (0..<32).map { try vts.u32(p + 0x1C + $0 * 4) }
        let palette = try (0..<16).map { i -> UInt32 in
            let o = p + 0xA4 + i * 4
            return yCrCbToRGB(y: try vts.u8(o + 1), cr: try vts.u8(o + 2), cb: try vts.u8(o + 3))
        }
        return PGC(programEntryCells: entryCells, cells: cells, playbackTime: try vts.playbackTime(p + 4),
                   audioControl: audio, subpictureControl: subs, palette: palette)
    }

    static func parseTitle(_ vts: ByteBuffer, entry: TitleEntry) throws -> DVDTitle {
        // Chapters (part-of-title table) for this title within the title set.
        let ptt = Int(try vts.u32(0xC8)) * 2048
        let pttTitles = try vts.u16(ptt)
        let pttEnd = Int(try vts.u32(ptt + 4))
        guard entry.titleInSet >= 1, entry.titleInSet <= pttTitles else {
            throw DVDError.badIFO("title \(entry.number) points to a missing chapter table")
        }
        let start = Int(try vts.u32(ptt + 8 + (entry.titleInSet - 1) * 4))
        let end = entry.titleInSet < pttTitles ? Int(try vts.u32(ptt + 8 + entry.titleInSet * 4)) : pttEnd + 1
        var parts: [(pgc: Int, program: Int)] = []
        var o = start
        while o + 4 <= end {
            parts.append((try vts.u16(ptt + o), try vts.u16(ptt + o + 2)))
            o += 4
        }
        guard !parts.isEmpty else { throw DVDError.badIFO("title \(entry.number) has no chapters") }

        // Program chains in the order the title plays them.
        let pgciStart = Int(try vts.u32(0xCC)) * 2048
        var pgcOrder: [Int] = []
        for part in parts where !pgcOrder.contains(part.pgc) { pgcOrder.append(part.pgc) }
        let pgcs = try pgcOrder.map { try parsePGC(vts, pgciStart: pgciStart, number: $0) }

        var cells: [DVDCell] = []
        var chapterStarts: [Double] = []
        var elapsed = 0.0
        for (pgcNumber, pgc) in zip(pgcOrder, pgcs) {
            var cellStartTimes: [Int: Double] = [:]   // 1-based cell number -> start time in title
            for (i, c) in pgc.cells.enumerated() {
                // Multi-angle blocks: keep angle 1 only (the first cell of each block).
                if c.angleBlockType == 1 && c.angleBlockMode != 1 { continue }
                cellStartTimes[i + 1] = elapsed
                cells.append(c.cell)
                elapsed += c.cell.duration
            }
            for part in parts where part.pgc == pgcNumber {
                guard part.program >= 1, part.program <= pgc.programEntryCells.count else { continue }
                let entryCell = pgc.programEntryCells[part.program - 1]
                if let t = cellStartTimes.filter({ $0.key >= entryCell }).min(by: { $0.key < $1.key })?.value {
                    chapterStarts.append(t)
                }
            }
        }
        var duration = elapsed
        if duration <= 0 { duration = pgcs.reduce(0) { $0 + $1.playbackTime } }
        chapterStarts = cleanChapters(chapterStarts, duration: duration)

        // Video attributes.
        let v0 = try vts.u8(0x200), v1 = try vts.u8(0x201)
        let standard: DVDVideoStandard = ((v0 >> 4) & 3) == 1 ? .pal : .ntsc
        let aspect: DVDAspect = ((v0 >> 2) & 3) == 3 ? .widescreen : .standard
        let fullHeight = standard == .pal ? 576 : 480
        let (width, height): (Int, Int) = {
            switch (v1 >> 3) & 7 {
            case 1: return (704, fullHeight)
            case 2: return (352, fullHeight)
            case 3: return (352, fullHeight / 2)
            default: return (720, fullHeight)
            }
        }()

        let first = pgcs[0]

        // Audio tracks.
        var audio: [DVDAudioTrack] = []
        let audioCount = min(try vts.u16(0x202), 8)
        for i in 0..<audioCount {
            let a = 0x204 + i * 8
            let b0 = try vts.u8(a), b1 = try vts.u8(a + 1)
            let codec = DVDAudioCodec(codingMode: b0 >> 5)
            let control = first.audioControl[i]
            let physical = control & 0x8000 != 0 ? (control >> 8) & 0x7 : i
            let hasLanguage = (b0 >> 2) & 3 == 1
            audio.append(DVDAudioTrack(
                codec: codec,
                channels: Int(b1 & 0x7) + 1,
                languageCode: hasLanguage ? languageCode(try vts.u8(a + 2), try vts.u8(a + 3)) : nil,
                ffmpegStreamID: codec.ffmpegStreamID(physicalNumber: physical)))
        }

        // Subtitle tracks.
        var subtitles: [DVDSubtitleTrack] = []
        let subCount = min(try vts.u16(0x254), 32)
        for i in 0..<subCount {
            let s = 0x256 + i * 6
            let control = first.subpictureControl[i]
            var physical = i
            if control & 0x8000_0000 != 0 {
                physical = Int(aspect == .widescreen ? (control >> 16) & 0x1F : (control >> 24) & 0x1F)
            }
            let id = 0x20 + physical
            if subtitles.contains(where: { $0.ffmpegStreamID == id }) { continue }
            let hasLanguage = (try vts.u8(s)) & 3 == 1
            subtitles.append(DVDSubtitleTrack(
                languageCode: hasLanguage ? languageCode(try vts.u8(s + 2), try vts.u8(s + 3)) : nil,
                ffmpegStreamID: id))
        }

        let palette = first.palette.allSatisfy({ $0 == first.palette[0] }) ? nil : first.palette

        return DVDTitle(
            number: entry.number, titleSet: entry.titleSet, cells: cells, chapterStarts: chapterStarts,
            duration: duration, aspect: aspect, standard: standard, width: width, height: height,
            audioTracks: audio, subtitleTracks: subtitles, subtitlePalette: palette,
            angles: max(entry.angles, 1), isFallback: false)
    }

    /// Drops duplicate or near-zero-length chapters, which DVD recorders often write.
    static func cleanChapters(_ starts: [Double], duration: Double) -> [Double] {
        var result: [Double] = []
        for t in starts.sorted() {
            if let last = result.last, t - last < 1.0 { continue }
            if duration > 0, result.count > 0, duration - t < 1.0 { continue }
            result.append(t)
        }
        if let f = result.first, f > 0 { result[0] = 0 }
        return result.count > 1 ? result : (result.isEmpty ? [] : [0])
    }

    static func languageCode(_ a: UInt8, _ b: UInt8) -> String? {
        guard (0x61...0x7A).contains(a | 0x20), (0x61...0x7A).contains(b | 0x20) else { return nil }
        return String(decoding: [a | 0x20, b | 0x20], as: UTF8.self)
    }

    static func yCrCbToRGB(y: UInt8, cr: UInt8, cb: UInt8) -> UInt32 {
        let Y = Double(y), Cr = Double(cr) - 128, Cb = Double(cb) - 128
        func clamp(_ v: Double) -> UInt32 { UInt32(max(0, min(255, v.rounded()))) }
        let r = clamp(Y + 1.402 * Cr)
        let g = clamp(Y - 0.344136 * Cb - 0.714136 * Cr)
        let b = clamp(Y + 1.772 * Cb)
        return r << 16 | g << 8 | b
    }
}
