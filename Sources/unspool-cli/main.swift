import Foundation
import UnspoolCore

// Command-line twin of the app, handy for scripting and for testing.
//
//   unspool-cli /path/to/VIDEO_TS                    list titles
//   unspool-cli /path/to/VIDEO_TS --main out.mkv     convert the main title
//   unspool-cli /path/to/VIDEO_TS --title 3 out.mp4 [--hevc] [--hw] [--quality high|balanced|small]

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    if CommandLine.arguments.contains("--diagnostics") {
        print(Diagnostics.report(disc: nil, tools: FFmpegTools.locate(), outputFolder: nil))
    }
    exit(1)
}

var args = Array(CommandLine.arguments.dropFirst())

// unspool-cli --update-test : check the latest release, download it and unpack it (no install).
if args.first == "--update-test" {
    do {
        guard let info = try await Updater.check(token: nil, currentBuild: -1) else { fail("no release found") }
        print("Latest: Unspool \(info.version) build \(info.build), \(info.assetName), \(info.size) bytes")
        let zip = try await Updater.download(info, token: nil)
        let app = try Updater.extract(zip)
        let bundle = Bundle(url: app)
        print("Unpacked \(app.path) (\(bundle?.bundleIdentifier ?? "?"), build \(bundle?.infoDictionary?["CFBundleVersion"] ?? "?"))")
        exit(0)
    } catch {
        fail("update test failed: \(error.localizedDescription)")
    }
}
// unspool-cli --subtitles <video> [--lang it] [--embed] [--original] [--out folder]
if args.first == "--subtitles" {
    args.removeFirst()
    guard let file = args.first else { fail("usage: unspool-cli --subtitles <video> [--lang xx] [--embed] [--original] [--out folder]") }
    var subOptions = SubtitleOptions()
    var outFolder = URL(fileURLWithPath: file).deletingLastPathComponent()
    var j = 1
    while j < args.count {
        switch args[j] {
        case "--lang": j += 1; subOptions.language = args[j]
        case "--embed": subOptions.embedInCopy = true
        case "--original": subOptions.alsoOriginalLanguage = true
        case "--out": j += 1; outFolder = URL(fileURLWithPath: args[j])
        default: fail("unknown option \(args[j])")
        }
        j += 1
    }
    guard let tools = FFmpegTools.locate() else { fail("ffmpeg not found") }
    guard let whisper = WhisperTools.locate() else { fail("whisper-cli not found") }
    guard ModelStore.isInstalled(.largeV3) else { fail("speech model missing; run unspool-cli --download-models") }
    let engine = SubtitleEngine(tools: tools, whisper: whisper, options: subOptions)
    do {
        let result = try await engine.run(URL(fileURLWithPath: file), outputFolder: outFolder) { stage in
            switch stage {
            case .preparingAudio: print("Preparing audio…")
            case .detectingLanguage: print("Detecting language…")
            case .transcribing(let f, let lang, let tr): print(String(format: "\r%@ %@ %5.1f%%", tr ? "Translating" : "Transcribing", lang, f * 100), terminator: ""); fflush(stdout)
            case .embedding: print("\nAdding subtitles to a copy of the video…")
            }
        }
        print("")
        print(result.report(fileName: URL(fileURLWithPath: file).lastPathComponent))
        if let u = result.srtURL { print("SRT: \(u.path)") }
        if let u = result.originalSRTURL { print("Original-language SRT: \(u.path)") }
        if let u = result.embeddedURL { print("Video: \(u.path)") }
        exit(0)
    } catch {
        fail("subtitles failed: \(error.localizedDescription)")
    }
}

if args.first == "--download-models" {
    do {
        try await ModelStore.installAll { p in print(String(format: "\r%5.1f%%", p * 100), terminator: ""); fflush(stdout) }
        print("\nModels in \(ModelStore.directory.path)")
        exit(0)
    } catch { fail("download failed: \(error.localizedDescription)") }
}

