import Foundation

/// One DVD sector is always 2048 bytes.
public let dvdSectorSize: Int64 = 2048

/// A run of sectors inside a title set's VOB files (VTS_xx_1.VOB, VTS_xx_2.VOB, ...),
/// addressed as if those files were one continuous file.
public struct DVDCell: Hashable, Sendable {
    public var firstSector: UInt32
    public var lastSector: UInt32
    public var duration: Double

    public init(firstSector: UInt32, lastSector: UInt32, duration: Double) {
        self.firstSector = firstSector
        self.lastSector = lastSector
        self.duration = duration
    }

    public var sectorCount: Int64 {
        lastSector >= firstSector ? Int64(lastSector - firstSector) + 1 : 0
    }
}

public enum DVDAudioCodec: String, Sendable {
    case ac3 = "Dolby Digital"
    case mpeg = "MPEG"
    case lpcm = "PCM"
    case dts = "DTS"
    case unknown = "Audio"

    init(codingMode: UInt8) {
        switch codingMode {
        case 0: self = .ac3
        case 2, 3: self = .mpeg
        case 4: self = .lpcm
        case 6: self = .dts
        default: self = .unknown
        }
    }

    /// The stream id that ffmpeg's MPEG-PS demuxer gives this track.
    func ffmpegStreamID(physicalNumber n: Int) -> Int {
        switch self {
        case .ac3, .unknown: return 0x80 + n
        case .dts: return 0x88 + n
        case .lpcm: return 0xA0 + n
        case .mpeg: return 0x1C0 + n
        }
    }
}

public struct DVDAudioTrack: Hashable, Sendable, Identifiable {
    public var id: Int { ffmpegStreamID }
    public var codec: DVDAudioCodec
    public var channels: Int
    /// Two-letter ISO 639-1 code from the disc, if any.
    public var languageCode: String?
    public var ffmpegStreamID: Int

    public var channelDescription: String {
        switch channels {
        case 1: return "Mono"
        case 2: return "Stereo"
        case 6: return "5.1"
        case 8: return "7.1"
        default: return "\(channels) ch"
        }
    }

    public var displayName: String {
        let lang = Languages.displayName(languageCode) ?? "Unknown language"
        return "\(lang) · \(codec.rawValue) \(channelDescription)"
    }
}

public struct DVDSubtitleTrack: Hashable, Sendable, Identifiable {
    public var id: Int { ffmpegStreamID }
    public var languageCode: String?
    public var ffmpegStreamID: Int

    public var displayName: String {
        Languages.displayName(languageCode) ?? "Unknown language"
    }
}

public enum DVDAspect: String, Sendable {
    case standard = "4:3"
    case widescreen = "16:9"
}

public enum DVDVideoStandard: String, Sendable {
    case ntsc = "NTSC"
    case pal = "PAL"
}

public struct DVDTitle: Identifiable, Hashable, Sendable {
    /// Title number as a DVD player shows it (1-based).
    public var id: Int { number }
    public var number: Int
    public var titleSet: Int
    public var cells: [DVDCell]
    /// Chapter start times in seconds. Always starts with 0 when there are any.
    public var chapterStarts: [Double]
    public var duration: Double
    public var aspect: DVDAspect?
    public var standard: DVDVideoStandard?
    public var width: Int?
    public var height: Int?
    public var audioTracks: [DVDAudioTrack]
    public var subtitleTracks: [DVDSubtitleTrack]
    /// Subtitle colour palette as 0xRRGGBB values (16 entries), when the disc has one.
    public var subtitlePalette: [UInt32]?
    public var angles: Int
    /// True when the IFO files could not be read and this title is simply
    /// every VOB of a title set played in order.
    public var isFallback: Bool

    public var totalBytes: Int64 {
        cells.reduce(0) { $0 + $1.sectorCount } * dvdSectorSize
    }

    public var formattedDuration: String {
        guard duration > 0 else { return "—" }
        let total = Int(duration.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

public struct DVDDisc: Sendable {
    public var name: String
    public var videoTSURL: URL
    public var titles: [DVDTitle]
    public var warnings: [String]

    /// The title most likely to be "the movie": the longest one.
    public var mainTitle: DVDTitle? {
        titles.max { a, b in
            a.duration != b.duration ? a.duration < b.duration : a.totalBytes < b.totalBytes
        }
    }
}

public enum Languages {
    public static func displayName(_ code: String?) -> String? {
        guard let code, !code.isEmpty else { return nil }
        return Locale.current.localizedString(forLanguageCode: code)?.capitalized ?? code
    }

    /// Three-letter code for container metadata (MKV/MP4 want ISO 639-2).
    public static func alpha3(_ code: String?) -> String? {
        guard let code, code.count == 2 else { return nil }
        #if canImport(Darwin)
        return Locale.LanguageCode(code).identifier(.alpha3)
        #else
        return nil
        #endif
    }
}
