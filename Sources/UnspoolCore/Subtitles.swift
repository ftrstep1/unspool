import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Speech models

public struct SpeechModel: Sendable, Hashable {
    public var fileName: String
    public var url: URL
    public var approximateBytes: Int64
    public var label: String

    /// Whisper large-v3: OpenAI's most accurate speech model, run locally by whisper.cpp.
    public static let largeV3 = SpeechModel(
        fileName: "ggml-large-v3.bin",
        url: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3.bin")!,
        approximateBytes: 3_095_033_483,
        label: "Whisper large-v3")

    /// Silero voice-activity model: skips music/silence, which stops Whisper inventing lines there.
    public static let vad = SpeechModel(
        fileName: "ggml-silero-v6.2.0.bin",
        url: URL(string: "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v6.2.0.bin")!,
        approximateBytes: 900_000,
        label: "Silero VAD")
}

public enum ModelStore {
    public static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return base.appendingPathComponent("Unspool/Models")
    }

    /// Path to a model; `UNSPOOL_WHISPER_MODEL` overrides the speech model (used by tests).
    public static func path(_ model: SpeechModel) -> URL {
        if model == .largeV3, let env = ProcessInfo.processInfo.environment["UNSPOOL_WHISPER_MODEL"] {
            return URL(fileURLWithPath: env)
        }
        return directory.appendingPathComponent(model.fileName)
    }

    public static func isInstalled(_ model: SpeechModel) -> Bool {
        let p = path(model)
        if model == .largeV3, ProcessInfo.processInfo.environment["UNSPOOL_WHISPER_MODEL"] != nil {
            return FileManager.default.fileExists(atPath: p.path)
        }
        guard let size = try? p.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
        return Int64(size) > model.approximateBytes / 2
    }

    public static var allInstalled: Bool { isInstalled(.largeV3) && isInstalled(.vad) }

    /// Downloads every missing model, reporting overall progress (0...1).
    public static func installAll(progress: @escaping @Sendable (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let missing = [SpeechModel.vad, .largeV3].filter { !isInstalled($0) }
        let total = Double(missing.reduce(0) { $0 + $1.approximateBytes })
        var done = 0.0
        for model in missing {
            let base = done
            let tmp = try await FileDownloader.download(model.url) { received in
                progress(min((base + Double(received)) / max(total, 1), 0.999))
            }
            let dest = path(model)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: tmp, to: dest)
            done += Double(model.approximateBytes)
            Diagnostics.shared.record("Downloaded \(model.label)", dest.path)
        }
        progress(1)
    }
}

/// URLSession download with byte-level progress.
final class FileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private var continuation: CheckedContinuation<URL, Error>?
    private let onProgress: @Sendable (Int64) -> Void
    private var lastError: Error?

    private init(onProgress: @escaping @Sendable (Int64) -> Void) {
        self.onProgress = onProgress
    }

    static func download(_ url: URL, progress: @escaping @Sendable (Int64) -> Void) async throws -> URL {
        let delegate = FileDownloader(onProgress: progress)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                delegate.continuation = cont
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        onProgress(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file at `location` is deleted when this method returns, so move it now.
        let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            lastError = UpdateError.http(code)
            return
        }
        let keep = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.moveItem(at: location, to: keep)
            continuation?.resume(returning: keep)
            continuation = nil
        } catch {
            lastError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(throwing: error ?? lastError ?? UpdateError.http(0))
    }
}

// MARK: - Options and results

public struct SubtitleOptions: Sendable, Codable, Equatable {
    /// nil = detect automatically. Otherwise a Whisper language code such as "it".
    public var language: String? = nil
    public var saveSRT = true
    public var embedInCopy = false
    public var alsoOriginalLanguage = false
    public init() {}
}

public struct SubtitleCue: Sendable, Hashable {
    public var start: Double
    public var end: Double
    public var text: String
    /// Average probability Whisper gave the words in this line (0...1).
    public var confidence: Double
    public var lowConfidence: Bool
    public var notTranslated: Bool
}

public struct SubtitleResult: Sendable {
    public var detectedLanguage: String
    public var languageProbability: Double?
    public var translated: Bool
    public var cues: [SubtitleCue]
    public var srtURL: URL?
    public var originalSRTURL: URL?
    public var embeddedURL: URL?
    public var elapsed: Double
    public var mediaDuration: Double