// unspool-cli <video file> <output.mkv|output.mp4> : convert an ordinary video file
if let first = args.first, MediaFiles.isVideoFile(URL(fileURLWithPath: first)), args.count >= 2, !args[1].hasPrefix("-") {
    guard let tools = FFmpegTools.locate() else { fail("ffmpeg not found") }
    let out = URL(fileURLWithPath: args[1])
    var o = ConversionOptions()
    if out.pathExtension.lowercased() == "mp4" { o.format = args.contains("--hevc") ? .mp4HEVC : .mp4H264 }
    do {
        let info = try await MediaProbe.probe(URL(fileURLWithPath: first), tools: tools)
        print("\(info.url.lastPathComponent): \(info.formattedDuration) · \(info.summary)")
        try await MediaConverter(tools: tools, options: o).convert(info, to: out) { f in
            print(String(format: "\r%5.1f%%", f * 100), terminator: ""); fflush(stdout)
        }
        print("\nDone → \(out.path)")
        exit(0)
    } catch { fail("\nconversion failed: \(error.localizedDescription)") }
}

guard let path = args.first, !path.hasPrefix("-") else {
    fail("usage: unspool-cli <VIDEO_TS folder> [--main | --title N] [output.mkv|output.mp4] [--hevc] [--hw] [--no-subs] [--quality high|balanced|small] [--deinterlace auto|always|off] [--diagnostics]")
}
args.removeFirst()

let disc: DVDDisc
do { disc = try DVDScanner.scan(URL(fileURLWithPath: path)) } catch { fail(error.localizedDescription) }

for w in disc.warnings { print("warning: \(w)") }

func describe(_ t: DVDTitle) -> String {
    let chapters = max(t.chapterStarts.count, 1)
    var parts = ["Title \(t.number)", t.formattedDuration, "\(chapters) chapter\(chapters == 1 ? "" : "s")"]
    if let a = t.aspect { parts.append(a.rawValue) }
    if !t.audioTracks.isEmpty { parts.append("audio: " + t.audioTracks.map(\.displayName).joined(separator: ", ")) }
    if !t.subtitleTracks.isEmpty { parts.append("subs: " + t.subtitleTracks.map(\.displayName).joined(separator: ", ")) }
    if t.isFallback { parts.append("(no index)") }
    if t.number == disc.mainTitle?.number { parts.append("← main") }
    return parts.joined(separator: " · ")
}

var printDiagnostics = false
var titleNumber: Int?
var output: String?
var options = ConversionOptions()
var i = 0
while i < args.count {
    let a = args[i]
    switch a {
    case "--main": titleNumber = disc.mainTitle?.number
    case "--title":
        i += 1
        guard i < args.count, let n = Int(args[i]) else { fail("--title needs a number") }
        titleNumber = n
    case "--diagnostics": printDiagnostics = true
    case "--hevc": options.format = .mp4HEVC
    case "--hw": options.hardwareEncoder = true
    case "--no-subs": options.includeSubtitles = false
    case "--quality":
        i += 1
        guard i < args.count, let q = Quality(rawValue: args[i]) else { fail("--quality is high, balanced or small") }
        options.quality = q
    case "--deinterlace":
        i += 1
        guard i < args.count, let d = Deinterlace(rawValue: args[i]) else { fail("--deinterlace is auto, always or off") }
        options.deinterlace = d
    default:
        if a.hasPrefix("-") { fail("unknown option \(a)") }
        output = a
    }
    i += 1
}

guard let titleNumber else {
    print("\(disc.name)")
    for t in disc.titles { print("  " + describe(t)) }
    exit(0)
}
guard let title = disc.titles.first(where: { $0.number == titleNumber }) else { fail("no title \(titleNumber)") }
let outURL = URL(fileURLWithPath: output ?? "\(disc.name) - Title \(titleNumber).mkv")
if outURL.pathExtension.lowercased() == "mp4", options.format == .mkvCopy { options.format = .mp4H264 }
if outURL.pathExtension.lowercased() == "mkv" { options.format = .mkvCopy }

guard let tools = FFmpegTools.locate() else { fail("ffmpeg and ffprobe weren’t found. Install them or set UNSPOOL_FFMPEG_DIR.") }

print(describe(title))
let converter = Converter(tools: tools, options: options)
let started = Date()
do {
    try await converter.convert(title: title, disc: disc, to: outURL) { stage in
        switch stage {
        case .analyzing: print("Analyzing…")
        case .converting(let f): print(String(format: "\r%5.1f%%", f * 100), terminator: ""); fflush(stdout)
        }
    }
    print(String(format: "\nDone in %.0fs → %@", Date().timeIntervalSince(started), outURL.path))
    if printDiagnostics {
        print(Diagnostics.report(disc: disc, tools: tools, outputFolder: outURL.deletingLastPathComponent()))
    }
} catch {
    fail("\n" + error.localizedDescription)
}
