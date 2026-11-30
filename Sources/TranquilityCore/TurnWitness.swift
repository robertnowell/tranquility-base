import Foundation

/// The process said the turn was over, kept for when the process is gone.
///
/// A transcript can end in a shape that reads as a turn in progress when the
/// turn is in fact over: an unanswered prompt with no turn-end marker (the
/// 17:19 case), or silence after a typed prompt (18 Aug, `59181c6d` and
/// `b18ebb61`: "in both of these cases, the agent did return"). While the
/// process lives it settles the question: it reports `idle`, and the row is
/// quiet. That was always a fact held only in memory, and it did not matter,
/// because a row with no process was grey whatever its file said.
///
/// Ruling 7 (30 Nov 2026) keeps the lamp when the process ends, and ruling 4
/// makes a turn that stopped mid-way amber. Together they need this fact
/// after the process is gone: without it, an agent that was green and idle
/// before a restart of the Mac reads as a stopped turn after it. Measured
/// that day on the real grid: 1 of 21 lit rows.
///
/// So the moment is written down. One date per session: when its process was
/// last seen idle while its file said a turn was open. A turn is over when
/// that moment is later than the file's last word. A file that has moved on
/// since is a new turn, and the old moment says nothing about it.
///
/// A cache of testimony, not a list of agents: it holds only sessions in this
/// one disagreement, which is a handful, and losing the file costs one amber
/// row that a reply clears.
public enum TurnWitness {

    public static var url: URL {
        QueueStore.supportDirectory.appendingPathComponent("turn-over.json")
    }

    /// More than this and the oldest moments leave. They describe turns in
    /// transcripts nobody has opened for a long time.
    static let limit = 500

    public static func load(from url: URL = TurnWitness.url) -> [String: Date] {
        guard let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode([String: Double].self, from: data)
        else { return [:] }
        return stored.mapValues { Date(timeIntervalSince1970: $0) }
    }

    /// Whether the turn the file calls open was over: the process was seen
    /// idle after the file's last word.
    public static func turnWasOver(seenIdleAt: Date?, lastWord: Date?) -> Bool {
        guard let seenIdleAt, let lastWord else { return false }
        return seenIdleAt > lastWord
    }

    /// Record that these sessions were seen idle at `now`.
    public static func record(_ sessionIds: [String], at now: Date,
                              to url: URL = TurnWitness.url) {
        guard !sessionIds.isEmpty else { return }
        var seen = load(from: url)
        for id in sessionIds { seen[id] = now }
        if seen.count > limit {
            let newest = seen.sorted { $0.value > $1.value }.prefix(limit)
            seen = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
        guard let data = try? JSONEncoder().encode(seen.mapValues(\.timeIntervalSince1970))
        else { return }
        try? PrivateStorage.createDirectory(at: url.deletingLastPathComponent())
        try? data.write(to: url)
        PrivateStorage.protect(url)
    }
}