    public var flagged: [SubtitleCue] { cues.filter { $0.lowConfidence || $0.notTranslated } }

    public var confidentShare: Double {
        cues.isEmpty ? 0 : Double(cues.count - flagged.count) / Double(cues.count)
    }

    public var languageName: String {
        Locale.current.localizedString(forLanguageCode: detectedLanguage)?.capitalized ?? detectedLanguage
    }

    /// Plain-text accuracy report.
    public func report(fileName: String) -> String {
        var r: [String] = []
        r.append("Subtitles for \(fileName)")
        var lang = "Spoken language: \(languageName)"
        if let p = languageProbability { lang += String(format: " (detected with %.0f%% certainty)", p * 100) }
        r.append(lang)
        r.append(translated ? "Translated to English by Whisper large-v3." : "Transcribed in English by Whisper large-v3.")
        r.append("\(cues.count) lines · \(String(format: "%.0f", confidentShare * 100))% high confidence · \(flagged.count) to check")
        r.append(String(format: "Took %@ for %@ of video.", Self.clock(elapsed), Self.clock(mediaDuration)))
        if !flagged.isEmpty {
            r.append("")
            r.append("Lines worth a quick check:")
            for c in flagged {
                let why = c.notTranslated ? "may not be in English" : String(format: "%.0f%% sure", c.confidence * 100)
                r.append("  \(Self.timestamp(c.start))  (\(why))  \(c.text.replacingOccurrences(of: "\n", with: " "))")
            }
        }
        return r.joined(separator: "\n")
    }

    public static func timestamp(_ t: Double) -> String {
        let s = Int(t)
        return String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
    }

    static func clock(_ t: Double) -> String {
        let s = Int(t.rounded())
        return s >= 3600 ? String(format: "%dh %02dm", s / 3600, s % 3600 / 60) : String(format: "%dm %02ds", s / 60, s % 60)
    }
}

public struct TranscriptionProgress: Sendable, Equatable {
    public var fraction: Double
    /// How far into the video Whisper has got, in seconds.
    public var position: Double
    public var duration: Double
    /// The most recent line Whisper produced, for a live preview.
    public var latestLine: String
    public var language: String
    public var translating: Bool
}

public enum SubtitleStage: Sendable, Equatable {
    case preparingAudio
    case detectingLanguage(sample: Int, of: Int)
    case transcribing(TranscriptionProgress)
    case embedding
}

// MARK: - Engine

public struct WhisperTools: Sendable {
    public var whisper: URL

    public static func locate() -> WhisperTools? {
        var dirs: [URL] = []
        if let env = ProcessInfo.processInfo.environment["UNSPOOL_FFMPEG_DIR"] { dirs.append(URL(fileURLWithPath: env)) }
        if let res = Bundle.main.resourceURL { dirs.append(res.appendingPathComponent("bin")) }
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        dirs += [exe, exe.appendingPathComponent("bin"), URL(fileURLWithPath: "/opt/homebrew/bin"), URL(fileURLWithPath: "/usr/local/bin")]
        for d in dirs {
            let w = d.appendingPathComponent("whisper-cli")
            if FileManager.default.isExecutableFile(atPath: w.path) {
                if let q = Diagnostics.quarantine(w), !q.isEmpty { _ = removexattrIfPossible(w) }
                return WhisperTools(whisper: w)
            }
        }
        return nil
    }

    static func removexattrIfPossible(_ url: URL) -> Bool {
        #if canImport(Darwin)
        return removexattr(url.path, "com.apple.quarantine", 0) == 0
        #else
        return false
        #endif
    }
}

public struct SubtitleEngine {
    public var tools: FFmpegTools
    public var whisper: WhisperTools
    public var options: SubtitleOptions

    public init(tools: FFmpegTools, whisper: WhisperTools, options: SubtitleOptions) {
        self.tools = tools
        self.whisper = whisper
        self.options = options
    }

    /// Lines with an average word probability below this are flagged for checking.
    static let lowConfidence = 0.55

    var threads: Int { max(4, min(ProcessInfo.processInfo.activeProcessorCount, 12)) }

    /// UNSPOOL_WHISPER_CPU=1 turns the GPU off (virtual Macs, such as CI runners, have a very slow one).
    var gpuArgs: [String] { ProcessInfo.processInfo.environment["UNSPOOL_WHISPER_CPU"] == "1" ? ["-ng"] : [] }

