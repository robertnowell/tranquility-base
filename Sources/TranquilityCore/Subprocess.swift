import Foundation

/// The one bounded subprocess runner.
///
/// Every process this app spawns goes through here with a deadline, because
/// every unbounded spawn in this repo's history eventually starred in an
/// incident: the AppleScript drain deadlock (issue 14), the 55-second
/// send-keys stall the tmux pre-mortem measured, and the unbounded
/// `claude agents --json` probe the 19 Aug audit flagged as R5 — a wedged CLI
/// there blocked whichever thread asked, on every tick, for as long as the
/// wedge lasted. A deadline turns all of those from hangs into loud, traced
/// failures.
///
/// (The AppleScript runner keeps its own bounded async implementation for
/// now: it is on the arc's delete list with the single-transport cut, and
/// polishing code scheduled for deletion is motion, not progress.)
public enum Subprocess {

    /// A Data accumulator safe to fill from a GCD drain thread and read after
    /// the drain group is waited out. The one copy; the twins that used to
    /// live in the AppleScript and Tmux runners collapse here.
    public final class PipeBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        public init() {}
        public func append(_ chunk: Data) { lock.lock(); data.append(chunk); lock.unlock() }
        public var text: String {
            lock.lock(); defer { lock.unlock() }
            return String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
    }

    /// Run one process to completion under a deadline. Both pipes drain
    /// concurrently with the wait (a child writing more than the 64KB pipe
    /// buffer otherwise deadlocks against a parent blocked in wait); the
    /// deadline is enforced with SIGKILL, and a killed run reports
    /// `timedOut: true` so callers can distinguish "it failed" from "we
    /// stopped waiting".
    @discardableResult
    public static func run(
        _ executablePath: String,
        _ arguments: [String],
        environment: [String: String]? = nil,
        directory: URL? = nil,
        stdin: Data? = nil,
        timeout: TimeInterval
    ) -> Result<String, ScriptError> {
        switch finish(executablePath, arguments, environment: environment,
                      directory: directory, stdin: stdin, timeout: timeout) {
        case .failure(let error): return .failure(error)
        case .success(let exit):
            return exit.status == 0 ? .success(exit.stdout)
                                    : .failure(ScriptError(message: exit.stderr))
        }
    }

    /// What a process that ran to its own end left behind.
    public struct Exit: Sendable, Equatable {
        public let status: Int32
        public let stdout: String
        public let stderr: String
    }

    /// `run`, for a caller that reads the answer of a process that exits
    /// nonzero. `claude auth status` prints its whole answer on stdout and
    /// exits 1 when the profile is signed out, and `run` keeps only stderr
    /// of such an exit: on 10 Dec 2026 a signed-out account read as "could
    /// not verify the saved login" for five days. A failure here is a
    /// process that never ran or was killed at the deadline, and nothing
    /// else.
    public static func finish(
        _ executablePath: String,
        _ arguments: [String],
        environment: [String: String]? = nil,
        directory: URL? = nil,
        stdin: Data? = nil,
        timeout: TimeInterval
    ) -> Result<Exit, ScriptError> {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executablePath)
        p.arguments = arguments
        p.currentDirectoryURL = directory
        if let environment { p.environment = environment }

        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        // The handler is set BEFORE run(), the AppleScript runner's hard-won
        // rule: set after, an instantly-exiting child can terminate first and
        // the handler never fires — the wait then burns the full deadline and
        // SIGKILLs a recycled pid (M1 gate finding V2).
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        let inPipe: Pipe? = stdin == nil ? nil : Pipe()
        if let inPipe { p.standardInput = inPipe }
        else { p.standardInput = FileHandle.nullDevice }
        do { try p.run() } catch { return .failure(ScriptError(message: "\(error)")) }
        if let stdin, let inPipe {
            // Written off-thread: a child that fills its stdout pipe while we
            // block writing a large stdin is a mutual-buffer deadlock
            // (gate finding V8; payloads today are far under 64KB, this makes
            // the property structural rather than circumstantial).
            DispatchQueue.global(qos: .utility).async {
                inPipe.fileHandleForWriting.write(stdin)
                try? inPipe.fileHandleForWriting.close()
            }
        }

        let stdout = PipeBuffer(), stderr = PipeBuffer()
        let drained = DispatchGroup()
        for (pipe, buf) in [(out, stdout), (err, stderr)] {
            let handle = pipe.fileHandleForReading
            drained.enter()
            DispatchQueue.global(qos: .utility).async {
                buf.append(handle.readDataToEndOfFile())
                drained.leave()
            }
        }
        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            kill(p.processIdentifier, SIGKILL)
            _ = exited.wait(timeout: .now() + 1)
        }
        // Bounded, not open-ended: a killed child's GRANDCHILDREN can hold
        // the pipe write-ends open forever (a login shell that spawned a
        // daemon), and EOF then never comes (gate finding V3). Two seconds of
        // grace collects everything a well-behaved child wrote; after that
        // the buffers hold whatever arrived and the drain threads are
        // abandoned to die with their handles.
        _ = drained.wait(timeout: .now() + 2)
        if timedOut {
            return .failure(ScriptError(
                message: "\((executablePath as NSString).lastPathComponent) "
                    + "\(arguments.first ?? "") killed after \(Int(timeout))s deadline",
                timedOut: true))
        }
        return .success(Exit(status: p.terminationStatus, stdout: stdout.text,
                             stderr: stderr.text))
    }

    /// `command -v <name>` through a login shell, bounded. The last-resort
    /// binary probe both harness binaries use; a blocking ~/.zprofile used to
    /// hang this forever, silently, on every liveness tick.
    public static func loginShellWhich(_ name: String, timeout: TimeInterval = 5) -> String? {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        guard case .success(let out) = run(shell, ["-lic", "command -v \(name)"],
                                           timeout: timeout),
              !out.isEmpty else { return nil }
        return out
    }
}
