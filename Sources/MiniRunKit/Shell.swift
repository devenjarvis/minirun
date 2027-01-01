import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public struct ShellResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    /// Stopped for running too long, or (see `stalled`) for going quiet too long.
    public let timedOut: Bool
    /// Stopped because it wrote no output for the stall timeout. `timedOut` is set too.
    public let stalled: Bool
    public let duration: TimeInterval

    public init(exitCode: Int32, stdout: String, stderr: String = "", timedOut: Bool = false, stalled: Bool = false, duration: TimeInterval = 0) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut || stalled
        self.stalled = stalled
        self.duration = duration
    }

    public var succeeded: Bool { exitCode == 0 && !timedOut }

    /// Combined output, trimmed to the last `limit` characters.
    public func tail(_ limit: Int = 4000) -> String {
        let combined = [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
        return Shell.tail(combined, limit: limit)
    }
}

public enum Shell {
    /// Runs a program and waits for it. Output is captured in memory and, if `logURL` is set,
    /// also appended to that file as it arrives. Cancelling the calling task stops the program.
    /// With `stallTimeout`, the program is also stopped once it has written nothing for that long:
    /// a hung xcodebuild otherwise holds its simulator until the overall `timeout`.
    public static func run(
        _ executable: String,
        _ arguments: [String],
        cwd: String? = nil,
        environment: [String: String]? = nil,
        timeout: TimeInterval = 120,
        stallTimeout: TimeInterval? = nil,
        logURL: URL? = nil,
        stdin: Data? = nil
    ) async throws -> ShellResult {
        let process = Process()
        if executable.hasPrefix("/") {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [executable] + arguments
        }
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        var inherited = ProcessInfo.processInfo.environment
        if let environment { inherited.merge(environment) { _, new in new } }
        // `minirun ci testflight`'s secrets stop here: it runs the project's own build scripts.
        if environment != nil || inherited.keys.contains(where: TestFlightSecrets.isSecret) {
            process.environment = inherited.filter { !TestFlightSecrets.isSecret($0.key) }
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        if let stdin {
            let stdinPipe = Pipe()
            process.standardInput = stdinPipe
            stdinPipe.fileHandleForWriting.write(stdin)
            try? stdinPipe.fileHandleForWriting.close()
        } else {
            process.standardInput = FileHandle.nullDevice
        }

        let collector = OutputCollector(logURL: logURL)
        let sources = [(stdoutPipe.fileHandleForReading, false), (stderrPipe.fileHandleForReading, true)].map { reading, isError in
            // Only this end: the program's writes still block as it expects.
            let descriptor = reading.fileDescriptor
            _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
            let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .global())
            source.setEventHandler { if collector.drain(descriptor, isError: isError) { source.cancel() } }
            // Keeps the pipe open until the source has let go of it.
            source.setCancelHandler { withExtendedLifetime(reading) {} }
            source.resume()
            return source
        }
        defer { sources.forEach { $0.cancel() } }

        let started = Date()
        let exit = ExitBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                process.terminationHandler = { finished in
                    ChildProcessLedger.shared.remove(finished.processIdentifier)
                    exit.set(finished.terminationStatus)
                    continuation.resume()
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                    return
                }
                // Only long-running work is worth recording (builds, tests, commands); the quick
                // simctl calls behind taps and screenshots would just rewrite the file.
                if timeout > 120 {
                    ChildProcessLedger.shared.add(process.processIdentifier, names: ChildProcessLedger.names(executable: executable, arguments: arguments))
                }
                // Cancelled before the program started: onCancel found nothing to stop.
                if Task.isCancelled { stop(process) }
                // Watchdog: terminate, then kill, if the deadline passes.
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    guard process.isRunning else { return }
                    exit.markTimedOut()
                    stop(process)
                }
                if let stallTimeout, stallTimeout > 0 {
                    watchForStall(process, collector: collector, exit: exit, after: stallTimeout)
                }
            }
        } onCancel: {
            stop(process)
        }

        // The program has exited, so all it wrote is in the pipes by now: read it here instead of
        // trusting that the sources have got to it. Not until the end of the pipe, which a child the
        // command left running (or a daemon it spawned) can hold open indefinitely.
        collector.drain(stdoutPipe.fileHandleForReading.fileDescriptor, isError: false)
        collector.drain(stderrPipe.fileHandleForReading.fileDescriptor, isError: true)
        collector.close()

        let (out, err) = collector.snapshot()
        return ShellResult(
            exitCode: exit.code,
            stdout: out,
            stderr: err,
            timedOut: exit.timedOut,
            stalled: exit.stalled,
            duration: Date().timeIntervalSince(started)
        )
    }

    /// Checks every few seconds whether `process` has gone `seconds` without output, and stops it
    /// if so. Ends when the process does.
    private static func watchForStall(_ process: Process, collector: OutputCollector, exit: ExitBox, after seconds: TimeInterval) {
        let interval = min(10, max(1, seconds / 6))
        DispatchQueue.global().asyncAfter(deadline: .now() + interval) {
            guard process.isRunning else { return }
            if Date().timeIntervalSince(collector.lastOutputAt) >= seconds {
                exit.markStalled()
                stop(process)
            } else {
                watchForStall(process, collector: collector, exit: exit, after: seconds)
            }
        }
    }

    /// Terminates a running program and its direct children (e.g. the command a shell is
    /// running), then kills it if it's still there 5 seconds later. Returns at once; the work
    /// happens on another thread.
    public static func stop(_ process: Process) {
        DispatchQueue.global().async {
            guard process.isRunning else { return }
            let pid = process.processIdentifier
            // Pause the program while its children go: a shell would otherwise run its next
            // command, and once it exits its children belong to launchd where -P can't find them.
            kill(pid, SIGSTOP)
            let pkill = Process()
            pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            pkill.arguments = ["-TERM", "-P", String(pid)]
            if (try? pkill.run()) != nil { pkill.waitUntilExit() }
            process.terminate()
            kill(pid, SIGCONT)
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                if process.isRunning { kill(pid, SIGKILL) }
            }
        }
    }

    /// Convenience: run and throw a readable error unless it succeeds.
    @discardableResult
    public static func check(
        _ executable: String,
        _ arguments: [String],
        cwd: String? = nil,
        timeout: TimeInterval = 120,
        what: String? = nil
    ) async throws -> ShellResult {
        let result = try await run(executable, arguments, cwd: cwd, timeout: timeout)
        guard result.succeeded else {
            let label = what ?? ([executable] + arguments).joined(separator: " ")
            let reason = result.timedOut ? "timed out after \(Int(timeout))s" : "exited with code \(result.exitCode)"
            throw ToolError("\(label) \(reason):\n\(result.tail(3000))")
        }
        return result
    }

    public static func tail(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return "…" + String(text.suffix(limit))
    }
}

