import CryptoKit
import Foundation
import GRDB
import SystemConfiguration

/// The mirror: every page and every turn, into the hub, from the panel itself.
///
/// Until 12 Sep 2026 this was a Node script in a repo checkout, fired by three
/// hook entries in one person's Claude Code settings, with a token in a file
/// and a Google account for the images. None of it could reach a second Mac.
/// The panel already holds everything the script read (the brief store, the
/// artifact records, the archive on disk, the app address in hq.json), so the
/// mirror lives here, runs while the panel runs, and needs no hook of its own.
///
/// Three rules keep it from surprising anyone:
///
///  1. One record, one key. A page is keyed by the hash of its bytes, a turn by
///     its session and event row, on the server. A catch-up can never insert
///     twice, so the mirror is free to re-check everything whenever it likes.
///  2. Nothing is lost by being closed. Briefs sit in the store and pages sit on
///     disk; the next run picks up where the cursor and the file marks say.
///  3. Silence is visible. Every run ends with a heartbeat that says what it
///     sent or why it failed; the hub prints it red when it is not "ok".
///
/// The routes and the shapes are exactly the script's (hq-app scripts/upload.mjs
/// was the spec): /api/ingest/known, /api/ingest, /api/ingest/turns,
/// /api/ingest/names, /api/heartbeat, and /api/ingest/assets for images.
/// Notes (/api/ingest/notes) came later and have no script behind them.
public final class HubMirror: @unchecked Sendable {

    // MARK: - Transport

    /// One seam for the network, so a test never opens a socket.
    public protocol Transport: Sendable {
        func post(_ path: String, json: [String: Any]) async throws -> (status: Int, body: Data)
    }

    public struct URLSessionTransport: Transport {
        public let base: URL
        public let token: String
        public var session: URLSession = .shared
        public init(base: URL, token: String, session: URLSession = .shared) {
            self.base = base; self.token = token; self.session = session
        }
        public func post(_ path: String, json: [String: Any]) async throws -> (status: Int, body: Data) {
            var req = URLRequest(url: base.appendingPathComponent(path))
            req.httpMethod = "POST"
            req.timeoutInterval = 60
            req.setValue("Bearer \(token)", forHTTPHeaderField: "authorization")
            req.setValue("application/json", forHTTPHeaderField: "content-type")
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
            let (data, response) = try await session.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (status, data)
        }
    }

    // MARK: - State

    /// What has been sent, so a run is a diff and never a repeat.
    struct State: Codable {
        struct Mark: Codable { var size: Int64; var mtimeMs: Int64; var hash: String }
        var files: [String: Mark] = [:]
        var sent: Set<String> = []
        var turnCursor: Int64 = 0
        var names: [String: String] = [:]
        /// sha256 of the folder book last accepted by the hub.
        var foldersHash: String?
        /// sha256 of an image -> its public address, so a screenshot pasted
        /// into four pages uploads once.
        var assets: [String: String] = [:]
        var lastHeartbeatAt: Date?
        var lastHeartbeatNote: String?
        /// Pages recorded OUTSIDE the agents tree, by the record file they
        /// came from: what the record looked like when it was last read, and
        /// the linked rows it yielded. A record whose size and mtime have
        /// not moved is not re-read, which keeps the 20 s pass to one stat
        /// per session rather than a head read per page.
        var linked: [String: LinkedRecord] = [:]
        /// Notes. Optional, every one: a state file written before notes
        /// existed has none of these keys, and a synthesized decoder refuses
        /// a missing non-optional key -- which would reset the whole state
        /// and resend every page and turn this Mac has ever mirrored.
        var notesLedger: LedgerMark?
        var notesDictation: DictationCursor?
        var notesRecent: [String: RecentMark]?
    }
    /// Where the ledger pass stopped: a byte offset into `ledger.jsonl`, and
    /// the hash of that file's first line, which is how a rotated or replaced
    /// file is told apart from the same file grown longer.
    struct LedgerMark: Codable, Equatable {
        var offset: Int64
        var head: String
    }
    /// The last dictation the forward pass sent, in the order it reads them.
    struct DictationCursor: Codable, Equatable {
        var ms: Int64
        var id: String
    }
    /// What a recent dictation looked like when it was last sent.
    struct RecentMark: Codable, Equatable {
        var ms: Int64
        var hash: String
    }
    struct LinkedRecord: Codable {
        var size: Int64
        var mtimeMs: Int64
        var rows: [LinkedPage]
    }
    /// One page the hub cannot hold, read at its own address. The stub the
    /// hub receives is built from these four fields, so the hash of the stub
    /// is stable across passes and `sent` dedups it like any page.
    struct LinkedPage: Codable {
        var path: String
        var session: String
        var url: String
        var title: String
        var firstWriteMs: Int64
    }

    public struct Report: Sendable, Equatable {
        public var documents = 0, turns = 0, renamed = 0, images = 0, notes = 0
        public var failed = 0
        /// The hub refused this Mac's token. Kept apart from `failed` because
        /// it is not a bad run, it is a machine that is no longer connected:
        /// nothing here will work again until somebody connects it, and the
        /// Setup row has to say so rather than showing a green lamp over a
        /// mirror that has been rejected on every sweep since a revoke.
        public var unauthorized = false
        public var note: String = ""
    }

    public nonisolated(unsafe) static var trace: (@Sendable (String) -> Void)?
    /// What to do with the first page this Mac ever mirrors, if anything.
    ///
    /// A closure rather than a call, because raising a browser tab needs a
    /// window server and this type is tested without one. The app installs
    /// the door it already uses for every other "show me that page"; a test
    /// installs a recorder; nil does nothing at all.
    public nonisolated(unsafe) static var revealFirstReport: (@Sendable (URL) -> Void)?
    /// The one the app runs. Nil until the machine is connected.
    public nonisolated(unsafe) static var shared: HubMirror?

    public let transport: Transport
    public let agentsRoot: String
    public let stateURL: URL
    public let device: String
    /// The hub this mirror is actually sending to, for the one place that
    /// needs to build an address rather than a request: the first report's
    /// reveal. Read from hq.json when the mirror is built for this machine,
    /// and injected in tests, which have no hq.json and must not depend on
    /// whether the machine running them happens to have one. CI found that:
    /// the test passed on a connected Mac and failed everywhere else.
    public var hubBase: URL?
    public let store: QueueStore?
    /// Where the artifact hook's records live (first-write times for pages).
    public let artifactRoot: String?
    /// The hands-free ledger's directory (`ManagerLedger.directory`). Nil
    /// sends no hands-free notes; dictations need only the store.
    public var ledgerDirectory: URL?
    /// Live sessions, for the harness's own name. Injectable; the default asks
    /// the CLI, which caches for six seconds.
    /// The folder book to mirror. Nil sends none: only the machine's own
    /// mirror (`fromMachine`) reads the user's folders, so no test run ever
    /// sends a real book to a fake hub or a fake book to a real one.
    public var folderBook: (@Sendable () -> ProjectBook)?

    public var liveSessions: @Sendable () -> [String: LiveSession] = {
        Dictionary((ClaudeAgentsCLI().sessions() ?? []).map { ($0.sessionId, $0) },
                   uniquingKeysWith: { a, _ in a })
    }

