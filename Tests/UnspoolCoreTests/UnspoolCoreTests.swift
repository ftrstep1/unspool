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

    func testTrackFileParsing() throws {
        let json = """
        {"streams":[
          {"index":0,"codec_name":"hevc","codec_type":"video","width":3840,"height":2160,"disposition":{"default":1,"attached_pic":0}},
          {"index":1,"codec_name":"truehd","codec_type":"audio","profile":"Dolby TrueHD + Dolby Atmos","channels":8,"tags":{"language":"eng"},"disposition":{"default":1}},
          {"index":2,"codec_name":"ac3","codec_type":"audio","channels":6,"tags":{"LANGUAGE":"fre","title":""},"disposition":{"default":0}},
          {"index":3,"codec_name":"ac3","codec_type":"audio","channels":2,"tags":{"language":"eng","title":"Commentary"},"disposition":{"comment":1}},
          {"index":4,"codec_name":"hdmv_pgs_subtitle","codec_type":"subtitle","tags":{"language":"eng"},"disposition":{"forced":1}},
          {"index":5,"codec_name":"subrip","codec_type":"subtitle","tags":{"language":"ger"},"disposition":{"hearing_impaired":1}},
          {"index":6,"codec_name":"ttf","codec_type":"attachment","tags":{"filename":"font.ttf"}}
        ],"format":{"duration":"7200.5","size":"1234567"}}
        """
        let file = try TrackEditor.parse(Data(json.utf8), url: URL(fileURLWithPath: "/tmp/m.mkv"))
        XCTAssertEqual(file.audio.map(\.index), [1, 2, 3])
        XCTAssertEqual(file.subtitles.map(\.index), [4, 5])
        XCTAssertEqual(file.attachments.map(\.index), [6])
        XCTAssertEqual(file.audio[1].language, "fre", "upper-case tag names are read")
        XCTAssertNil(file.audio[1].title, "empty titles are ignored")
        XCTAssertEqual(file.audio[0].formatDescription, "Dolby TrueHD Atmos 7.1")
        XCTAssertEqual(file.audio[1].formatDescription, "Dolby Digital 5.1")
        XCTAssertEqual(file.audio[2].flags, ["Commentary"])
        XCTAssertEqual(file.subtitles[0].flags, ["Forced"])
        XCTAssertEqual(file.subtitles[0].formatDescription, "PGS (picture)")
        XCTAssertEqual(file.subtitles[1].flags, ["SDH"])
        XCTAssertEqual(file.video[0].formatDescription, "HEVC 3840×2160")
        XCTAssertEqual(file.size, 1234567)
        let all = TrackSelection(keepingEverythingIn: file)
        XCTAssertEqual(all.keep, [1, 2, 3, 4, 5])
        XCTAssertEqual(all.defaultAudio, 1)
        XCTAssertNil(all.defaultSubtitle)
    }

    func testLanguageNames() {
        XCTAssertEqual(Languages.name("eng"), "English")
        XCTAssertEqual(Languages.name("fre"), "French")
        XCTAssertEqual(Languages.name("ger"), "German")
        XCTAssertEqual(Languages.name("fra"), "French")
        XCTAssertEqual(Languages.name("ja"), "Japanese")
        XCTAssertEqual(Languages.name("und"), "Unknown language")
        XCTAssertEqual(Languages.name(nil), "Unknown language")
    }

    func testTrackRemovalArguments() {
        var file = TrackFile(url: URL(fileURLWithPath: "/tmp/m.mkv"), duration: 10, size: 1, tracks: [])
        func track(_ i: Int, _ type: String, _ lang: String?, default d: Bool = false, forced: Bool = false) -> Track {
            var t = Track(index: i, type: type, codec: "x")
            t.language = lang; t.isDefault = d; t.isForced = forced
            return t
        }
        file.tracks = [track(0, "video", nil), track(1, "audio", "eng", default: true), track(2, "audio", "fre"),
                       track(3, "subtitle", "eng"), track(4, "subtitle", "fre", forced: true), track(5, "attachment", nil)]
        // Drop English audio (the default) and English subtitles.
        let sel = TrackSelection(keep: [2, 4], defaultAudio: 1, defaultSubtitle: nil)
        let a = TrackEditor.arguments(file, selection: sel, output: URL(fileURLWithPath: "/tmp/o.mkv"))
        let maps = a.indices.filter { a[$0] == "-map" }.map { a[$0 + 1] }
        XCTAssertEqual(maps, ["0:0", "0:2", "0:4", "0:5"], "video, kept tracks and attachments, in order")
        XCTAssertEqual(a[a.firstIndex(of: "-c")! + 1], "copy")
        XCTAssertEqual(a[a.firstIndex(of: "-disposition:a:0")! + 1], "default", "first kept audio becomes the default")
        XCTAssertEqual(a[a.firstIndex(of: "-disposition:s:0")! + 1], "forced", "forced flag kept, not shown by default")
        XCTAssertFalse(a.contains("-disposition:a:1"))
        XCTAssertEqual(a[a.firstIndex(of: "-default_mode")! + 1], "passthrough")
    }

    // MARK: Merge

    func clip(_ name: String, codec: String = "h264", w: Int = 1920, h: Int = 1080, extradata: String = "CRC32:aa",
              audio: [(String, Int)] = [("aac", 2)], subs: [String] = [], duration: Double = 10) -> MergeClip {
        var v = MergeClip.Video(index: 0, codec: codec, width: w, height: h)
        v.pixelFormat = "yuv420p"
        v.frameRate = "25/1"
        v.extradata = extradata
        let a = audio.enumerated().map { i, x in
            var t = MergeClip.Audio(index: i + 1, codec: x.0)
            t.sampleRate = 48000
            t.channels = x.1
            return t
        }
        let s = subs.enumerated().map { MergeClip.Subtitle(index: audio.count + 1 + $0.offset, codec: $0.element) }
        return MergeClip(url: URL(fileURLWithPath: "/tmp/\(name)"), duration: duration, size: 1000, video: v, audio: a, subtitles: s)
    }

    func testMergeClipParsing() throws {
        let json = """
        {"streams":[
          {"index":0,"codec_name":"mjpeg","codec_type":"video","width":300,"height":300,"disposition":{"attached_pic":1}},
          {"index":1,"codec_name":"h264","codec_type":"video","width":1920,"height":1080,"pix_fmt":"yuv420p","sample_aspect_ratio":"1:1",
           "avg_frame_rate":"30000/1001","extradata_hash":"CRC32:12","side_data_list":[{"rotation":-90}],"disposition":{"attached_pic":0}},
          {"index":2,"codec_name":"aac","codec_type":"audio","sample_rate":"48000","channels":2,"tags":{"language":"eng"},"disposition":{"default":1}},
          {"index":3,"codec_name":"mov_text","codec_type":"subtitle","tags":{"language":"eng"}}
        ],"format":{"duration":"12.5","size":"999"}}
        """
        let c = try VideoMerger.parse(Data(json.utf8), url: URL(fileURLWithPath: "/tmp/phone.mov"))
        XCTAssertEqual(c.video?.index, 1, "cover pictures are skipped")
        XCTAssertEqual(c.video?.rotation, 270)
        XCTAssertEqual(c.video?.displaySize.width, 1080)
        XCTAssertEqual(c.video?.displaySize.height, 1920)
        XCTAssertEqual(c.video?.frameRate, "30000/1001")
        XCTAssertEqual(c.mainAudio?.language, "eng")
        XCTAssertEqual(c.subtitles.map(\.codec), ["mov_text"])
        XCTAssertEqual(c.duration, 12.5)

        let dvd = """
        {"streams":[{"index":0,"codec_name":"mpeg2video","codec_type":"video","width":720,"height":480,"sample_aspect_ratio":"32:27"}],"format":{}}
        """
        let d = try VideoMerger.parse(Data(dvd.utf8), url: URL(fileURLWithPath: "/tmp/dvd.vob"))
        XCTAssertEqual(d.video?.displaySize.width, 853)
        XCTAssertTrue(d.audio.isEmpty)

        let audioOnly = """
        {"streams":[{"index":0,"codec_name":"mp3","codec_type":"audio","channels":2}],"format":{}}
        """
        XCTAssertThrowsError(try VideoMerger.parse(Data(audioOnly.utf8), url: URL(fileURLWithPath: "/tmp/song.mp4")))
    }

    func testMergePlan() {
        // Same format: joined as-is, subtitles kept when every file has the same ones.
        var plan = VideoMerger.plan([clip("a.mp4", subs: ["mov_text"]), clip("b.mkv", subs: ["subrip"])])
        XCTAssertNil(plan.reencodeReason)
        XCTAssertTrue(plan.keepsSubtitles)
        plan = VideoMerger.plan([clip("a.mp4", subs: ["subrip"]), clip("b.mp4")])
        XCTAssertNil(plan.reencodeReason)
        XCTAssertFalse(plan.keepsSubtitles)

        // Anything different means re-encoding, sized to the biggest picture.
        plan = VideoMerger.plan([clip("a.mp4", w: 1280, h: 720), clip("b.mp4")])
        XCTAssertNotNil(plan.reencodeReason)
        XCTAssertEqual(plan.width, 1920)
        XCTAssertEqual(plan.frameRate, "25/1")
        XCTAssertNotNil(VideoMerger.plan([clip("a.avi", codec: "mpeg4"), clip("b.mp4")]).reencodeReason)
        XCTAssertNotNil(VideoMerger.plan([clip("a.mp4", extradata: "CRC32:bb"), clip("b.mp4")]).reencodeReason)
        XCTAssertNotNil(VideoMerger.plan([clip("a.mp4", audio: []), clip("b.mp4")]).reencodeReason)
        XCTAssertNotNil(VideoMerger.plan([clip("a.mp4", audio: [("ac3", 6)]), clip("b.mp4")]).reencodeReason)
        var rotated = clip("phone.mov")
        rotated.video?.rotation = 90
        XCTAssertNotNil(VideoMerger.plan([rotated, clip("b.mov")]).reencodeReason)

        XCTAssertTrue(VideoMerger.plan([clip("a.mkv", audio: [("ac3", 6)]), clip("b.mkv", audio: [("dts", 6)])]).surround)
        XCTAssertFalse(VideoMerger.plan([clip("a.mkv", audio: [("ac3", 6)]), clip("b.mkv", audio: [])]).surround)
    }

    func testMergeArguments() {
        let out = URL(fileURLWithPath: "/tmp/out.mkv"), meta = URL(fileURLWithPath: "/tmp/meta.txt")
        let small = clip("small.avi", codec: "mpeg4", w: 640, h: 480, audio: [])
        let big = clip("big.mp4")
        let plan = VideoMerger.plan([small, big])
        let a = VideoMerger.reencodeArguments([small, big], plan: plan, quality: .balanced, hardwareEncoder: false, metadata: meta, output: out)
        let graph = a[a.firstIndex(of: "-filter_complex")! + 1]
        XCTAssertTrue(graph.contains("[0:0]bwdif=mode=send_frame:deint=interlaced,scale=1440:1080,setsar=1,pad=1920:1080"), graph)
        XCTAssertTrue(graph.contains("anullsrc=r=48000:cl=stereo,atrim=duration=10.000"), "silence for the file without sound")
        XCTAssertTrue(graph.contains("[1:1]aresample=48000"))
        XCTAssertTrue(graph.hasSuffix("[v0][a0][v1][a1]concat=n=2:v=1:a=1[vout][aout]"), graph)
        XCTAssertEqual(a[a.firstIndex(of: "-map_chapters")! + 1], "2")
        XCTAssertEqual(a[a.firstIndex(of: "-c:v")! + 1], "libx264")

        let remux = VideoMerger.remuxArguments(small, keepSubtitles: false, output: out)
        XCTAssertEqual(remux[remux.firstIndex(of: "-bsf:v")! + 1], "mpeg4_unpack_bframes")
        let withSubs = VideoMerger.remuxArguments(clip("a.mp4", subs: ["mov_text"]), keepSubtitles: true, output: out)
        XCTAssertEqual(withSubs[withSubs.firstIndex(of: "-c:s:0")! + 1], "srt")

        let chapters = VideoMerger.chapterMetadata([clip("Part 1; intro.mp4"), clip("b.mp4")], durations: [10, 5.5], title: "Trip")
        XCTAssertTrue(chapters.contains("title=Part 1\\; intro\n"), chapters)
        XCTAssertTrue(chapters.contains("START=10000\nEND=15500\n"), chapters)
    }
}