final class ExitBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _code: Int32 = -1
    private var _timedOut = false
    private var _stalled = false
    func set(_ code: Int32) { lock.lock(); _code = code; lock.unlock() }
    func markTimedOut() { lock.lock(); _timedOut = true; lock.unlock() }
    func markStalled() { lock.lock(); _stalled = true; lock.unlock() }
    var code: Int32 { lock.lock(); defer { lock.unlock() }; return _code }
    var timedOut: Bool { lock.lock(); defer { lock.unlock() }; return _timedOut }
    var stalled: Bool { lock.lock(); defer { lock.unlock() }; return _stalled }
}

/// Thread-safe accumulator for process output.
final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stdout = Data()
    private var stderr = Data()
    private let logHandle: FileHandle?
    private var _lastOutputAt = Date()

    init(logURL: URL?) {
        if let logURL {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
            logHandle = try? FileHandle(forWritingTo: logURL)
            _ = try? logHandle?.seekToEnd()
        } else {
            logHandle = nil
        }
    }

    func append(_ data: Data, isError: Bool) {
        lock.lock()
        defer { lock.unlock() }
        keep(data, isError: isError)
    }

    /// Call with the lock held.
    private func keep(_ data: Data, isError: Bool) {
        if isError { stderr.append(data) } else { stdout.append(data) }
        _lastOutputAt = Date()
        // Keep memory bounded for very chatty builds; the log file keeps everything.
        let cap = 8 * 1024 * 1024
        if stdout.count > cap { stdout = stdout.suffix(cap / 2) }
        if stderr.count > cap { stderr = stderr.suffix(cap / 2) }
        // The throwing write: the old `write(_:)` raises an Objective-C exception when the disk
        // is full, which nothing can catch and which takes all of minirun serve down.
        try? logHandle?.write(contentsOf: data)
    }

    /// Reads what's in a non-blocking pipe now. Returns whether that was its end. Reading and
    /// keeping happen under one lock, so nobody finds the pipe empty while another thread still
    /// holds what was in it.
    @discardableResult
    func drain(_ descriptor: Int32, isError: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        // Not forever: something may be writing faster than this reads.
        for _ in 0..<1024 {
            let count = read(descriptor, &buffer, buffer.count)
            if count > 0 {
                keep(Data(buffer[0..<count]), isError: isError)
            } else if count == 0 {
                return true
            } else if errno != EINTR {
                return false
            }
        }
        return false
    }

    /// When the program last wrote anything (or started, if it hasn't yet).
    var lastOutputAt: Date {
        lock.lock()
        defer { lock.unlock() }
        return _lastOutputAt
    }

    func snapshot() -> (String, String) {
        lock.lock()
        defer { lock.unlock() }
        return (String(decoding: stdout, as: UTF8.self), String(decoding: stderr, as: UTF8.self))
    }

    func close() {
        try? logHandle?.close()
    }
}

