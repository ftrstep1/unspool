import XCTest
@testable import UnspoolCore

final class UnspoolCoreTests: XCTestCase {
    func fixture() throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: "Fixtures", withExtension: nil)).appendingPathComponent("VIDEO_TS")
    }

    func testParsesTestDisc() throws {
        // Fixture authored with dvdauthor: title 1 = 60 s, 3 chapters, EN+FR audio, EN subtitles;
        // title 2 = same video without chapters; title 3 = 10 s 4:3 clip in its own title set.
        let titles = try {
            var w: [String] = []
            return try DVDScanner.parseTitles(VideoTSDirectory(url: try fixture()), warnings: &w)
        }()
        XCTAssertEqual(titles.count, 3)
        let t1 = titles[0]
        XCTAssertEqual(t1.duration, 59.97, accuracy: 0.1)
        XCTAssertEqual(t1.chapterStarts.count, 3)
        XCTAssertEqual(t1.chapterStarts[1], 19.8, accuracy: 0.1)
        XCTAssertEqual(t1.aspect, .widescreen)
        XCTAssertEqual(t1.audioTracks.map(\.languageCode), ["en", "fr"])
        XCTAssertEqual(t1.audioTracks.map(\.ffmpegStreamID), [0x80, 0x81])
        XCTAssertEqual(t1.subtitleTracks.map(\.ffmpegStreamID), [0x20])
        XCTAssertNotNil(t1.subtitlePalette)
        XCTAssertEqual(titles[2].titleSet, 2)
        XCTAssertEqual(titles[2].aspect, .standard)
        XCTAssertEqual(titles[2].duration, 10, accuracy: 0.1)
    }

    func testChapterCleanup() {
        XCTAssertEqual(DVDScanner.cleanChapters([0, 0.2, 30, 30.5, 59.8], duration: 60), [0, 30])
        XCTAssertEqual(DVDScanner.cleanChapters([0], duration: 60), [0])
    }

    func testPalette() {
        XCTAssertEqual(DVDScanner.yCrCbToRGB(y: 235, cr: 128, cb: 128), 0xEBEBEB)
        XCTAssertEqual(DVDScanner.yCrCbToRGB(y: 16, cr: 128, cb: 128), 0x101010)
    }

    func testProbeParsing() {
        let json = #"{"streams":[{"codec_type":"data","id":"0x1bf"},{"codec_name":"mpeg2video","codec_type":"video","id":"0x1e0"},{"codec_name":"ac3","codec_type":"audio","id":"0x80","channels":6}]}"#
        let s = Converter.parseProbe(Data(json.utf8))
        XCTAssertEqual(s.map(\.id), [0x1BF, 0x1E0, 0x80])
        XCTAssertEqual(s[2].channels, 6)
    }
}