    public func run(_ input: URL, outputFolder: URL, stage: @escaping @Sendable (SubtitleStage) -> Void) async throws -> SubtitleResult {
        let started = Date()
        let info = try await MediaProbe.probe(input, tools: tools)
        guard !info.audio.isEmpty else { throw ProcessFailure(tool: "Unspool", status: 0, log: "\(input.lastPathComponent) has no sound to transcribe") }

        let work = FileManager.default.temporaryDirectory.appendingPathComponent("Unspool-subs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        // 1. Audio: 16 kHz mono WAV, what Whisper expects.
        stage(.preparingAudio)
        let wav = work.appendingPathComponent("audio.wav")
        let audioIndex = info.audio.first!.index
        try await ffmpeg(["-i", input.path, "-map", "0:\(audioIndex)", "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", wav.path])

        // 2. Language: sample three 30-second stretches across the film (the start is often just music).
        var language = options.language
        var probability: Double?
        if language == nil {
            let detected = try await detectLanguage(wav, duration: info.duration, work: work) { i, n in
                stage(.detectingLanguage(sample: i, of: n))
            }
            language = detected.0
            probability = detected.1
        }
        let lang = language ?? "en"
        let translate = lang != "en"

        // 3. Transcribe (English) or translate straight to English (everything else).
        let base = input.deletingPathExtension().lastPathComponent
        let twoPasses = options.alsoOriginalLanguage && translate
        let englishCues = try await transcribe(wav, language: lang, translate: translate, work: work, name: "en",
                                               duration: info.duration) { p in
            var p = p
            if twoPasses { p.fraction /= 2 }
            stage(.transcribing(p))
        }
        var result = SubtitleResult(detectedLanguage: lang, languageProbability: probability, translated: translate,
                                    cues: englishCues, srtURL: nil, originalSRTURL: nil, embeddedURL: nil,
                                    elapsed: 0, mediaDuration: info.duration)

        if options.saveSRT || !options.embedInCopy {
            let srt = uniqueURL(outputFolder.appendingPathComponent("\(base).en.srt"))
            try SRTWriter.srt(englishCues).write(to: srt, atomically: true, encoding: .utf8)
            result.srtURL = srt
        }
        if options.alsoOriginalLanguage && translate {
            let original = try await transcribe(wav, language: lang, translate: false, work: work, name: lang,
                                                duration: info.duration) { p in
                var p = p
                p.fraction = 0.5 + p.fraction / 2
                stage(.transcribing(p))
            }
            let srt = uniqueURL(outputFolder.appendingPathComponent("\(base).\(lang).srt"))
            try SRTWriter.srt(original).write(to: srt, atomically: true, encoding: .utf8)
            result.originalSRTURL = srt
        }

        // 4. Optionally a copy of the video with the English track added.
        if options.embedInCopy {
            stage(.embedding)
            let srt = result.srtURL ?? work.appendingPathComponent("en.srt")
            if result.srtURL == nil { try SRTWriter.srt(englishCues).write(to: srt, atomically: true, encoding: .utf8) }
            result.embeddedURL = try await embed(srt, into: info, outputFolder: outputFolder)
        }
        result.elapsed = Date().timeIntervalSince(started)
        Diagnostics.shared.record("Subtitles done for \(input.lastPathComponent)", result.report(fileName: input.lastPathComponent))
        return result
    }

    // MARK: Steps

    func ffmpeg(_ args: [String], timeout: TimeInterval? = nil) async throws {
        let r = try await ProcessRunner.run(tools.ffmpeg, ["-nostdin", "-hide_banner", "-nostats", "-loglevel", "error", "-y"] + args,
                                            timeout: timeout)
        try Task.checkCancellation()
        guard r.status == 0 else { throw ProcessFailure(tool: "ffmpeg", status: r.status, log: r.stderr, killedBySignal: r.killedBySignal) }
    }

    func detectLanguage(_ wav: URL, duration: Double, work: URL,
                        sample: @escaping @Sendable (Int, Int) -> Void) async throws -> (String, Double?) {
        let starts: [Double] = duration > 120 ? [0.2, 0.5, 0.8].map { duration * $0 } : [0]
        var scores: [String: Double] = [:]
        var counted = 0
        for (i, start) in starts.enumerated() {
            sample(i + 1, starts.count)
            let clip = work.appendingPathComponent("lang\(i).wav")
            do {
                // Each sample normally takes a few seconds; a stuck one is skipped rather than blocking everything.
                try await ffmpeg(["-ss", String(format: "%.1f", start), "-t", "30", "-i", wav.path, "-c", "copy", clip.path],
                                 timeout: 60)
                let r = try await ProcessRunner.run(whisper.whisper, ["-m", ModelStore.path(.largeV3).path, "-f", clip.path,
                                                                      "-dl", "-t", "\(threads)"] + gpuArgs, timeout: 180)
                if let found = Self.parseDetectedLanguage(r.stderr + String(decoding: r.stdout, as: UTF8.self)) {
                    scores[found.0, default: 0] += found.1
                    counted += 1
                }
            } catch {
                try Task.checkCancellation()
                Diagnostics.shared.record("Language sample \(i + 1) skipped", String(describing: error))
            }
            try Task.checkCancellation()
        }
        guard let best = scores.max(by: { $0.value < $1.value }) else { return ("en", nil) }
        return (best.key, best.value / Double(max(counted, 1)))
    }

    /// Parses whisper-cli's live output line "[00:01:02.000 --> 00:01:05.500]  text".
    static func parseSegmentLine(_ line: String) -> (end: Double, text: String)? {
        guard line.hasPrefix("["), let arrow = line.range(of: " --> "), let close = line.range(of: "]") else { return nil }
        let endStamp = line[arrow.upperBound..<close.lowerBound]
        let parts = endStamp.split(separator: ":")
        guard parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let sec = Double(parts[2]) else { return nil }
        let text = line[close.upperBound...].trimmingCharacters(in: .whitespaces)
        return (h * 3600 + m * 60 + sec, text)
    }

    static func parseDetectedLanguage(_ log: String) -> (String, Double)? {
        guard let re = try? NSRegularExpression(pattern: #"auto-detected language: ([a-z]{2,3}) \(p = ([0-9.]+)\)"#),
              let m = re.firstMatch(in: log, range: NSRange(log.startIndex..., in: log)),
              let r1 = Range(m.range(at: 1), in: log), let r2 = Range(m.range(at: 2), in: log),
              let p = Double(log[r2]) else { return nil }
        return (String(log[r1]), p)
    }

    func transcribe(_ wav: URL, language: String, translate: Bool, work: URL, name: String, duration: Double,
                    progress: @escaping @Sendable (TranscriptionProgress) -> Void) async throws -> [SubtitleCue] {
        let outBase = work.appendingPathComponent("whisper-\(name)")
        var args = ["-m", ModelStore.path(.largeV3).path, "-f", wav.path, "-l", language,
                    "-t", "\(threads)", "-bs", "5", "-bo", "5", "-ojf", "-of", outBase.path, "-pp", "-np"] + gpuArgs
        if translate { args.append("-tr") }
        if ModelStore.isInstalled(.vad) { args += ["--vad", "-vm", ModelStore.path(.vad).path] }
        let state = ProgressState(TranscriptionProgress(fraction: 0, position: 0, duration: duration, latestLine: "",
                                                        language: language, translating: translate))
        let r = try await ProcessRunner.run(whisper.whisper, args, onStdoutLine: { line in
            // Live segments: how far into the video we are, plus the newest line.
            guard let seg = Self.parseSegmentLine(line) else { return }
            progress(state.update { p in
                p.position = max(p.position, seg.end)
                if !seg.text.isEmpty, !seg.text.hasPrefix("[") { p.latestLine = seg.text }
                if duration > 0 { p.fraction = max(p.fraction, min(p.position / duration, 0.999)) }
            })
        }, onStderrLine: { line in
            if let range = line.range(of: "progress = ") {
                let n = line[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " %"))
                if let v = Double(n) {
                    progress(state.update { p in p.fraction = max(p.fraction, min(v / 100, 0.999)) })
                }
            }
        })
        try Task.checkCancellation()
        guard r.status == 0 else { throw ProcessFailure(tool: "whisper", status: r.status, log: r.stderr, killedBySignal: r.killedBySignal) }
        let json = try Data(contentsOf: outBase.appendingPathExtension("json"))
        let segments = WhisperJSON.parse(json)
        progress(state.update { p in p.fraction = 1; p.position = duration })
        return SRTWriter.cues(from: segments, expectEnglish: translate || language == "en", sourceLanguage: language)
    }

    func embed(_ srt: URL, into info: MediaInfo, outputFolder: URL) async throws -> URL {
        let ext = info.url.pathExtension.lowercased()
        let mp4Family = ["mp4", "m4v", "mov"].contains(ext)
        let outExt = mp4Family ? "mp4" : "mkv"
        let out = uniqueURL(outputFolder.appendingPathComponent("\(info.url.deletingPathExtension().lastPathComponent) (English subtitles).\(outExt)"))
        let existingSubs = info.subtitles.count
        var a = ["-fflags", "+genpts", "-i", info.url.path, "-i", srt.path, "-map", "0", "-map", "-0:d?", "-map", "1:0", "-c", "copy"]
        if mp4Family {
            // Keep only subtitle tracks MP4 can hold.
            a += ["-c:s", "mov_text"]
        } else {
            for (i, s) in info.subtitles.enumerated() where s.codec == "mov_text" { a += ["-c:s:\(i)", "srt"] }
            a += ["-c:s:\(existingSubs)", "srt"]
            if info.video?.codec == "mpeg4" { a += ["-bsf:v", "mpeg4_unpack_bframes"] }
        }
        a += ["-metadata:s:s:\(existingSubs)", "language=eng", "-metadata:s:s:\(existingSubs)", "title=English (Unspool)",
              "-max_muxing_queue_size", "4096", out.path]
        try await ffmpeg(a)
        return out
    }

    func uniqueURL(_ url: URL) -> URL {
        var candidate = url
        var n = 2
        let stem = url.deletingPathExtension().lastPathComponent
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = url.deletingLastPathComponent().appendingPathComponent("\(stem) (\(n)).\(url.pathExtension)")
            n += 1
        }
        return candidate
    }
}

