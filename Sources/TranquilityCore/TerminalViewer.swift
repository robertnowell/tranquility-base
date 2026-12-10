import Foundation

/// The one Terminal window this app shows agents in, and the tmux client
/// that runs in it.
///
/// Ruled 9 Dec 2026: "one window. Go to Agent changes that window to the
/// agent that you ask for". Until then each agent had a window of its own
/// (`TerminalWindows`, a table from tmux session to window id), and the
/// windows piled up: 9 attach windows on the machine this was written on.
///
/// Two facts, written down at the one moment both are knowable, which is
/// when this app opens the window:
///
/// - `windowId` is Terminal's own id for the window. `do script` hands back
///   the tab it made, so the window is measured and not guessed (17 Sep).
/// - `clientPid` is the tmux client in that window. `attach -d` leaves one
///   client on the session, so the client is not guessed either.
///
/// The record is only ever a claim. `TerminalTabFocus.plan` believes it when
/// `tmux list-clients` lists a client with that pid, and a window whose
/// client is gone is a closed window whatever Terminal says about its id.
///
/// On disk, not only in memory, because the window outlives the app: a new
/// build is installed several times a day, and a record that died with the
/// process would open one more window after every install. A file that
/// cannot be read is the same as no record, and the answer to no record is
/// to open a window, which is always right.
public enum TerminalViewer {
    public struct Record: Codable, Equatable, Sendable {
        public var windowId: Int
        public var clientPid: Int
        /// The tmux server the client is on. Nil is the user's default
        /// server; this app's own server is `Tmux.socketName`.
        public var socket: String?

        public init(windowId: Int, clientPid: Int, socket: String?) {
            self.windowId = windowId
            self.clientPid = clientPid
            self.socket = socket
        }
    }

    public static var url: URL {
        QueueStore.supportDirectory.appendingPathComponent("terminal-viewer.json")
    }

    /// Read once per file and then held: the grid's log line and every
    /// focus ask for it. Keyed by the file, so a test with its own file
    /// never sees the app's record.
    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var records: [String: Record?] = [:]
        func get(_ key: String, _ load: () -> Record?) -> Record? {
            lock.lock(); defer { lock.unlock() }
            if let held = records[key] { return held }
            let record = load()
            records[key] = .some(record)
            return record
        }
        func set(_ key: String, _ new: Record?) {
            lock.lock(); records[key] = .some(new); lock.unlock()
        }
    }
    private static let cache = Cache()

    public static func current(at url: URL = TerminalViewer.url) -> Record? {
        cache.get(url.path) { read(from: url) }
    }

    public static func remember(_ record: Record, at url: URL = TerminalViewer.url) {
        cache.set(url.path, record)
        guard let data = try? JSONEncoder().encode(record) else { return }
        try? PrivateStorage.createDirectory(at: url.deletingLastPathComponent())
        try? data.write(to: url, options: .atomic)
        PrivateStorage.protect(url)
    }

    public static func forget(at url: URL = TerminalViewer.url) {
        cache.set(url.path, nil)
        try? FileManager.default.removeItem(at: url)
    }

    static func read(from url: URL) -> Record? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }
}
