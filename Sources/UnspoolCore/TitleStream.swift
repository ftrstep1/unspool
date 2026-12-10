import Foundation

/// Reads a title's cells out of the VOB files of its title set, in play order,
/// as one continuous MPEG program stream. This is what gets piped into ffmpeg.
public final class TitleStream {
    private struct Part {
        let url: URL
        let startSector: Int64
        let sectors: Int64
    }

    private let parts: [Part]
    private var ranges: [(first: Int64, last: Int64)]
    private var rangeIndex = 0
    private var nextSector: Int64 = 0
    private var openHandle: (index: Int, handle: FileHandle)?

    public let totalBytes: Int64
    public private(set) var bytesRead: Int64 = 0

    public init(title: DVDTitle, videoTSURL: URL) throws {
        let dir = try VideoTSDirectory(url: videoTSURL)
        var parts: [Part] = []
        var position: Int64 = 0
        for url in dir.vobFiles(titleSet: title.titleSet) {
            let size = Int64((try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            let sectors = size / dvdSectorSize
            parts.append(Part(url: url, startSector: position, sectors: sectors))
            position += sectors
        }
        self.parts = parts
        let available = position

        // Clamp every cell to what is actually on disk.
        var ranges: [(first: Int64, last: Int64)] = []
        for cell in title.cells {
            let first = Int64(cell.firstSector)
            let last = min(Int64(cell.lastSector), available - 1)
            if first <= last { ranges.append((first, last)) }
        }
        self.ranges = ranges
        self.nextSector = ranges.first?.first ?? 0
        self.totalBytes = ranges.reduce(0) { $0 + ($1.last - $1.first + 1) } * dvdSectorSize
    }

    deinit { try? openHandle?.handle.close() }

    /// Returns the next chunk (up to `maxSectors` sectors), or nil when the title is finished.
    public func nextChunk(maxSectors: Int64 = 512) throws -> Data? {
        while rangeIndex < ranges.count {
            let range = ranges[rangeIndex]
            if nextSector > range.last {
                rangeIndex += 1
                if rangeIndex < ranges.count { nextSector = ranges[rangeIndex].first }
                continue
            }
            guard let partIndex = parts.firstIndex(where: { nextSector >= $0.startSector && nextSector < $0.startSector + $0.sectors }) else {
                rangeIndex = ranges.count
                return nil
            }
            let part = parts[partIndex]
            let count = min(maxSectors, range.last - nextSector + 1, part.startSector + part.sectors - nextSector)
            let handle = try handleFor(partIndex)
            try handle.seek(toOffset: UInt64((nextSector - part.startSector) * dvdSectorSize))
            let data = try handle.read(upToCount: Int(count * dvdSectorSize)) ?? Data()
            nextSector += count
            bytesRead += count * dvdSectorSize
            if data.isEmpty { continue }
            return data
        }
        return nil
    }

    private func handleFor(_ index: Int) throws -> FileHandle {
        if let open = openHandle, open.index == index { return open.handle }
        try? openHandle?.handle.close()
        let h = try FileHandle(forReadingFrom: parts[index].url)
        openHandle = (index, h)
        return h
    }
}