/// Thread-safe holder for the latest progress (stdout and stderr are read on different threads).
final class ProgressState: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TranscriptionProgress
    init(_ v: TranscriptionProgress) { value = v }
    func update(_ change: (inout TranscriptionProgress) -> Void) -> TranscriptionProgress {
        lock.lock(); defer { lock.unlock() }
        change(&value)
        return value
    }
}

// MARK: - Whisper output → subtitle cues

struct WhisperSegment {
    var start: Double
    var end: Double
    var text: String
    var tokenProbabilities: [Double]
}

enum WhisperJSON {
    static func parse(_ data: Data) -> [WhisperSegment] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["transcription"] as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let offsets = item["offsets"] as? [String: Any],
                  let from = (offsets["from"] as? NSNumber)?.doubleValue,
                  let to = (offsets["to"] as? NSNumber)?.doubleValue,
                  let text = item["text"] as? String else { return nil }
            let tokens = item["tokens"] as? [[String: Any]] ?? []
            let probs = tokens.compactMap { t -> Double? in
                guard let s = t["text"] as? String, !s.hasPrefix("[_"), !s.hasPrefix("<|") else { return nil }
                return (t["p"] as? NSNumber)?.doubleValue
            }
            return WhisperSegment(start: from / 1000, end: to / 1000, text: text, tokenProbabilities: probs)
        }
    }
}