/// A program left running in the background until it's told to stop, like
/// `simctl io recordVideo`. It's listed in `ChildProcessLedger`, so a restart of minirun stops it.
public final class BackgroundProcess: @unchecked Sendable {
    private let process: Process
    private let collector = OutputCollector(logURL: nil)
    private let lock = NSLock()
    private var code: Int32?
    private var waiters: [Once] = []

    private init(_ process: Process) {
        self.process = process
    }

    public static func start(_ executable: String, _ arguments: [String], currentDirectory: URL? = nil) throws -> BackgroundProcess {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        process.standardInput = FileHandle.nullDevice
        let background = BackgroundProcess(process)
        let collector = background.collector
        let stdoutPipe = Pipe(), stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { collector.append(data, isError: false) }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { collector.append(data, isError: true) }
        }
        process.terminationHandler = { finished in
            ChildProcessLedger.shared.remove(finished.processIdentifier)
            background.finished(finished.terminationStatus)
        }
        try process.run()
        ChildProcessLedger.shared.add(process.processIdentifier, names: ChildProcessLedger.names(executable: executable, arguments: arguments))
        return background
    }

    private func finished(_ status: Int32) {
        lock.lock()
        code = status
        let waiting = waiters
        waiters = []
        lock.unlock()
        for waiter in waiting { waiter.fire() }
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return code == nil
    }

    /// The exit code, once it has exited.
    public var exitCode: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return code
    }

    /// What it has written so far, stdout then stderr.
    public var output: String {
        let (out, err) = collector.snapshot()
        return [out, err].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// Sends SIGINT, which tells a recorder to finish its file and exit.
    public func interrupt() { send(SIGINT) }

    /// Kills it outright.
    public func forceKill() { send(SIGKILL) }

    private func send(_ signal: Int32) {
        guard isRunning else { return }
        kill(process.processIdentifier, signal)
    }

    /// Waits up to `seconds` for it to exit. Returns whether it has.
    @discardableResult
    public func wait(seconds: TimeInterval) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = Once { continuation.resume() }
            lock.lock()
            guard code == nil else {
                lock.unlock()
                once.fire()
                return
            }
            waiters.append(once)
            lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { once.fire() }
        }
        return !isRunning
    }

    /// Runs its action the first time it fires: the exit and the deadline race to end a wait.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var action: (() -> Void)?

        init(_ action: @escaping () -> Void) { self.action = action }

        func fire() {
            lock.lock()
            let action = self.action
            self.action = nil
            lock.unlock()
            action?()
        }
    }
}
