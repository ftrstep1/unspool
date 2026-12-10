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

    /// Regression: a disc with a subtitle palette but no subtitle streams made ffmpeg 9 refuse to start
    /// ("palette:s is not a decoding option").
    func testPaletteOnlyPassedWhenSubtitlesAreMapped() throws {
        var w: [String] = []
        var title = try DVDScanner.parseTitles(VideoTSDirectory(url: try fixture()), warnings: &w)[0]
        XCTAssertNotNil(title.subtitlePalette)
        let tools = FFmpegTools(ffmpeg: URL(fileURLWithPath: "/bin/ffmpeg"), ffprobe: URL(fileURLWithPath: "/bin/ffprobe"))
        let converter = Converter(tools: tools, options: ConversionOptions())
        let video = ProbedStream(id: 0x1E0, type: "video", codec: "mpeg2video", channels: nil)
        let audio = ProbedStream(id: 0x80, type: "audio", codec: "ac3", channels: 2)
        let sub = ProbedStream(id: 0x20, type: "subtitle", codec: "dvd_subtitle", channels: nil)
        let meta = URL(fileURLWithPath: "/tmp/m.txt"), out = URL(fileURLWithPath: "/tmp/o.mkv")

        let withSubs = converter.arguments(title: title, video: video, streams: [video, audio, sub], metadataFile: meta, output: out)
        XCTAssertTrue(withSubs.contains("-palette:s"))

        let noSubStream = converter.arguments(title: title, video: video, streams: [video, audio], metadataFile: meta, output: out)
        XCTAssertFalse(noSubStream.contains { $0.hasPrefix("-palette") })

        title.subtitleTracks = []
        let noSubTracks = converter.arguments(title: title, video: video, streams: [video, audio], metadataFile: meta, output: out)
        XCTAssertFalse(noSubTracks.contains { $0.hasPrefix("-palette") })
    }

    func testProbeParsing() {
        let json = #"{"streams":[{"codec_type":"data","id":"0x1bf"},{"codec_name":"mpeg2video","codec_type":"video","id":"0x1e0"},{"codec_name":"ac3","codec_type":"audio","id":"0x80","channels":6}]}"#
        let s = Converter.parseProbe(Data(json.utf8))
        XCTAssertEqual(s.map(\.id), [0x1BF, 0x1E0, 0x80])
        XCTAssertEqual(s[2].channels, 6)
    }

    // MARK: Subtitles

    func testWhisperJSONAndCues() {
        let json = #"{"result":{"language":"it"},"transcription":[{"offsets":{"from":1000,"to":3500},"text":" Hello there, how are you?","tokens":[{"text":"[_BEG_]","p":0.9},{"text":" Hello","p":0.95},{"text":" there","p":0.9}]},{"offsets":{"from":4000,"to":6000},"text":" Mumble","tokens":[{"text":" Mum","p":0.2},{"text":"ble","p":0.3}]},{"offsets":{"from":6000,"to":6200},"text":" [BLANK_AUDIO]","tokens":[]}]}"#
        let segs = WhisperJSON.parse(Data(json.utf8))
        XCTAssertEqual(segs.count, 3)
        XCTAssertEqual(segs[0].tokenProbabilities.count, 2)   // [_BEG_] ignored
        let cues = SRTWriter.cues(from: segs, expectEnglish: true, sourceLanguage: "it")
        XCTAssertEqual(cues.count, 2)                          // blank audio dropped
        XCTAssertFalse(cues[0].lowConfidence)
        XCTAssertTrue(cues[1].lowConfidence)
        let srt = SRTWriter.srt(cues)
        XCTAssertTrue(srt.hasPrefix("1\n00:00:01,000 --> 00:00:03,500\nHello there, how are you?\n\n2\n"))
    }

    func testLongSegmentsAreSplitAndWrapped() {
        let text = "This is a rather long line of dialogue that keeps going and going, and it certainly will not fit on one subtitle line at all."
        let pieces = SRTWriter.split(text, start: 10, end: 20)
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertEqual(pieces.first!.start, 10, accuracy: 0.001)
        XCTAssertEqual(pieces.last!.end, 20, accuracy: 0.001)
        XCTAssertEqual(pieces.map(\.text).joined(separator: " "), text)
        for p in pieces {
            for line in SRTWriter.wrap(p.text).split(separator: "\n") { XCTAssertLessThanOrEqual(line.count, 46) }
        }
    }

    func testEnglishCheck() {
        XCTAssertTrue(SRTWriter.looksEnglish("I don't know what you mean by that."))
        XCTAssertFalse(SRTWriter.looksEnglish("Non so cosa vuoi dire con questo, davvero."))
        XCTAssertFalse(SRTWriter.looksEnglish("何を言っているのか分かりません"))
        XCTAssertTrue(SRTWriter.looksEnglish("Ciao!"))   // too short to judge
    }

    func testDetectedLanguageParsing() {
        let log = "whisper_full_with_state: auto-detected language: fr (p = 0.987654)\n"
        let r = SubtitleEngine.parseDetectedLanguage(log)
        XCTAssertEqual(r?.0, "fr")
        XCTAssertEqual(r?.1 ?? 0, 0.9877, accuracy: 0.001)
    }

    func testAVIRemuxUnpacksBFrames() {
        let tools = FFmpegTools(ffmpeg: URL(fileURLWithPath: "/bin/ffmpeg"), ffprobe: URL(fileURLWithPath: "/bin/ffprobe"))
        let info = MediaInfo(url: URL(fileURLWithPath: "/tmp/old.avi"), duration: 60, formatName: "avi", streams: [
            MediaStream(index: 0, type: "video", codec: "mpeg4", channels: nil, language: nil, isAttachedPicture: false),
            MediaStream(index: 1, type: "audio", codec: "mp3", channels: 2, language: nil, isAttachedPicture: false),
        ])
        let args = MediaConverter(tools: tools, options: ConversionOptions()).arguments(info, output: URL(fileURLWithPath: "/tmp/o.mkv"))
        XCTAssertTrue(args.contains("mpeg4_unpack_bframes"))
        XCTAssertTrue(args.contains("0:1"))
    }

    func testLiveSegmentLineParsing() {
        let r = SubtitleEngine.parseSegmentLine("[00:43:12.500 --> 00:43:15.250]   Where are you going?")
        XCTAssertEqual(r?.end ?? 0, 43 * 60 + 15.25, accuracy: 0.001)
        XCTAssertEqual(r?.text, "Where are you going?")
        XCTAssertNil(SubtitleEngine.parseSegmentLine("whisper_print_timings: total time"))
    }

    func testBluRayPlaylistParsing() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures", withExtension: nil))
            .appendingPathComponent("BDMV/00000.mpls")
        let parsed = try BluRayScanner.parseMPLS(ByteBuffer(try Data(contentsOf: url), name: "00000.mpls"))
        XCTAssertEqual(parsed.clipNames, ["00001", "00002"])
        XCTAssertEqual(parsed.duration, 20, accuracy: 0.01)
        XCTAssertEqual(parsed.chapters.count, 3)
        XCTAssertEqual(parsed.chapters[1], 6, accuracy: 0.01)
        XCTAssertEqual(parsed.chapters[2], 12, accuracy: 0.01)
        XCTAssertEqual(parsed.languages[0x1100], "eng")
        XCTAssertEqual(parsed.languages[0x1101], "fra")
        XCTAssertFalse(parsed.multiAngle)
    }

    func testBluRayArgumentsUseConcatAndChapters() {
        let tools = FFmpegTools(ffmpeg: URL(fileURLWithPath: "/bin/ffmpeg"), ffprobe: URL(fileURLWithPath: "/bin/ffprobe"))
        var info = MediaInfo(url: URL(fileURLWithPath: "/tmp/BDMV/STREAM/00001.m2ts"), duration: 20, formatName: "mpegts", streams: [
            MediaStream(index: 0, type: "video", codec: "h264", channels: nil, language: nil, isAttachedPicture: false, pid: 0x1011),
            MediaStream(index: 1, type: "audio", codec: "pcm_bluray", channels: 6, language: "eng", isAttachedPicture: false, pid: 0x1100),
            MediaStream(index: 2, type: "subtitle", codec: "hdmv_pgs_subtitle", channels: nil, language: "eng", isAttachedPicture: false, pid: 0x1200),
        ])
        info.inputArgs = ["-i", "concat:a.m2ts|b.m2ts"]
        info.chapters = [0, 6, 12]
        let mkv = MediaConverter(tools: tools, options: ConversionOptions()).arguments(info, output: URL(fileURLWithPath: "/tmp/o.mkv"))
        XCTAssertTrue(mkv.contains("concat:a.m2ts|b.m2ts"))
        XCTAssertTrue(mkv.contains("ffmetadata"))
        XCTAssertEqual(mkv[mkv.firstIndex(of: "-map_chapters")! + 1], "1")
        XCTAssertEqual(mkv[mkv.firstIndex(of: "-c:a:0")! + 1], "flac")
        XCTAssertTrue(mkv.contains("0:2"), "PGS subtitles are kept in MKV")
        var mp4Options = ConversionOptions()
        mp4Options.format = .mp4H264
        let mp4 = MediaConverter(tools: tools, options: mp4Options).arguments(info, output: URL(fileURLWithPath: "/tmp/o.mp4"))
        XCTAssertFalse(mp4.contains("0:2"), "picture subtitles can't go in MP4")
        XCTAssertTrue(mp4.contains("language=eng"))
    }
}
