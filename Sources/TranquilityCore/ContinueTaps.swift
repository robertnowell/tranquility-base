import Foundation

/// One "continue" for one stopped turn.
///
/// A tap on a row whose turn a restart stopped sends the word "continue"
/// through the reply code, which starts the agent's process first (ruling 4,
/// 17 Nov 2026). The start takes seconds, and the row stays amber until the
/// agent's own hook says the word arrived. A person who sees no change taps
/// again.
///
/// Measured 2 Dec 2026 in the live test of pull request 798: five taps in
/// seven seconds on one row (21:44:49 to 21:44:56 UTC) sent "continue" five
/// times. The start took 27 s, and the row stayed amber for 4 s after the
/// first word arrived.
///
/// Two facts close it, and neither is a guess about how long a start takes:
/// - while the first word is on its way, a second tap sends nothing;
/// - after the word arrived, a tap sends nothing until the row changes. The
///   row changing ends the rule by itself, because a row that is no longer
///   amber no longer offers "continue". `hold` is only the ceiling for a row
///   that never changes, so that a word the agent lost can be sent again.
public final class ContinueTaps: @unchecked Sendable {
    public static let shared = ContinueTaps()

    /// How long an arrived word keeps a second tap from sending another.
    /// Seven times the 4 s the row took to change in the measured run.
    public static let hold: TimeInterval = 30

    private let lock = NSLock()
    private var onItsWay: Set<String> = []
    private var arrivedAt: [String: Date] = [:]

    public init() {}

    /// True when this tap may send the word. False when an earlier tap's
    /// word is still on its way, or arrived less than `hold` ago.
    public func begin(_ sessionId: String, now: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if onItsWay.contains(sessionId) { return false }
        if let at = arrivedAt[sessionId], now.timeIntervalSince(at) < Self.hold { return false }
        arrivedAt[sessionId] = nil
        onItsWay.insert(sessionId)
        return true
    }

    /// The send ended. A word that did not arrive leaves the row free for
    /// the next tap at once.
    public func finished(_ sessionId: String, arrived: Bool, now: Date) {
        lock.lock(); defer { lock.unlock() }
        onItsWay.remove(sessionId)
        if arrived { arrivedAt[sessionId] = now }
    }
}
