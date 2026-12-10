import Foundation

/// The intake beat runs one at a time (10 Dec 2026).
///
/// The beat is a five-second timer that starts a main-actor task. A task that
/// is waiting (for the agents probe, for the next announcement's voice) is
/// still waiting when the next tick starts another. On 10 Dec one wait lasted
/// 11 h 50 min. 8,519 beats queued behind it, and when it ended each of them
/// ran a full grid pass on the main thread: the app did not answer for 97
/// seconds and was force quit (issue 833).
///
/// A tick that finds a beat running leaves a mark and does nothing else. The
/// running beat reads the mark when it ends and runs once more, so a turn that
/// landed meanwhile is not left for the next timer tick.
public final class BeatGate: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var marked = false
    private var began = Date()
    private var stage = ""
    private var told = false
    private var turnedAway = 0

    public init() {}

    /// True when this tick may run. False when an earlier beat is still
    /// running: the tick is remembered, and `end` asks for one more beat.
    public func begin(now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if running {
            marked = true
            turnedAway += 1
            return false
        }
        running = true; began = now; stage = "start"; told = false
        return true
    }

    /// Ends the running beat. True when at least one tick arrived while it
    /// ran: the caller starts exactly one more.
    public func end() -> Bool {
        lock.lock(); defer { lock.unlock() }
        running = false
        let again = marked
        marked = false
        return again
    }

    /// Names what the running beat is about to wait for, so a stall can say
    /// where it is.
    public func enter(_ stage: String) {
        lock.lock(); defer { lock.unlock() }
        self.stage = stage
    }

    /// The stage and age of a beat that has run longer than `limit`. Answers
    /// once for each beat, so a stall is reported once and not on every tick.
    public func stalled(longerThan limit: TimeInterval, now: Date = Date())
        -> (stage: String, seconds: Int)? {
        lock.lock(); defer { lock.unlock() }
        guard running, !told else { return nil }
        let age = now.timeIntervalSince(began)
        guard age >= limit else { return nil }
        told = true
        return (stage, Int(age))
    }

    /// How many ticks found a beat running, in the life of this gate.
    public var ticksTurnedAway: Int {
        lock.lock(); defer { lock.unlock() }
        return turnedAway
    }
}

/// Work a beat starts and waits for, for a limited time.
///
/// The beat waits for the next announcement to be prepared before it paints,
/// so a press finds the text and the voice ready. That wait had no limit. Here
/// it has one: past it the beat goes on and paints, and the work keeps its
/// place until it ends. While it holds that place a later beat starts no
/// second copy and waits for nothing, so one stalled piece of work costs one
/// wait, and when it ends one task continues.
public actor BoundedWork {
    public enum Outcome: Sendable, Equatable {
        case finished
        /// `news` is true for the one caller that waited the whole limit.
        /// Every later caller gets false: the stall is already known.
        case stillRunning(seconds: Int, news: Bool)
    }

    private var generation = 0
    private var running: Int?
    private var started = Date()
    private var starts = 0

    public init() {}

    /// How many times work was started, in the life of this value.
    public var timesStarted: Int { starts }

    public func run(atMost limit: Duration,
                    _ work: @escaping @Sendable () async -> Void) async -> Outcome {
        if running != nil {
            return .stillRunning(seconds: Int(Date().timeIntervalSince(started)), news: false)
        }
        generation += 1
        let mine = generation
        running = mine; started = Date(); starts += 1
        let task = Task { await work() }
        if await Self.finishes(task, within: limit) {
            ended(mine)
            return .finished
        }
        // Past the limit. The caller goes on; the work keeps its place until
        // it ends, however long that is.
        Task { await task.value; await self.ended(mine) }
        return .stillRunning(seconds: Int(Date().timeIntervalSince(started)), news: true)
    }

    private func ended(_ which: Int) {
        if running == which { running = nil }
    }

    /// True when `task` ends within `limit`. Never cancels the task: paid
    /// work (a summary, a voice clip) that is late is still wanted.
    private static func finishes(_ task: Task<Void, Never>, within limit: Duration) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = Once(continuation)
            let timer = Task {
                try? await Task.sleep(for: limit)
                once.resume(false)
            }
            Task {
                await task.value
                timer.cancel()
                once.resume(true)
            }
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Never>?
        init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }
        func resume(_ value: Bool) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(returning: value)
        }
    }
}