public enum SRTWriter {
    static let maxLine = 42
    static let maxCueChars = 84
    static let maxCueSeconds = 6.5

    static func cues(from segments: [WhisperSegment], expectEnglish: Bool, sourceLanguage: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        for seg in segments {
            var text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // Whisper's markers for non-speech.
            if text.isEmpty || text.hasPrefix("[BLANK_AUDIO]") || text == "[Music]" || text == "(music)" { continue }
            text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            let probs = seg.tokenProbabilities
            let confidence = probs.isEmpty ? 1 : probs.reduce(0, +) / Double(probs.count)
            let notEnglish = expectEnglish && sourceLanguage != "en" && !looksEnglish(text)
            for piece in split(text, start: seg.start, end: seg.end) {
                cues.append(SubtitleCue(start: piece.start, end: piece.end, text: wrap(piece.text),
                                        confidence: confidence, lowConfidence: confidence < SubtitleEngine.lowConfidence,
                                        notTranslated: notEnglish))
            }
        }
        // No overlaps, and every cue on screen at least ~1 s when there's room.
        for i in cues.indices {
            if i + 1 < cues.count, cues[i].end > cues[i + 1].start { cues[i].end = cues[i + 1].start }
            if cues[i].end - cues[i].start < 1.0 {
                let limit = i + 1 < cues.count ? cues[i + 1].start : cues[i].start + 1.0
                cues[i].end = min(cues[i].start + 1.0, limit)
            }
        }
        return cues.filter { $0.end > $0.start }
    }