    private let lock = NSLock()
    /// Every touch of `state` goes through here; `withLock` is synchronous,
    /// so it is legal from the async passes where a bare lock() is not.
    private func sync<T>(_ body: () -> T) -> T { lock.withLock(body) }
    private var state: State
    private var running = false
    private var pending = false
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "hub-mirror", qos: .utility)

    public init(transport: Transport, agentsRoot: String, stateURL: URL, device: String,
                store: QueueStore?, artifactRoot: String?) {
        self.transport = transport
        self.agentsRoot = agentsRoot
        self.stateURL = stateURL
        self.device = device
        self.store = store
        self.artifactRoot = artifactRoot
        self.state = Self.load(stateURL)
    }

    // MARK: - The machine's own

    /// The mirror for this Mac, or nil while it is not connected: no app
    /// address in hq.json, or no token. The token moves from the script's
    /// file into the panel's secrets the first time it is seen; the file is
    /// left where it was until the connect flow replaces it.
    public static func fromMachine(store: QueueStore?) -> HubMirror? {
        guard let base = HubApp.baseURL else { trace?("no app.base_url in hq.json; not mirroring"); return nil }
        var token = Secrets.read(.hubToken)
        if token == nil {
            let legacy = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/hq/token")
            if let t = try? String(contentsOf: legacy, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                try? Secrets.write(.hubToken, value: t)
                token = t
                trace?("token adopted from the script's file")
            }
        }
        guard let token else { trace?("no hub token; not mirroring"); return nil }
        let support = QueueStore.supportDirectory
        let mirror = HubMirror(
            transport: URLSessionTransport(base: base, token: token),
            agentsRoot: NSString(string: "~/Documents/agents").expandingTildeInPath,
            stateURL: support.appendingPathComponent("hub-mirror-state.json"),
            device: deviceName(),
            store: store,
            artifactRoot: support.path)
        mirror.hubBase = base
        mirror.ledgerDirectory = support.appendingPathComponent("ledger", isDirectory: true)
        mirror.folderBook = { ProjectStore.shared.current }
        return mirror
    }

    /// The same spelling the script used, so the hub keeps one row per Mac.
    ///
    /// A config read, not a lookup. This was `ProcessInfo.hostName` with the
    /// `.local` cut off, and on 14 Sep 2026 that froze a new Mac's setup
    /// window: `hostName` resolves the machine's name through DNS, blocking,
    /// on whatever thread asks, and the Fix button on the hub item asked on
    /// the main thread (Sentry: fixTapped → HubPairing.init → deviceName →
    /// -[NSHost blockingResolveUntil:]). The local host name is what the
    /// Sharing pane shows, read from the system configuration store in
    /// microseconds, and it IS the spelling the old call produced whenever
    /// DNS had nothing to add: `Robaroni-Mac-128.local` minus the suffix.
    /// On a network whose reverse DNS knew the Mac by another name the old
    /// call returned that name instead, so a row keyed that way gets a new
    /// row here, once, and then a name that no longer changes with the Wi-Fi.
    public static func deviceName() -> String {
        if let name = SCDynamicStoreCopyLocalHostName(nil) as String?, !name.isEmpty {
            return name
        }
        return "mac"
    }

    // MARK: - Running

    /// Start the sweep: a full pass now, then every `every` seconds. A page
    /// or a turn that lands between sweeps is picked up by `kick()`.
    public func start(every: TimeInterval = 300, docsEvery: TimeInterval = 20) {
        let t = DispatchSource.makeTimerSource(queue: queue)
        // A tenth of the interval as leeway (Apple's floor for a repeating timer).
        t.schedule(deadline: .now() + 2, repeating: docsEvery,
                   leeway: .milliseconds(Int(docsEvery * 100)))
        var ticks = 0
        t.setEventHandler { [weak self] in
            guard let self else { return }
            ticks += 1
            let full = ticks == 1 || Double(ticks) * docsEvery >= every
            if full { ticks = 1 }
            Task { _ = await self.run(names: full) }
        }
        t.resume()
        sync { timer = t }
    }

    /// Put the sweep down.
    ///
    /// `start()` kept its DispatchSourceTimer in a field nothing ever
    /// cancelled, so a second mirror (a reconnect, or a test) left the first
    /// one running against the old token forever. A timer that cannot be
    /// stopped is a leak with opinions.
    public func stop() {
        let t: DispatchSourceTimer? = sync { let t = timer; timer = nil; return t }
        t?.cancel()
    }

    /// Run soon. Coalesces: a burst of briefs is one pass, and a pass that is
    /// already running is followed by exactly one more.
    public func kick() {
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            Task { _ = await self.run() }
        }
    }

    @discardableResult
    public func run(docs: Bool = true, turns: Bool = true, names: Bool = false) async -> Report {
        let busy: Bool = sync {
            if running { pending = true; return true }
            running = true; return false
        }
        if busy { return Report(note: "already running") }
        defer {
            let again: Bool = sync { running = false; let a = pending; pending = false; return a }
            if again { kick() }
        }
        var report = Report()
        if docs { await mirrorDocuments(&report) }
        if turns, store != nil { await mirrorTurns(&report) }
        if turns { await mirrorNotes(&report) }
        if names, store != nil { await mirrorNames(&report) }
        if let folderBook { await mirrorFolders(&report, book: folderBook()) }
        report.note = report.failed == 0
            ? "ok: \(report.documents) documents, \(report.turns) turns, \(report.notes) notes"
            : "failed: \(report.failed) request(s); last: \(report.note)"
        let status = await heartbeat(report.note)
        if status == 401 || status == 403 {
            report.unauthorized = status == 401
            report.note = Self.refusal(status)
        }
        save()
        Self.trace?(report.note + (report.images > 0 ? " · \(report.images) image(s)" : ""))
        return report
    }

    // MARK: - Documents

    struct Candidate {
        let path: String; let session: String; let hash: String; let mtime: Date
        /// Set for a page the tree does not hold: the stub sent in its place
        /// and the slug it is filed under. Nil for a page read from disk.
        var stub: String? = nil
        var slug: String? = nil
    }

    // MARK: - Health: what was written and never delivered

    /// Pages an agent wrote under the agents tree (as recorded by the artifact
    /// hook) that the hub has not received, `grace` after they were written.
    ///
    /// 30 Sep 2026: an agent wrote fourteen reports into a folder this mirror
    /// did not read, and nothing anywhere noticed for six days, because every
    /// stage looked healthy on its own. This is the end-to-end measure: what
    /// was written against what was delivered. Drafts, hubs and anything
    /// outside the agents tree are not counted (those are not sent as files).
    public func undeliveredPages(window: TimeInterval = 86_400, grace: TimeInterval = 600,
                                 now: Date = Date()) -> [String] {
        guard let artifactRoot else { return [] }
        let fm = FileManager.default
        guard let records = try? fm.contentsOfDirectory(atPath: artifactRoot) else { return [] }
        let newest = Int64((now.timeIntervalSince1970 - grace) * 1000)
        let oldest = Int64((now.timeIntervalSince1970 - window) * 1000)
        let prefix = agentsRoot.hasSuffix("/") ? agentsRoot : agentsRoot + "/"
        var paths = Set<String>()
        for record in records where !record.hasPrefix(".") {
            guard let text = try? String(contentsOfFile: artifactRoot + "/" + record, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: "\t", maxSplits: 1)
                guard parts.count == 2, let ms = Int64(parts[0]), ms >= oldest, ms <= newest else { continue }
                let path = String(parts[1])
                guard path.hasPrefix(prefix), path.hasSuffix(".html") else { continue }
                let rel = path.dropFirst(prefix.count).split(separator: "/")
                guard rel.count >= 2, rel.last != "index.html" || rel.count > 2,
                      !rel.contains(where: { $0.hasPrefix(".") || $0.hasPrefix("_") }) else { continue }
                paths.insert(path)
            }
        }
        let sent = sync { state.sent }
        return paths.sorted().filter { path in
            guard let html = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
            if Self.isDraft(html) || Self.isGeneratedIndex(html) { return false }
            return !sent.contains(Self.sha256(html))
        }
    }

    /// Tell the hub how this Mac's agent rules and delivery stand. The hub
    /// alarms on it (hq-app /api/cron/fleet). A hub that does not know the
    /// route yet answers 404, which is not a failure worth saying.
    @discardableResult
    public func postHealth(_ reportJSON: Data) async -> (status: Int, undelivered: [String]) {
        let undelivered = undeliveredPages()
        var body = (try? JSONSerialization.jsonObject(with: reportJSON) as? [String: Any]) ?? [:]
        body["device"] = device
        body["undelivered"] = ["count": undelivered.count,
                               "samples": undelivered.prefix(5).map {
                                   String($0.dropFirst(agentsRoot.count).drop(while: { $0 == "/" })) }]
        let status = (try? await transport.post("api/ingest/health", json: body))?.status ?? 0
        return (status, undelivered)
    }

    static let sessionDir = try! NSRegularExpression(pattern: "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", options: .caseInsensitive)

    static let shortSessionDir = try! NSRegularExpression(pattern: "^[0-9a-f]{8}$", options: .caseInsensitive)

    /// An OpenCode agent's folder: its session id is `ses_…`, which the app
    /// hashes to 64 hex characters (AgentSession.id). Until 30 Sep only UUID
    /// folders were read, so an OpenCode agent's pages could never reach the
    /// hub even once it was told where to write them.
    static let hashedSessionDir = try! NSRegularExpression(pattern: "^[0-9a-f]{64}$", options: .caseInsensitive)

    /// The folders to read, and the session each belongs to.
    ///
    /// A full session id is its own session. A short one (the first eight
    /// characters) is a real folder an agent made by following an older page
    /// rule; on 30 Sep a MacBook agent had written fourteen reports into
    /// `agents/f6300e08/` over six days and none reached the hub, because only
    /// full-id folders were read, while Open Report (HubApp.locate) accepted
    /// the short path and sent the reader to a hub that had nothing. Such a
    /// folder is read as the one full-id folder it prefixes. A short name that
    /// is a link (this Mac's 06 Sep migration made 511 of them, each pointing
    /// at its full folder) is skipped, or every page would be read twice; so
    /// is one that matches no full folder, or more than one.
    static func sessionFolders(_ dirs: [String], root: String) -> [(dir: String, session: String)] {
        func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
            re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
        }
        let full = dirs.filter { matches(sessionDir, $0) || matches(hashedSessionDir, $0) }
        var out = full.sorted().map { (dir: $0, session: $0) }
        for dir in dirs.sorted() where matches(shortSessionDir, dir) {
            let path = root + "/" + dir
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil { continue }
            let owners = full.filter { $0.lowercased().hasPrefix(dir.lowercased() + "-") }
            if owners.count == 1 { out.append((dir: dir, session: owners[0])) }
        }
        return out
    }

    func mirrorDocuments(_ report: inout Report) async {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(atPath: agentsRoot) else { return }
        var candidates: [Candidate] = []
        var marks: [String: State.Mark] = [:]
        for (dir, session) in Self.sessionFolders(dirs, root: agentsRoot) {
            let base = agentsRoot + "/" + dir
            for path in Self.walk(base) where path != base + "/index.html" {
                guard let attrs = try? fm.attributesOfItem(atPath: path),
                      let size = attrs[.size] as? Int64,
                      let mtime = attrs[.modificationDate] as? Date else { continue }
                let mtimeMs = Int64(mtime.timeIntervalSince1970 * 1000)
                var hash: String? = nil
                // An unchanged file is trusted from the last pass only once the
                // hub has it. A page that has not gone through is read again,
                // so a fix to how pages are prepared (1 Oct: images that were
                // never moved) reaches it without anyone touching the file.
                if let old = sync({ state.files[path] }), old.size == size, old.mtimeMs == mtimeMs,
                   sync({ state.sent.contains(old.hash) }) {
                    hash = old.hash
                } else {
                    guard var html = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
                    if Self.isGeneratedIndex(html) { skip(path, "a generated index"); continue }
                    if Self.isDraft(html) { skip(path, "still on the template"); continue }
                    if Self.hasImagesToMove(html) {
                        let moved = await moveImages(of: path, html: html, report: &report)
                        if moved { html = (try? String(contentsOfFile: path, encoding: .utf8)) ?? html }
                    }
                    hash = Self.sha256(html)
                }
                guard let hash else { continue }
                // The mark is the file as it is now (an image move rewrites it).
                let now = (try? fm.attributesOfItem(atPath: path)) ?? attrs
                marks[path] = State.Mark(size: (now[.size] as? Int64) ?? size,
                                         mtimeMs: Int64(((now[.modificationDate] as? Date) ?? mtime).timeIntervalSince1970 * 1000),
                                         hash: hash)
                candidates.append(Candidate(path: path, session: session, hash: hash, mtime: mtime,
                                            slug: dir == session ? nil : Self.slug(path: path, base: base)))
            }
        }
        sync { state.files = marks }
        candidates += linkedCandidates()

        // Ask once which of the unsent hashes the hub already holds.
        let sentBefore = sync { state.sent }
        let unsent = candidates.filter { !sentBefore.contains($0.hash) }
        var known = Set<String>()
        for chunk in stride(from: 0, to: unsent.count, by: 5000).map({ Array(unsent[$0..<min($0 + 5000, unsent.count)]) }) {
            do {
                let (status, body) = try await transport.post("api/ingest/known", json: ["hashes": chunk.map(\.hash)])
                guard status == 200,
                      let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let list = obj["known"] as? [String] else {
                    report.failed += 1; report.note = "known: HTTP \(status)"; return
                }
                known.formUnion(list)
            } catch { report.failed += 1; report.note = "known: \(error.localizedDescription)"; return }
        }
        sync { state.sent.formUnion(known) }

        let firstWrites = firstWriteTimes(for: Set(unsent.map(\.session)))
        for c in unsent.filter({ !known.contains($0.hash) }).sorted(by: { $0.mtime < $1.mtime }) {
            guard let html = c.stub ?? (try? String(contentsOfFile: c.path, encoding: .utf8)) else { continue }
            let slug = c.slug ?? Self.slug(path: c.path, base: agentsRoot + "/" + c.session)
            var json: [String: Any] = [
                "session_id": c.session, "slug": slug, "title": Self.title(of: html, slug: slug),
                "html": html, "device": device,
                "produced_at": Self.iso(firstWrites[c.path] ?? Self.birth(of: c.path) ?? c.mtime),
            ]
            if let pub = Self.meta(html, "url"), pub.hasPrefix("http") { json["published_url"] = pub }
            let (rules, app) = Self.provenance(html: html, session: c.session)
            json["rules_version"] = rules
            if let app { json["app_version"] = app }
            do {
                let (status, body) = try await transport.post("api/ingest", json: json)
                guard (200..<300).contains(status) else {
                    report.failed += 1
                    report.note = "ingest \(slug): HTTP \(status) \(String(decoding: body.prefix(120), as: UTF8.self))"
                    refused(c, slug: slug, status: status, bytes: html.utf8.count)
                    continue
                }
                sync { state.sent.insert(c.hash) }
                Self.clearRefusal(session: c.session, slug: slug, root: artifactRoot)
                report.documents += 1
                // The first page this Mac ever mirrors comes forward by
                // itself, once. See FirstReport for why once and never again.
                if FirstReport.pending, let show = Self.revealFirstReport,
                   let at = HubApp.openURL(session: c.session, slug: slug, base: hubBase) {
                    FirstReport.spent()
                    show(at)
                }
            } catch { report.failed += 1; report.note = "ingest \(slug): \(error.localizedDescription)" }
        }
    }

    // MARK: - Refused pages

    /// Pages the hub refused, already reported, so each is reported once per
    /// version rather than every 20 s.
    private var reportedRefusals = Set<String>()

    /// A refused page is reported once, with its reason, and left as a note
    /// the agent that wrote it is shown at its next prompt (tbase-hook.sh).
    /// Before 1 Oct 2026 a refusal reached only app.log.
    func refused(_ c: Candidate, slug: String, status: Int, bytes: Int) {
        let first: Bool = sync { reportedRefusals.insert(c.hash).inserted }
        guard first else { return }
        let size = String(format: "%.1f MB", Double(bytes) / 1_000_000)
        let why = status == 413
            ? "too large for the hub (HTTP 413, \(size) after inline images were moved out)"
            : "the hub answered HTTP \(status) (\(size))"
        Failures.report(.pageRefused, reason: "page not sent: \(why)", session: c.session)
        Self.writeRefusal(session: c.session, slug: slug, path: c.path, reason: why, root: artifactRoot)
    }

    /// `<support>/hub-refused/<session>.json`: slug → {path, reason, at, told}.
    static func refusalFile(session: String, root: String?) -> URL? {
        guard let root, session.allSatisfy({ $0.isHexDigit || $0 == "-" }), session.count <= 64 else { return nil }
        return URL(fileURLWithPath: root).appendingPathComponent("hub-refused/\(session).json")
    }

    static func writeRefusal(session: String, slug: String, path: String, reason: String, root: String?) {
        guard let file = refusalFile(session: session, root: root) else { return }
        var all = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: file))) as? [String: Any]) ?? [:]
        all[slug] = ["path": path, "reason": reason, "at": iso(Date()), "told": false]
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: all, options: [.sortedKeys]) {
            try? data.write(to: file, options: .atomic)
        }
    }

    static func clearRefusal(session: String, slug: String, root: String?) {
        guard let file = refusalFile(session: session, root: root),
              var all = (try? JSONSerialization.jsonObject(with: Data(contentsOf: file))) as? [String: Any],
              all[slug] != nil else { return }
        all[slug] = nil
        if all.isEmpty { try? FileManager.default.removeItem(at: file); return }
        if let data = try? JSONSerialization.data(withJSONObject: all, options: [.sortedKeys]) {
            try? data.write(to: file, options: .atomic)
        }
    }

    /// Every .html under a session directory, to a sane depth, skipping the
    /// panel's own hub and anything hidden or archived.
    // MARK: - Pages the tree does not hold

    /// A page an agent recorded OUTSIDE the agents tree, read at its own
    /// address.
    ///
    /// The mirror walks the agents tree and nothing else, so a page written
    /// anywhere else never reached the hosted hub: the local hub listed the
    /// website's own index.html on 24 Sep and the hosted one had no row for
    /// it. Ruled 25 Sep: the hub gets a pointer to the thing you should see.
    /// Not the page's body, which is the project's business and may carry
    /// relative assets the hub cannot serve, but a link-only row whose
    /// `published_url` IS the page's live address, so the hub shows it the
    /// way it shows any published page. A page that declares no address is
    /// not sent: a row that opens nothing is worse than no row.
    ///
    /// Read from the artifact records, the same log the card door reads, so
    /// the hosted hub and the card cannot disagree about what a session
    /// wrote. One stat per record per pass; the heads are read only when a
    /// record has changed since the last pass.
    func linkedCandidates() -> [Candidate] {
        guard let artifactRoot else { return [] }
        let fm = FileManager.default
        let dir = ArtifactStore.directory(root: artifactRoot)
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return [] }
        let treePrefix = agentsRoot.hasSuffix("/") ? agentsRoot : agentsRoot + "/"
        var out: [Candidate] = []
        var fresh: [String: LinkedRecord] = [:]
        for session in names where ArtifactStore.isPlausibleSession(session) {
            let record = dir + "/" + session
            guard let attrs = try? fm.attributesOfItem(atPath: record),
                  let size = attrs[.size] as? Int64,
                  let mtime = attrs[.modificationDate] as? Date else { continue }
            let mtimeMs = Int64(mtime.timeIntervalSince1970 * 1000)
            var rows: [LinkedPage]
            if let old = sync({ state.linked[record] }), old.size == size, old.mtimeMs == mtimeMs {
                rows = old.rows
            } else {
                rows = []
                for page in ArtifactStore.history(for: session, root: artifactRoot)
                where !page.path.hasPrefix(treePrefix) {
                    guard let live = ArtifactStore.liveAddress(of: page.path) else { continue }
                    let head = (try? String(contentsOfFile: page.path, encoding: .utf8)) ?? ""
                    let title = Self.title(of: head, slug: Self.linkedSlug(for: page.path))
                    rows.append(LinkedPage(path: page.path, session: session,
                                           url: live.absoluteString, title: title,
                                           firstWriteMs: Int64(page.at.timeIntervalSince1970 * 1000)))
                }
            }
            fresh[record] = LinkedRecord(size: size, mtimeMs: mtimeMs, rows: rows)
            for row in rows where fm.fileExists(atPath: row.path) {
                let stub = Self.linkStub(row)
                out.append(Candidate(path: row.path, session: session, hash: Self.sha256(stub),
                                     mtime: Date(timeIntervalSince1970: Double(row.firstWriteMs) / 1000),
                                     stub: stub, slug: Self.linkedSlug(for: row.path)))
            }
        }
        sync { state.linked = fresh }
        return out
    }

    /// `~/Projects/tranquilitybase-site/index.html` -> `tranquilitybase-site-index`:
    /// the directory names the project, the file names the page.
    static func linkedSlug(for path: String) -> String {
        let file = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let dir = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        let raw = (dir.isEmpty ? file : dir + "-" + file).lowercased()
        let cleaned = raw.map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
            .replacingOccurrences(of: "-+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return cleaned.isEmpty ? "page" : String(cleaned.prefix(80))
    }

    /// The row the hub holds for a page it cannot: a title, the session,
    /// the live address in the same `intranet:url` tag share-as-page writes
    /// (so `published_url` is filled by the ordinary path), and one link.
    static func linkStub(_ page: LinkedPage) -> String {
        func e(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
        }
        return """
        <!doctype html><html lang="en"><head><meta charset="utf-8">
        <title>\(e(page.title))</title>
        <meta name="intranet:session" content="\(e(page.session))">
        <meta name="intranet:url" content="\(e(page.url))">
        <meta name="intranet:summary" content="A page this agent wrote outside its archive; it is read at its own address.">
        </head><body>
        <p>This page is read at <a href="\(e(page.url))">\(e(page.url))</a>.</p>
        <p><small>On the Mac that wrote it: <code>\(e(page.path))</code></small></p>
        </body></html>
        """
    }

    /// The catalog that publish.py writes starts with its own marker, on the
    /// first line. Until 28 Sep this was a search of the whole page, and a
    /// report that quoted the marker while explaining this very sweep was
    /// taken for an index and never sent. A marker is read where it is
    /// written, not wherever it is mentioned.
    static func isGeneratedIndex(_ html: String) -> Bool {
        html.drop(while: { $0.isWhitespace }).hasPrefix("<!-- research-hq-generated: index -->")
    }

    /// A page still on the template is a draft, not a page.
    ///
    /// `hq-page new` writes templates/brief.html into the hub directory with
    /// the session, kicker and tokens filled and everything else left as a
    /// placeholder comment, and the session fills it over the next minute
    /// or so. This sweep runs every twenty seconds, so on 28 Sep it sent the
    /// empty template first, the hub announced it, and the reader who
    /// opened it saw a kicker, a dark block and nothing else. When the
    /// session then moved its work under another name and deleted the
    /// template, the blank page stayed on the hub for good. Four did.
    ///
    /// The tell is the body, not the head. The headline and the lede are
    /// the first two things a session writes; a page whose `<h1>` or lede
    /// is still a placeholder comment has not been started. The head is not
    /// the tell: the first cut of this rule read the meta tags too, and run
    /// over the archive it held back four finished pages whose authors had
    /// filled the body and left a summary or a tag list as a comment. A
    /// sloppy head is a page; an empty headline is not.
    static let placeholder = try! NSRegularExpression(
        pattern: "<(?:h1[^>]*>|p class=\"lede\">\\s*<b>)\\s*<!--", options: [])

    static func isDraft(_ html: String) -> Bool {
        let head = String(html.prefix(64_000))
        return placeholder.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)) != nil
    }

    /// A skipped page says so, once per path per run of the panel, so a page
    /// that never reaches the hub can be found in the log rather than by
    /// comparing hashes by hand. Twenty-second sweeps would otherwise print
    /// the same line thousands of times a day.
    private var announcedSkips = Set<String>()
    private func skip(_ path: String, _ why: String) {
        let first: Bool = sync { announcedSkips.insert(path).inserted }
        if first { Self.trace?("not sent: \((path as NSString).lastPathComponent), \(why)") }
    }

    static func walk(_ base: String, depth: Int = 0) -> [String] {
        guard depth <= 6, let names = try? FileManager.default.contentsOfDirectory(atPath: base) else { return [] }
        var out: [String] = []
        for n in names.sorted() where !n.hasPrefix(".") && !n.hasPrefix("_") {
            let p = base + "/" + n
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir) else { continue }
            if isDir.boolValue { out += walk(p, depth: depth + 1) }
            else if n.hasSuffix(".html") { out.append(p) }
        }
        return out
    }

    /// The page's name in the hub: the path under the agent directory, `.html`
    /// dropped, slashes folded. The same rule as `HubApp.locate`, pinned there.
    static func slug(path: String, base: String) -> String {
        var rel = path.hasPrefix(base + "/") ? String(path.dropFirst(base.count + 1)) : (path as NSString).lastPathComponent
        if rel.hasSuffix(".html") { rel = String(rel.dropLast(5)) }
        return rel.replacingOccurrences(of: "/", with: "-")
    }

    static func title(of html: String, slug: String) -> String {
        let head = String(html.prefix(64_000))
        for pattern in ["<title[^>]*>([\\s\\S]*?)</title>", "<h1[^>]*>([\\s\\S]*?)</h1>"] {
            if let r = head.range(of: pattern, options: [.regularExpression, .caseInsensitive]) {
                let inner = String(head[r]).replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                let t = inner.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return String(t.prefix(200)) }
            }
        }
        return slug
    }

    /// `<meta name="intranet:NAME" content="...">`, either attribute order.
    static func meta(_ html: String, _ name: String) -> String? {
        let head = String(html.prefix(16_000))
        let a = "<meta\\s+name=\"intranet:\(name)\"\\s+content=\"([^\"]*)\""
        let b = "<meta\\s+content=\"([^\"]*)\"\\s+name=\"intranet:\(name)\""
        for p in [a, b] {
            guard let re = try? NSRegularExpression(pattern: p, options: .caseInsensitive),
                  let m = re.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)),
                  let r = Range(m.range(at: 1), in: head) else { continue }
            let v = String(head[r]).trimmingCharacters(in: .whitespaces)
            return v.isEmpty ? nil : v
        }
        return nil
    }

    func firstWriteTimes(for sessions: Set<String>) -> [String: Date] {
        guard let root = artifactRoot else { return [:] }
        var out: [String: Date] = [:]
        for s in sessions {
            for page in ArtifactStore.history(for: s, root: root) {
                if out[page.path] == nil || page.at < out[page.path]! { out[page.path] = page.at }
            }
        }
        return out
    }

    static func birth(of path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.creationDate] as? Date
    }

    static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: d)
    }

    static func sha256(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func sha256(_ d: Data) -> String {
        SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Images

    /// Inline `data:` images, and files beside the page, both leave the page
    /// for the media bucket and the page points at them by absolute address.
    /// The extractor's rule, with the app doing the upload instead of a
    /// Google account on the laptop. All-or-nothing per page: a page with a
    /// hole is worse than a heavy one.
    /// Only the head of an inline image is matched by pattern. The payload
    /// is read by `dataImages`, by hand: the old pattern ended in an
    /// unbounded `[A-Za-z0-9+/=\\s]{40,}`, and ICU returns no match at all
    /// once one run is a few hundred kilobytes. Measured 1 Oct 2026 on a
    /// 15.6 MB gallery of 62 webp screenshots: zero images found, the page
    /// sent whole, HTTP 413 every 20 s, and its Open Report door landed on
    /// the agent page because the hub never had the report.
    static let dataURIHead = try! NSRegularExpression(
        pattern: "data:(image/(?:jpeg|jpg|png|gif|webp|avif));base64,", options: [])

    /// Every inline image: the whole `data:` text to replace, its type, and
    /// its base64 with whitespace removed. A payload shorter than 40
    /// characters is not an image worth moving, as before.
    static func dataImages(in html: String) -> [(find: String, mime: String, base64: String)] {
        let utf16 = Array(html.utf16)
        func isPayload(_ c: UInt16) -> Bool {
            (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57)
                || c == 43 || c == 47 || c == 61 || c == 32 || c == 10 || c == 13 || c == 9
        }
        var out: [(String, String, String)] = []
        let ns = html as NSString
        for m in dataURIHead.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            var end = m.range.location + m.range.length
            while end < utf16.count, isPayload(utf16[end]) { end += 1 }
            let start = m.range.location + m.range.length
            guard end - start >= 40 else { continue }
            let whole = ns.substring(with: NSRange(location: m.range.location, length: end - m.range.location))
            let payload = ns.substring(with: NSRange(location: start, length: end - start)).filter { !$0.isWhitespace }
            out.append((whole, ns.substring(with: m.range(at: 1)), payload))
        }
        return out
    }
    static let relativeRef = try! NSRegularExpression(
        pattern: "<(?:img|source|video)\\b[^>]*?\\s(?:src|poster)=\"((?!https?:|data:|/|#|//)[^\"?#]+?\\.(?:png|jpe?g|gif|webp|avif))\"",
        options: .caseInsensitive)
    static let maxImage = 3_500_000
    static let mimeByExt = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg",
                            "gif": "image/gif", "webp": "image/webp", "avif": "image/avif"]

    static func hasImagesToMove(_ html: String) -> Bool {
        let range = NSRange(html.startIndex..., in: html)
        return !dataImages(in: html).isEmpty || relativeRef.firstMatch(in: html, range: range) != nil
    }

    /// Returns true when the page on disk was rewritten.
    func moveImages(of path: String, html: String, report: inout Report) async -> Bool {
        let dir = (path as NSString).deletingLastPathComponent
        let range = NSRange(html.startIndex..., in: html)
        struct Move { let find: String; let bytes: Data; let mime: String }
        var moves: [Move] = []
        for image in Self.dataImages(in: html) {
            guard let bytes = Data(base64Encoded: image.base64) else { continue }
            moves.append(Move(find: image.find, bytes: bytes, mime: image.mime))
        }
        var seenRefs = Set<String>()
        for m in Self.relativeRef.matches(in: html, range: range) {
            guard let rr = Range(m.range(at: 1), in: html) else { continue }
            let rel = String(html[rr])
            guard !seenRefs.contains(rel) else { continue }
            seenRefs.insert(rel)
            let target = URL(fileURLWithPath: dir).appendingPathComponent(rel).standardizedFileURL.path
            guard target.hasPrefix(dir + "/"), let bytes = FileManager.default.contents(atPath: target) else { continue }
            let ext = (target as NSString).pathExtension.lowercased()
            moves.append(Move(find: "\"" + rel + "\"", bytes: bytes, mime: Self.mimeByExt[ext] ?? "application/octet-stream"))
        }
        guard !moves.isEmpty else { return false }
        var rewritten = html
        for mv in moves {
            guard mv.bytes.count <= Self.maxImage else { Self.trace?("image too large to move in \(slugName(path))"); return false }
            let sha = Self.sha256(mv.bytes)
            var url = sync { state.assets[sha] }
            if url == nil {
                do {
                    let (status, body) = try await transport.post("api/ingest/assets", json: [
                        "content_type": mv.mime, "data_base64": mv.bytes.base64EncodedString(), "sha256": sha])
                    guard status == 200,
                          let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                          let u = obj["url"] as? String else {
                        report.failed += 1; report.note = "asset: HTTP \(status)"; return false
                    }
                    url = u
                    sync { state.assets[sha] = u }
                    report.images += 1
                } catch { report.failed += 1; report.note = "asset: \(error.localizedDescription)"; return false }
            }
            let replacement = mv.find.hasPrefix("\"") ? "\"" + url! + "\"" : url!
            rewritten = rewritten.replacingOccurrences(of: mv.find, with: replacement)
        }
        guard rewritten != html else { return false }
        HubReconcile.write(rewritten, to: URL(fileURLWithPath: path))
        Self.trace?("moved \(moves.count) image(s) out of \(slugName(path))")
        return true
    }

    private func slugName(_ path: String) -> String { (path as NSString).lastPathComponent }

    // MARK: - Turns

    func mirrorTurns(_ report: inout Report) async {
        guard let store else { return }
        let sessions = knownSessions()
        let live = liveSessions()
        var cursor = sync { state.turnCursor }
        // What is left to claim, per session, for the whole run. Read once per
        // session and emptied as briefs claim from it, so two briefs can never
        // be sent the same words -- the failure a per-batch join would produce
        // silently, because a session's briefs routinely span two batches.
        var unclaimed: [String: [TurnText.Turn]] = [:]
        while true {
            guard let batch = try? store.briefs(after: cursor, limit: 100), !batch.isEmpty else { break }
            let turns: [[String: Any]] = batch.compactMap { b in
                guard !Self.isRobot(sessions[b.sessionId]) else { return nil }
                let said = Self.claimWords(&unclaimed, for: b)
                return Self.turnPayload(b, session: sessions[b.sessionId], live: live[b.sessionId],
                                        said: said)
            }
            if !turns.isEmpty {
                do {
                    let (status, body) = try await transport.post("api/ingest/turns", json: ["turns": turns, "device": device])
                    guard (200..<300).contains(status) else {
                        report.failed += 1
                        report.note = "turns: HTTP \(status) \(String(decoding: body.prefix(120), as: UTF8.self))"
                        return
                    }
                } catch { report.failed += 1; report.note = "turns: \(error.localizedDescription)"; return }
            }
            cursor = batch.last!.eventRowid
            sync { state.turnCursor = cursor }
            report.turns += turns.count
            save()
            if batch.count < 100 { break }
        }
    }

    /// A machine's own run, which the hub is not for.
    ///
    /// The grid has never shown these: `AppDelegate+Grid` drops them at both
    /// of its entry points and the announcer never reads them aloud, all
    /// through `SessionDiscovery.isHeadless`. The mirror was the one consumer
    /// of that rule that never got it, so a `claude -p` fleet run, a cron and
    /// every voter subagent arrived in the hub as a first-class agent beside
    /// the conversations Robert is actually having -- 126 of the 316
    /// classifiable sessions holding a brief on this Mac, measured 13 Sep.
    ///
    /// Fails open, exactly as the grid's does: no session row, no transcript,
    /// or an entrypoint Claude Code invents later, and the turn is yours. A
    /// stray robot row costs one glance; a hidden conversation costs the work.
    ///
    /// And a session that ran in a directory the OS reaps is a fixture, by the
    /// grid's own rule (`SessionDiscovery`, 26 Aug: "a session that ran in a
    /// directory the OS reaps is a fixture, not an agent"). The grid applied it
    /// and the mirror did not, so every preflight's live-TUI drill arrived in
    /// the hub as an agent: 236 rows named tb-live-tui-NNNNN by 30 Sep, none of
    /// them on the grid. Reported by Robert, 30 Sep: "why are these
    /// tb-live-tui agents in the hub? they should not be, they are not in the
    /// grid for correct reason."
    static func isRobot(_ session: WaitingSession?) -> Bool {
        if let cwd = session?.cwd, SessionDiscovery.isTemporary(cwd) { return true }
        return SessionDiscovery.isHeadless(
            entrypoint: session?.entrypoint, transcriptPath: session?.transcriptPath)
    }

    /// How many turns of a session's transcript the mirror reads.
    ///
    /// The tail, and only the tail: `TurnText` reads bytes from the end of a
    /// transcript, so this is the natural bound on which turns carry their
    /// words rather than a policy somebody has to remember. It matches the
    /// hub's own full tier, which is what prints them.
    static let wordsForTurns = 12

    /// The words this brief summarises, claimed from its session's transcript.
    ///
    /// A brief is written when a turn ENDS, so the transcript turn it covers
    /// is the last one that OPENED at or before it -- the same rule the panel's
    /// own hub files by, and for the same reason: two timestamps decide it,
    /// where counting backwards from the end cannot, since the tail does not
    /// know how many turns came before it. Claimed once and removed, so no two
    /// briefs are sent the same words.
    ///
    /// A session whose transcript is gone, rotated, or too old to bother
    /// reading returns nothing, and the turn goes without them.
    static func claimWords(_ unclaimed: inout [String: [TurnText.Turn]],
                           for b: StoredBrief) -> TurnText.Turn? {
        let at = Date(timeIntervalSince1970: Double(b.atMs) / 1000)
        if unclaimed[b.sessionId] == nil {
            // Old turns are past the tail anyway; reading a transcript for
            // them is disk work with a guaranteed empty answer, and a first
            // drain walks every session this Mac has ever run.
            unclaimed[b.sessionId] = at > Date().addingTimeInterval(-30 * 86_400)
                ? TurnText.forSession(b.sessionId, limit: wordsForTurns) : []
        }
        guard let pick = unclaimed[b.sessionId]?.enumerated()
            .filter({ ($0.element.at).map { $0 <= at } == true })
            .max(by: { $0.element.at! < $1.element.at! })
        else { return nil }
        unclaimed[b.sessionId]?.remove(at: pick.offset)
        return pick.element.isEmpty ? nil : pick.element
    }

    /// One turn, in the shape the hub keys on: `source_key` is the session and
    /// the event row, so the same brief twice is one row there.
    static func turnPayload(_ b: StoredBrief, session: WaitingSession?, live: LiveSession?,
                            said: TurnText.Turn? = nil,
                            rulesRoot: URL = RulesStore.root) -> [String: Any] {
        var json: [String: Any] = [
            "session_id": b.sessionId,
            "source_key": "\(b.sessionId):\(b.eventRowid)",
            "at": iso(Date(timeIntervalSince1970: Double(b.atMs) / 1000)),
            "topic": b.topic,
        ]
        func put(_ k: String, _ v: String?) { if let v, !v.isEmpty { json[k] = v } }
        put("headline", b.headline); put("deck", b.deck); put("happened", b.happened)
        put("findings", b.findings); put("solution", b.solution); put("rationale", b.rationale)
        // Since 14 Sep the prompt says the next action once, as `proposal`
        // (spoken, ending in a question), and no longer fills `nextStep`; the
        // hub column kept its old name and went null on every new turn, which
        // starves anything reading open loops out of the archive. The moved
        // field stands in. `risk` lives inside `rationale` now and is not split
        // back out.
        put("next_step", b.nextStep ?? b.proposal); put("question", b.question); put("risk", b.risk)
        put("branch", b.branch)
        // The turn itself, under the summary of it: what the person asked and
        // what the agent said in prose, copied from the transcript. No model
        // is involved -- `TurnText` is a parser -- and tool calls never appear,
        // which is what makes a transcript readable at all.
        put("prompt", said?.prompt)
        put("prose", said?.prose)
        put("cwd", session?.cwd)
        put("agent_title", displayName(session: session, live: live, sessionId: b.sessionId, callsign: b.callsign))
        json["rules_version"] = seenRules(session: b.sessionId, rulesRoot: rulesRoot) ?? "none"
        put("app_version", appVersion)
        return json
    }

    // MARK: - Provenance

    // Which rules a session was given, carried to the hub with its turns and
    // pages (24 Oct 2026). Robert: "we should have clear logs to know whether
    // the other mac followed our rules or not, it shouldn't be guesswork."
    // visual-output-hook.sh records the version per session in rules/seen; it
    // never left the Mac, so a page from another Mac could not say which
    // rules it was written under. "none" is sent, never nothing, so a session
    // that was never given the rules is visible as such.

    /// The rules version recorded for this session on this Mac, if any.
    static func seenRules(session: String, rulesRoot: URL = RulesStore.root) -> String? {
        let url = RulesStore.seenDirectory(in: rulesRoot).appendingPathComponent(session)
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return v.range(of: "^[0-9a-f]{6,64}$", options: .regularExpression) != nil ? v : nil
    }

    /// This app's version, e.g. "0.3.1495 (1495)".
    static var appVersion: String? {
        let info = Bundle.main.infoDictionary
        guard let short = info?["CFBundleShortVersionString"] as? String else { return nil }
        if let build = info?["CFBundleVersion"] as? String, build != short { return "\(short) (\(build))" }
        return short
    }

    /// A page's own stamp (hq-page writes intranet:rules and intranet:app at
    /// publish) wins; a page written another way falls back to the session's
    /// record, then "none".
    static func provenance(html: String, session: String,
                           rulesRoot: URL = RulesStore.root) -> (rules: String, app: String?) {
        let stamped = meta(html, "rules").flatMap { $0.isEmpty ? nil : $0 }
        let rules = stamped ?? seenRules(session: session, rulesRoot: rulesRoot) ?? "none"
        let app = meta(html, "app").flatMap { $0.isEmpty || $0 == "none" ? nil : $0 } ?? appVersion
        return (rules, app)
    }

    /// What the grid calls it, by the grid's own rule, or the brief's callsign
    /// for a session the store no longer lists.
    static func displayName(session: WaitingSession?, live: LiveSession?, sessionId: String, callsign: String?) -> String? {
        if let session { return GridAssembler.tabDisplayName(for: session, live: live) }
        if let live { return GridAssembler.tabDisplayName(live: live, callsign: callsign) }
        if let callsign, !callsign.isEmpty { return callsign }
        return nil
    }

    func knownSessions() -> [String: WaitingSession] {
        guard let store, let rows = try? store.allKnownSessions(limit: 20_000) else { return [:] }
        return Dictionary(rows.map { ($0.sessionId, $0) }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: - Notes

    /// Everything the developer said, for the hub's Notes page: the lines they
    /// spoke in hands-free (the ledger) and every dictation the panel
    /// transcribed (the store's utterances). Their words only, verbatim: a
    /// manager's or an agent's line is never a note.
    ///
    /// The hub keys a note on its source (`ledger:<session>:<n>`,
    /// `dictation:<id>`), so anything here may be sent twice. That is what
    /// lets both cursors be simple and lets a first run backfill everything.
    /// A refused batch ends the pass where it stands, with the cursor where
    /// the last accepted batch left it.
    func mirrorNotes(_ report: inout Report) async {
        if let dir = ledgerDirectory {
            guard await mirrorLedger(dir, &report) else { return }
        }
        if store != nil { _ = await mirrorDictations(&report) }
    }

    /// The most notes in one request; the hub refuses more.
    static let notesBatch = 500

    /// Send in batches. False at the first batch the hub did not accept.
    func postNotes(_ notes: [[String: Any]], _ report: inout Report) async -> Bool {
        for start in stride(from: 0, to: notes.count, by: Self.notesBatch) {
            let batch = Array(notes[start..<min(start + Self.notesBatch, notes.count)])
            do {
                let (status, body) = try await transport.post("api/ingest/notes", json: ["notes": batch, "device": device])
                // A hub from before notes has no such route. That is not a
                // failed sweep, and counting it as one would paint this Mac's
                // mirror red on every pass until the hub caught up. The
                // cursors stay put, so the backfill happens when it does.
                if status == 404 {
                    Self.trace?("notes: this hub has no notes route yet")
                    return false
                }
                guard (200..<300).contains(status) else {
                    report.failed += 1
                    report.note = "notes: HTTP \(status) \(String(decoding: body.prefix(120), as: UTF8.self))"
                    return false
                }
            } catch { report.failed += 1; report.note = "notes: \(error.localizedDescription)"; return false }
            report.notes += batch.count
        }
        return true
    }

    // Hands-free.

    /// The ledger's new lines, sent, then the mark moved past them.
    ///
    /// The ledger appends to `ledger.jsonl` and, past 8 MB, renames it to
    /// `ledger.1.jsonl` and starts again, so it is append-only between
    /// rotations and nothing more. A pass reads from its byte offset while
    /// the file is the one it was reading; when it is not -- rotated,
    /// replaced, or shorter than the offset -- it reads both files from the
    /// start, which picks up the tail the old file took with it, and the
    /// hub's keys absorb the lines it already has.
    func mirrorLedger(_ dir: URL, _ report: inout Report) async -> Bool {
        let mark = sync { state.notesLedger }
        let read = Self.readLedger(directory: dir, after: mark)
        let notes = read.lines.compactMap(Self.notePayload)
        if !notes.isEmpty {
            guard await postNotes(notes, &report) else { return false }
        }
        if read.mark != mark {
            sync { state.notesLedger = read.mark }
            save()
        }
        return true
    }

    struct LedgerRead {
        var lines: [ManagerLedger.Line]
        var mark: LedgerMark
    }

    static func readLedger(directory: URL, after mark: LedgerMark?) -> LedgerRead {
        let current = directory.appendingPathComponent("ledger.jsonl")
        let previous = directory.appendingPathComponent("ledger.1.jsonl")
        let head = ledgerHead(current)
        let size = ((try? FileManager.default.attributesOfItem(atPath: current.path))?[.size] as? NSNumber)?.int64Value ?? 0
        // Offset 0 has read nothing of the current file, so which file it is
        // does not matter: the previous one was read on the pass that set it.
        if let mark, size >= mark.offset, mark.offset == 0 || mark.head == head {
            let (data, used) = completeLines(current, from: mark.offset)
            return LedgerRead(lines: decodeLedger(data), mark: LedgerMark(offset: mark.offset + used, head: head))
        }
        let (old, _) = completeLines(previous, from: 0)
        let (data, used) = completeLines(current, from: 0)
        return LedgerRead(lines: decodeLedger(old) + decodeLedger(data), mark: LedgerMark(offset: used, head: head))
    }

    /// The file's identity: a hash of its first line, or of its first 4 KB
    /// when that line is longer. Empty while it has no whole first line yet.
    static func ledgerHead(_ url: URL) -> String {
        guard let h = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? h.close() }
        let bytes = (try? h.read(upToCount: 4096)) ?? Data()
        if let nl = bytes.firstIndex(of: 0x0A) { return sha256(bytes[bytes.startIndex..<nl]) }
        return bytes.count == 4096 ? sha256(bytes) : ""
    }

    /// The bytes from `offset` through the last newline, and how many that
    /// is. A line the ledger is still writing waits for the next pass.
    static func completeLines(_ url: URL, from offset: Int64) -> (Data, Int64) {
        guard let h = try? FileHandle(forReadingFrom: url) else { return (Data(), 0) }
        defer { try? h.close() }
        guard (try? h.seek(toOffset: UInt64(max(0, offset)))) != nil,
              let data = try? h.readToEnd(), let nl = data.lastIndex(of: 0x0A) else { return (Data(), 0) }
        let used = data[data.startIndex...nl]
        return (Data(used), Int64(used.count))
    }

    static func decodeLedger(_ data: Data) -> [ManagerLedger.Line] {
        let decoder = JSONDecoder()
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(ManagerLedger.Line.self, from: Data($0)) }
    }

    /// A ledger line as a note, or nil when it is not the developer's words.
    /// The text goes as the ledger holds it; only emptiness is judged.
    static func notePayload(_ line: ManagerLedger.Line) -> [String: Any]? {
        guard line.role == .user,
              !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var json: [String: Any] = [
            "source_key": "ledger:\(line.session ?? "-"):\(line.n)",
            "at": iso(Date(timeIntervalSince1970: line.t)),
            "source": "handsfree",
            "kind": line.kind.rawValue,
            "text": line.text,
        ]
        if let t = line.target, !t.isEmpty { json["agent_session"] = t }
        if let t = line.targetName, !t.isEmpty { json["agent_name"] = t }
        return json
    }

    // Dictations.

    /// One utterance with words, as the notes pass reads it.
    struct Dictation: Equatable {
        let id: String
        let createdAtMs: Int64
        let status: String
        let text: String
        let target: String?
    }

    /// How far back a pass looks again for dictations that changed.
    ///
    /// The forward cursor passes an utterance that has no words yet -- it is
    /// still being transcribed, or waiting for a retry -- as soon as a later
    /// one has words, and a status moves after the words arrive (ready, then
    /// confirmed). So every pass also re-reads the last day and resends what
    /// differs from what was sent. A transcription that lands later than a
    /// day never reaches the hub; the words are still in Recents.
    static let recheckWindowMs: Int64 = 24 * 3_600_000

    /// Forward from the cursor in batches, then the last day again.
    @discardableResult
    func mirrorDictations(_ report: inout Report, now: Date = Date()) async -> Bool {
        guard let store else { return true }
        let floor = Int64(now.timeIntervalSince1970 * 1000) - Self.recheckWindowMs
        var cursor = sync { state.notesDictation }
        var recent = sync { state.notesRecent ?? [:] }
        var named: [String: WaitingSession]? = nil
        var live: [String: LiveSession] = [:]
        let payloads: ([Dictation]) -> [[String: Any]] = { rows in
            if named == nil { named = self.knownSessions(); live = self.liveSessions() }
            return rows.map { d in
                let name = d.target.flatMap { t in
                    Self.displayName(session: named?[t], live: live[t], sessionId: t, callsign: nil)
                }
                return Self.notePayload(d, agentName: name)
            }
        }
        while true {
            guard let batch = try? Self.dictations(in: store, after: cursor, limit: Self.notesBatch),
                  !batch.isEmpty else { break }
            guard await postNotes(payloads(batch), &report) else { return false }
            cursor = DictationCursor(ms: batch.last!.createdAtMs, id: batch.last!.id)
            for d in batch where d.createdAtMs >= floor {
                recent[d.id] = RecentMark(ms: d.createdAtMs, hash: Self.dictationHash(d))
            }
            sync { state.notesDictation = cursor; state.notesRecent = recent }
            save()
            if batch.count < Self.notesBatch { break }
        }
        if let cursor, let rows = try? Self.dictations(in: store, since: floor, through: cursor) {
            let changed = Self.needsResend(rows, recent: recent)
            for start in stride(from: 0, to: changed.count, by: Self.notesBatch) {
                let batch = Array(changed[start..<min(start + Self.notesBatch, changed.count)])
                guard await postNotes(payloads(batch), &report) else { return false }
                for d in batch { recent[d.id] = RecentMark(ms: d.createdAtMs, hash: Self.dictationHash(d)) }
                sync { state.notesRecent = recent }
            }
        }
        sync { state.notesRecent = Self.pruned(recent, before: floor) }
        return true
    }

    static let dictationColumns = "id, createdAtMs, status, transcriptText, targetSessionId"
    static let hasWords = "transcriptText IS NOT NULL AND trim(transcriptText) != ''"

    /// Utterances with words after the cursor, oldest first.
    static func dictations(in store: QueueStore, after c: DictationCursor?, limit: Int) throws -> [Dictation] {
        try store.dbQueue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT \(dictationColumns) FROM utterances
                WHERE \(hasWords) AND (createdAtMs > ? OR (createdAtMs = ? AND id > ?))
                ORDER BY createdAtMs, id LIMIT ?
                """, arguments: [c?.ms ?? Int64.min, c?.ms ?? Int64.min, c?.id ?? "", limit]).map(dictation)
        }
    }

    /// Utterances with words from `ms` up to and including the cursor.
    static func dictations(in store: QueueStore, since ms: Int64, through c: DictationCursor) throws -> [Dictation] {
        try store.dbQueue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT \(dictationColumns) FROM utterances
                WHERE \(hasWords) AND createdAtMs >= ?
                  AND (createdAtMs < ? OR (createdAtMs = ? AND id <= ?))
                ORDER BY createdAtMs, id
                """, arguments: [ms, c.ms, c.ms, c.id]).map(dictation)
        }
    }

    private static func dictation(_ r: Row) -> Dictation {
        Dictation(id: r["id"], createdAtMs: r["createdAtMs"], status: r["status"],
                  text: r["transcriptText"], target: r["targetSessionId"])
    }

    /// A dictation as a note. `kind` is the utterance's status, so the page
    /// can say which ones never reached their agent.
    static func notePayload(_ d: Dictation, agentName: String?) -> [String: Any] {
        var json: [String: Any] = [
            "source_key": "dictation:\(d.id)",
            "at": iso(Date(timeIntervalSince1970: Double(d.createdAtMs) / 1000)),
            "source": "dictation",
            "kind": d.status,
            "text": d.text,
        ]
        if let t = d.target, !t.isEmpty { json["agent_session"] = t }
        if let n = agentName, !n.isEmpty { json["agent_name"] = n }
        return json
    }

    /// Everything about a dictation that the hub stores and the Mac can change.
    static func dictationHash(_ d: Dictation) -> String {
        sha256([d.text, d.status, d.target ?? ""].joined(separator: "\u{1F}"))
    }

    static func needsResend(_ rows: [Dictation], recent: [String: RecentMark]) -> [Dictation] {
        rows.filter { recent[$0.id]?.hash != dictationHash($0) }
    }

    static func pruned(_ recent: [String: RecentMark], before ms: Int64) -> [String: RecentMark] {
        recent.filter { $0.value.ms >= ms }
    }

    // MARK: - Folders

    /// The panel's project folders, so the hub's sidebar groups agents the
    /// way the grid does (ruled 29 Sep 2026, ruling-project-folders.md). The
    /// whole book whenever it changed; the hub replaces what it had. A hub
    /// too old to know the route (404) is skipped, not counted as a failure:
    /// the Mac can ship before the hub does.
    func mirrorFolders(_ report: inout Report, book: ProjectBook) async {
        let payload = Self.folderPayload(book)
        guard let bytes = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
        let hash = Self.sha256(bytes)
        guard sync({ state.foldersHash }) != hash else { return }
        do {
            let (status, _) = try await transport.post("api/ingest/folders", json: ["book": payload, "device": device])
            if status == 404 { return }
            guard status == 200 else { report.failed += 1; report.note = "folders: HTTP \(status)"; return }
            sync { state.foldersHash = hash }
        } catch { report.failed += 1; report.note = "folders: \(error.localizedDescription)" }
    }

    static func folderPayload(_ book: ProjectBook) -> [String: Any] {
        ["folders": book.folders.map { ["id": $0.id, "name": $0.name, "collapsed": $0.collapsed] as [String: Any] },
         "members": book.members]
    }

    // MARK: - Names

    /// Names are derived, never stored, and Claude Code re-titles a conversation
    /// as it goes; so every full run re-resolves every session the panel
    /// knows and sends the ones that changed.
    func mirrorNames(_ report: inout Report) async {
        let sessions = knownSessions()
        let live = liveSessions()
        let previous = sync { state.names }
        let changed = Self.changedNames(sessions: Array(sessions.values), live: live, previous: previous)
        guard !changed.isEmpty else { return }
        for chunk in stride(from: 0, to: changed.count, by: 200).map({ Array(changed[$0..<min($0 + 200, changed.count)]) }) {
            let names = chunk.map { ["session_id": $0.0, "title": $0.1] }
            do {
                let (status, body) = try await transport.post("api/ingest/names", json: ["names": names, "device": device])
                guard status == 200 else { report.failed += 1; report.note = "names: HTTP \(status)"; return }
                if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let n = obj["renamed"] as? Int { report.renamed += n }
                sync { for (s, t) in chunk { state.names[s] = t } }
            } catch { report.failed += 1; report.note = "names: \(error.localizedDescription)"; return }
        }
    }

    static func changedNames(sessions: [WaitingSession], live: [String: LiveSession],
                             previous: [String: String]) -> [(String, String)] {
        sessions.compactMap { s in
            // Same rule as the turns pass: a session the hub will never show
            // has no name worth sending.
            guard !isRobot(s) else { return nil }
            let title = GridAssembler.tabDisplayName(for: s, live: live[s.sessionId])
            guard !title.isEmpty, previous[s.sessionId] != title else { return nil }
            return (s.sessionId, title)
        }.sorted { $0.0 < $1.0 }
    }

    // MARK: - Heartbeat and state

    /// The heartbeat, and what the hub said back.
    ///
    /// This used to discard the status, which meant the one request that runs
    /// on every sweep could not tell anyone it had been refused: a revoked
    /// token recorded "ok: 0 documents, 0 turns" on the Setup row forever,
    /// because a 401 body and a 200 body are both just bytes to a caller that
    /// never looks. The status is the whole point of asking.
    @discardableResult
    func heartbeat(_ note: String) async -> Int {
        do {
            let (status, _) = try await transport.post(
                "api/heartbeat", json: ["device": device, "note": String(note.prefix(200))])
            let recorded = status == 200 ? note : Self.refusal(status)
            if status != 200 { Self.trace?("heartbeat: HTTP \(status)") }
            sync { state.lastHeartbeatAt = Date(); state.lastHeartbeatNote = recorded }
            return status
        } catch {
            Self.trace?("heartbeat: \(error.localizedDescription)")
            return 0
        }
    }

    /// What a refused sweep says on the Setup row. Never a bare status code:
    /// the row is read by somebody deciding whether their Mac is connected.
    static func refusal(_ status: Int) -> String {
        switch status {
        case 401: return "not connected: this Mac's key was revoked. Connect it again"
        case 403: return "refused by the hub"
        default:  return "the hub answered \(status)"
        }
    }

    /// For the Setup row: when this Mac last spoke to the hub, and what it said.
    public var lastHeartbeat: (at: Date, note: String)? {
        sync {
            guard let at = state.lastHeartbeatAt, let note = state.lastHeartbeatNote else { return nil }
            return (at, note)
        }
    }

    static func load(_ url: URL) -> State {
        guard let data = try? Data(contentsOf: url),
              let s = try? JSONDecoder().decode(State.self, from: data) else { return State() }
        return s
    }

    func save() {
        let snapshot = sync { state }
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: stateURL, options: .atomic)
    }
}
