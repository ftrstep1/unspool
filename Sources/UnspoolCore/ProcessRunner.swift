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
                return FFmpegTools(ffmpeg: ffmpeg, ffprobe: ffprobe).unquarantined()
            }
        }
        return nil
    }
}

extension FFmpegTools {
    /// Apps downloaded from the internet carry a quarantine flag, and macOS can refuse to run
    /// command-line tools inside them that are flagged. Clear the flag on the bundled tools; if the
    /// app's folder is read-only (e.g. run straight from Downloads), use a cleaned copy in
    /// ~/Library/Application Support/Unspool instead.
    func unquarantined() -> FFmpegTools {
        #if canImport(Darwin)
        let tools = [ffmpeg, ffprobe]
        guard tools.contains(where: { Diagnostics.quarantine($0) != nil }) else { return self }
        var cleared = true
        for t in tools where Diagnostics.quarantine(t) != nil {
            if removexattr(t.path, "com.apple.quarantine", 0) != 0 { cleared = false }
        }
        if cleared {
            Diagnostics.shared.record("Cleared the download quarantine flag on the bundled ffmpeg")
            return self
        }
        let fm = FileManager.default
        guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return self }
        let dir = support.appendingPathComponent("Unspool/bin")
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            var copies: [URL] = []
            for t in tools {
                let dest = dir.appendingPathComponent(t.lastPathComponent)
                try? fm.removeItem(at: dest)
                try fm.copyItem(at: t, to: dest)
                removexattr(dest.path, "com.apple.quarantine", 0)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dest.path)
                copies.append(dest)
            }
            Diagnostics.shared.record("Using a quarantine-free copy of ffmpeg", dir.path)
            return FFmpegTools(ffmpeg: copies[0], ffprobe: copies[1])
        } catch {
            Diagnostics.shared.record("Couldn’t make a quarantine-free copy of ffmpeg", error.localizedDescription)
            return self
        }
        #else
        return self
        #endif
    }
}

public struct ProcessFailure: LocalizedError {
    public var tool: String
    public var status: Int32
    public var log: String
    public var killedBySignal = false

    public var errorDescription: String? {
        let lines = log.split(separator: "\n").suffix(6).joined(separator: "\n")
        if killedBySignal {
            return "\(tool) was stopped by macOS (signal \(status)). If this keeps happening, use Copy Diagnostics.\n\(lines)"
        }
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
        public var killedBySignal: Bool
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
        progress: (@Sendable (Int64) -> Void)? = nil,
        onStdoutLine: (@Sendable (String) -> Void)? = nil,
        onStderrLine: (@Sendable (String) -> Void)? = nil,
        timeout: TimeInterval? = nil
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
        let fedBox = CountBox()
        let group = DispatchGroup()

        let name = executable.lastPathComponent
        let hasInput = input != nil
        let commandLine = ([executable.path] + arguments).map { $0.contains(" ") ? "'\($0)'" : $0 }.joined(separator: " ")
        Diagnostics.shared.record("Running \(name)", commandLine)
        let started = Date()
        // Exit is signalled through terminationHandler rather than waitUntilExit(), which relies on a
        // run loop and can miss the exit when called from a background thread.
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            Diagnostics.shared.record("\(name) failed to launch", error.localizedDescription)
            throw error
        }
        // Drop the parent's copies of the child's pipe ends so EOF/EPIPE arrive when the child exits.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        try? inPipe?.fileHandleForReading.close()

        group.enter()
        Thread.detachNewThread {
            outBox.data = readAll(outPipe.fileHandleForReading, onLine: onStdoutLine)
            group.leave()
        }
        group.enter()
        Thread.detachNewThread {
            errBox.data = readAll(errPipe.fileHandleForReading, onLine: onStderrLine)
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
                fedBox.value = sent
                try? writer.close()
                group.leave()
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Result, Error>) in
                DispatchQueue.global().async {
                    var timedOut = false
                    if let timeout {
                        if exited.wait(timeout: .now() + timeout) == .timedOut {
                            timedOut = true
                            stop.stop()
                            process.terminate()
                            if exited.wait(timeout: .now() + 5) == .timedOut {
                                kill(process.processIdentifier, SIGKILL)
                                _ = exited.wait(timeout: .now() + 5)
                            }
                        }
                    } else {
                        exited.wait()
                    }
                    stop.stop()
                    // Readers normally finish at once; don't hang forever if something kept a pipe open.
                    if group.wait(timeout: .now() + 10) == .timedOut {
                        Diagnostics.shared.record("\(name): output pipes still open 10 s after exit; continuing")
                    }
                    let err = String(decoding: errBox.data, as: UTF8.self)
                    let signalled = process.terminationReason == .uncaughtSignal
                    let how = timedOut ? "TIMED OUT after \(Int(timeout ?? 0)) s"
                        : signalled ? "killed by signal \(process.terminationStatus)" : "exit code \(process.terminationStatus)"
                    var body = "\(how), \(String(format: "%.1f", Date().timeIntervalSince(started))) s"
                    if hasInput { body += ", fed \(fedBox.value) bytes" }
                    if !err.isEmpty { body += "\nstderr:\n" + err }
                    Diagnostics.shared.record("\(name) finished", body)
                    if timedOut {
                        cont.resume(throwing: ProcessFailure(tool: name, status: -1, log: "didn’t finish within \(Int(timeout ?? 0)) seconds"))
                    } else {
                        cont.resume(returning: Result(status: process.terminationStatus, stdout: outBox.data, stderr: err, killedBySignal: signalled))
                    }
                }
            }
        } onCancel: {
            stop.stop()
            if process.isRunning { process.terminate() }
        }
    }
}

/// Reads a pipe to EOF. With `onLine`, also reports each complete line (\n or \r terminated) as it arrives.
func readAll(_ handle: FileHandle, onLine: (@Sendable (String) -> Void)?) -> Data {
    guard let onLine else { return (try? handle.readToEnd()) ?? Data() }
    var all = Data()
    var pending = Data()
    while true {
        let chunk = handle.availableData
        if chunk.isEmpty { break }
        all.append(chunk)
        pending.append(chunk)
        while let i = pending.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            let line = pending[pending.startIndex..<i]
            pending.removeSubrange(pending.startIndex...i)
            if !line.isEmpty { onLine(String(decoding: line, as: UTF8.self)) }
        }
    }
    if !pending.isEmpty { onLine(String(decoding: pending, as: UTF8.self)) }
    return all
}

final class CountBox: @unchecked Sendable {
    var value: Int64 = 0
}

final class UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