    /// Splits long segments into readable cues at sentence/comma/word boundaries, sharing time by length.
    static func split(_ text: String, start: Double, end: Double) -> [(text: String, start: Double, end: Double)] {
        let duration = max(end - start, 0.1)
        guard text.count > maxCueChars || duration > maxCueSeconds * 1.5 else { return [(text, start, end)] }
        let pieceCount = max(Int(ceil(Double(text.count) / Double(maxCueChars))), Int(ceil(duration / maxCueSeconds)))
        let words = text.split(separator: " ").map(String.init)
        guard pieceCount > 1, words.count > 1 else { return [(text, start, end)] }
        let target = Double(text.count) / Double(pieceCount)
        var pieces: [String] = []
        var current = ""
        for (i, w) in words.enumerated() {
            current = current.isEmpty ? w : current + " " + w
            let remainingWords = words.count - i - 1
            let atBreak = w.hasSuffix(".") || w.hasSuffix("?") || w.hasSuffix("!") || w.hasSuffix(",")
            if remainingWords > 0, pieces.count < pieceCount - 1,
               Double(current.count) >= target || (atBreak && Double(current.count) >= target * 0.6) {
                pieces.append(current)
                current = ""
            }
        }
        if !current.isEmpty { pieces.append(current) }
        let total = Double(pieces.reduce(0) { $0 + $1.count })
        var t = start
        return pieces.map { p in
            let d = duration * Double(p.count) / total
            defer { t += d }
            return (p, t, t + d)
        }
    }

    /// At most two lines of ~42 characters, broken near the middle.
    static func wrap(_ text: String) -> String {
        guard text.count > maxLine else { return text }
        let words = text.split(separator: " ").map(String.init)
        var bestSplit = 1
        var bestScore = Int.max
        for i in 1..<words.count {
            let a = words[..<i].joined(separator: " ").count
            let b = words[i...].joined(separator: " ").count
            let score = abs(a - b) + (max(a, b) > maxLine ? 1000 : 0)
            if score < bestScore { bestScore = score; bestSplit = i }
        }
        guard words.count > 1 else { return text }
        return words[..<bestSplit].joined(separator: " ") + "\n" + words[bestSplit...].joined(separator: " ")
    }

    /// Common English words that rarely appear in other languages' sentences
    /// (no "a", "i", "no", "me", "in", "so"… which are words in Italian, Spanish or French too).
    static let englishWords: Set<String> = ["the", "and", "you", "to", "is", "it", "of", "that", "what", "we", "this",
        "for", "my", "your", "yes", "be", "are", "was", "she", "they", "have", "not", "don't", "i'm", "it's", "with",
        "all", "but", "can", "just", "here", "there", "know", "go", "oh", "well", "now", "he's", "that's", "will",
        "would", "been", "were", "his", "her", "him", "our", "their", "them", "from", "about", "if", "do", "why", "how"]

    /// Rough check that a translated line really came out in English.
    static func looksEnglish(_ text: String) -> Bool {
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard !letters.isEmpty else { return true }
        let latin = letters.filter { $0.value < 0x250 }.count
        if Double(latin) / Double(letters.count) < 0.8 { return false }   // Japanese, Cyrillic, ... left untranslated
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" }).map(String.init)
        if words.count < 4 { return true }   // too short to judge
        let hits = words.filter { englishWords.contains($0) }.count
        return Double(hits) / Double(words.count) >= 0.15
    }

    public static func srt(_ cues: [SubtitleCue]) -> String {
        func ts(_ t: Double) -> String {
            let ms = Int((t * 1000).rounded())
            return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
        }
        var out = ""
        for (i, c) in cues.enumerated() {
            out += "\(i + 1)\n\(ts(c.start)) --> \(ts(c.end))\n\(c.text)\n\n"
        }
        return out
    }
}
