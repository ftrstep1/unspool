import Foundation

public struct FFmpegTools: Sendable {
    public var ffmpeg: URL
    public var ffprobe: URL

    /// Looks for ffmpeg + ffprobe: inside the app bundle first, then next to the
    /// running executable, then Homebrew / MacPorts / system locations.
    public static func locate() -> FFmpegTools? {
        var dirs: [URL] = []
        if let env = ProcessInfo.processInfo.environment["UNSPOOL_FFMPEG_DIR"] {
            dirs.append(URL(fileURLWithPath: env))
        }
        if let res = Bundle.main.resourceURL {
            dirs.append(res.appendingPathComponent("bin"))
        }
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        dirs.append(exe)
        dirs.append(exe.appendingPathComponent("bin"))
        dirs += ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin"].map { URL(fileURLWithPath: $0) }

        let fm = FileManager.default
        for dir in dirs {
            let ffmpeg = dir.appendingPathComponent("ffmpeg")
            let ffprobe = dir.appendingPathComponent("ffprobe")
            if fm.isExecutableFile(atPath: ffmpeg.path), fm.isExecutableFile(atPath: ffprobe.path) {
                return FFmpegTools(ffmpeg: ffmpeg, ffprobe: ffprobe)
            }
        }
        return nil
    }
}

public struct ProcessFailure: LocalizedError {
    public var tool: String
    public var status: Int32
    public var log: String

    public var errorDescription: String? {
        let lines = log.split(separator: "\n").suffix(6).joined(separator: "\n")
        return "\(tool) stopped with an error (code \(status)).\n\(lines)"
    }
}

/// Thread-safe flag used to stop the writer thread.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    func stop() { lock.lock(); stopped = true; lock.unlock() }
    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
}

final class DataBox: @unchecked Sendable {
    var data = Data()
}

public enum ProcessRunner {
    public struct Result {
        public var status: Int32
        public var stdout: Data
        public var stderr: String
    }

    /// Runs a tool, optionally feeding a title stream into its standard input.
    /// - Parameters:
    ///   - inputLimit: stop feeding after this many bytes (used for probing).
    ///   - progress: called with the number of bytes fed so far.
    public static func run(
        _ executable: URL,
        _ arguments: [String],
        input: TitleStream? = nil,
        inputLimit: Int64? = nil,
        progress: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> Result {
        // Writing to a pipe whose reader has exited must not kill the app.
        signal(SIGPIPE, SIG_IGN)

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let inPipe: Pipe? = input == nil ? nil : Pipe()
        process.standardInput = inPipe ?? FileHandle.nullDevice

        let stop = StopFlag()
        let outBox = DataBox(), errBox = DataBox()
        let group = DispatchGroup()

        try process.run()
        // Drop the parent's copies of the child's pipe ends so EOF/EPIPE arrive when the child exits.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        try? inPipe?.fileHandleForReading.close()

        group.enter()
        Thread.detachNewThread {
            outBox.data = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
            group.leave()
        }
        group.enter()
        Thread.detachNewThread {
            errBox.data = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
            group.leave()
        }
        if let input, let inPipe {
            let stream = UncheckedBox(input)
            group.enter()
            Thread.detachNewThread {
                let writer = inPipe.fileHandleForWriting
                var sent: Int64 = 0
                var lastReport: Int64 = 0
                while !stop.isStopped {
                    guard let chunk = try? stream.value.nextChunk() else { break }
                    do { try writer.write(contentsOf: chunk) } catch { break }  // reader closed the pipe
                    sent += Int64(chunk.count)
                    if sent - lastReport >= 4 << 20 { progress?(sent); lastReport = sent }
                    if let inputLimit, sent >= inputLimit { break }
                }
                progress?(sent)
                try? writer.close()
                group.leave()
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Result, Error>) in
                DispatchQueue.global().async {
                    process.waitUntilExit()
                    stop.stop()
                    group.wait()
                    let err = String(decoding: errBox.data, as: UTF8.self)
                    cont.resume(returning: Result(status: process.terminationStatus, stdout: outBox.data, stderr: err))
                }
            }
        } onCancel: {
            stop.stop()
            if process.isRunning { process.terminate() }
        }
    }
}

final class UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
