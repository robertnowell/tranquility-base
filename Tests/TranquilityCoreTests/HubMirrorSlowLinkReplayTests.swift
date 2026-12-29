import XCTest
@testable import TranquilityCore

/// 29 Dec 2026, replayed with the pages as they were.
///
/// A Mac held two old pages the hub always refused: one of 13.1 MB whose
/// whole weight was a screen recording, and one of 11.9 MB whose weight was
/// a patch offered as a download. An agent started, took its first turn and
/// wrote a report of 0.09 MB. The link carried 16 KB a second. The report
/// reached the hub 14 minutes later, and for those minutes its Open Report
/// door said that nothing from the agent had reached the hub.
///
/// The measure is what goes on the wire before the report does, and what
/// every later pass costs. The replay prints both, so the same file run
/// against the code before the change gives the numbers it replaced.
final class HubMirrorSlowLinkReplayTests: XCTestCase {

    /// The hub's rules as they are: 4 MB a page, and files taken in parts.
    final class Hub: HubMirror.Transport, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [(path: String, slug: String?, bytes: Int, status: Int)] = []
        var calls: [(path: String, slug: String?, bytes: Int, status: Int)] { lock.withLock { _calls } }
        private var parts: [String: [Int: Data]] = [:]
        private var files: [String: String] = [:]
        private var pages: [String: String] = [:]
        func holds(_ slug: String) -> String? { lock.withLock { pages[slug] } }

        func post(_ path: String, json: [String: Any]) async throws -> (status: Int, body: Data) {
            let size = (try? JSONSerialization.data(withJSONObject: json).count) ?? 0
            let (status, object) = lock.withLock { answer(path, json) }
            lock.withLock { _calls.append((path, json["slug"] as? String, size, status)) }
            return (status, (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
        }

        private func answer(_ path: String, _ json: [String: Any]) -> (Int, [String: Any]) {
            switch path {
            case "api/ingest/known": return (200, ["known": [String]()])
            case "api/ingest":
                let html = (json["html"] as? String) ?? ""
                guard html.utf8.count <= 4 * 1024 * 1024 else { return (413, ["error": "document over 4 MB"]) }
                pages[(json["slug"] as? String) ?? ""] = html
                return (201, ["id": "doc"])
            case "api/ingest/assets":
                return (200, ["url": "https://media.example.test/media/\(((json["sha256"] as? String) ?? "x").prefix(16)).png"])
            case "api/ingest/files":
                let sha = (json["sha256"] as? String) ?? ""
                let count = (json["parts"] as? Int) ?? 0
                if let url = files[sha] { return (200, ["url": url]) }
                if let part = json["part"] as? Int, let data = Data(base64Encoded: (json["data_base64"] as? String) ?? "") {
                    parts[sha, default: [:]][part] = data
                }
                let have = parts[sha] ?? [:]
                if json["complete"] as? Bool == true, have.count == count {
                    let whole = (0..<count).reduce(into: Data()) { $0.append(have[$1]!) }
                    guard HubMirror.sha256(whole) == sha else { return (400, ["error": "the parts are not the file"]) }
                    files[sha] = "https://media.example.test/media/\(sha.prefix(16)).bin"
                    return (200, ["url": files[sha]!])
                }
                return (200, ["have": have.keys.sorted()])
            default: return (200, [:])
            }
        }
    }

    private var tmp: URL!
    private let session = "0a11c0de-0000-4000-8000-00000000a001"
    private let older = "0a11c0de-0000-4000-8000-00000000a002"

    override func setUpWithError() throws {
        tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("hub-replay-\(UUID().uuidString)", isDirectory: true)
        for s in [session, older] {
            try FileManager.default.createDirectory(at: tmp.appendingPathComponent("agents/\(s)"),
                                                    withIntermediateDirectories: true)
        }
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    private func base64(_ bytes: Int, seed: Int) -> String {
        Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 131 &+ seed) }).base64EncodedString()
    }

    private func write(_ session: String, _ name: String, _ html: String, daysOld: Double) throws {
        let url = tmp.appendingPathComponent("agents/\(session)/\(name)")
        try html.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-daysOld * 86_400)], ofItemAtPath: url.path)
    }

    func testTheReportOf29DecGoesFirstAndTheOldPagesStopCosting() async throws {
        let font = "<style>@font-face{font-family:\"Mono\";src:url(data:font/woff2;base64,\(base64(52_000, seed: 1)))}</style>"
        // 15 Oct: a page of 0.02 MB that carries a 13.0 MB screen recording.
        try write(older, "recording-proof.html",
                  "<html><head><title>Proof</title>\(font)</head><body><p>\(String(repeating: "proof ", count: 3_000))</p>"
                  + "<video controls src=\"data:video/webm;base64,\(base64(9_750_000, seed: 2))\"></video></body></html>",
                  daysOld: 75)
        // 10 Nov: a page of 0.72 MB that offers a 10.0 MB patch, and 22 small ones, as downloads.
        let small = (0..<22).map { "<a download=\"part-\($0).patch\" href=\"data:text/plain;base64,\(base64(28_000, seed: 10 + $0))\">part \($0)</a>" }.joined()
        try write(older, "final-diff.html",
                  "<html><head><title>Diff</title>\(font)</head><body><pre>\(String(repeating: "+ line\n", count: 100_000))</pre>"
                  + "<a download=\"final.patch.gz\" href=\"data:application/gzip;base64,\(base64(7_470_000, seed: 3))\">The patch</a>\(small)</body></html>",
                  daysOld: 49)
        // 29 Dec: the report, 0.09 MB, and the agent's first turn.
        try write(session, "root-cause-report.html",
                  "<html><head><title>Root-cause report</title>\(font)</head><body>\(String(repeating: "finding ", count: 2_400))</body></html>",
                  daysOld: 0)
        let store = try QueueStore(url: tmp.appendingPathComponent("q.sqlite"))
        try store.saveBrief(SessionBrief(topic: "status", happened: "started"),
                            sessionId: session, eventRowid: 1, provider: "test", callsign: nil)

        let hub = Hub()
        let mirror = HubMirror(transport: hub, agentsRoot: tmp.appendingPathComponent("agents").path,
                               stateURL: tmp.appendingPathComponent("state.json"), device: "test-mac",
                               store: store, artifactRoot: tmp.appendingPathComponent("support").path)
        mirror.liveSessions = { [:] }

        var passes: [Int] = []
        for _ in 0..<3 {
            let before = hub.calls.count
            _ = await mirror.run()
            passes.append(hub.calls[before...].reduce(0) { $0 + $1.bytes })
        }
        let calls = hub.calls
        let report = try XCTUnwrap(calls.firstIndex { $0.slug == "root-cause-report" })
        let turn = try XCTUnwrap(calls.firstIndex { $0.path == "api/ingest/turns" })
        let ahead = calls[..<report].reduce(0) { $0 + $1.bytes }
        let refusals = calls.filter { $0.status == 413 }.count
        func mb(_ n: Int) -> String { String(format: "%.2f MB", Double(n) / 1_000_000) }
        // At the 16 KB a second measured on 29 Dec.
        func seconds(_ n: Int) -> String { String(format: "%.0f s", Double(n) / 16_000) }
        print("""
        REPLAY 29 Dec  before the report: \(mb(ahead)) on the wire (\(seconds(ahead)) at 16 KB/s), \(report) call(s)
        REPLAY 29 Dec  the agent's turn is call \(turn), the report is call \(report)
        REPLAY 29 Dec  bytes a pass: \(passes.map(mb).joined(separator: ", ")); refusals in three passes: \(refusals)
        REPLAY 29 Dec  on the hub: report \(hub.holds("root-cause-report") != nil), recording \(hub.holds("recording-proof") != nil), diff \(hub.holds("final-diff") != nil)
        """)

        XCTAssertLessThan(turn, report, "the hub knows the agent before it is asked for the agent's report")
        XCTAssertLessThan(ahead, 100_000, "nothing large stands in front of the report")
        XCTAssertEqual(refusals, 0, "no page is sent to be refused")
        XCTAssertLessThan(passes[2], 2_000, "a pass with nothing new sends a heartbeat and no page")
        XCTAssertNotNil(hub.holds("root-cause-report"))
        let recording = try XCTUnwrap(hub.holds("recording-proof"), "the page with the recording is on the hub")
        XCTAssertFalse(recording.contains("data:video"))
        XCTAssertLessThan(recording.utf8.count, 200_000)
        let diff = try XCTUnwrap(hub.holds("final-diff"), "the page with the patch is on the hub")
        XCTAssertFalse(diff.contains("data:application/gzip"))
        XCTAssertTrue(diff.contains("download=\"final.patch.gz\" href=\"https://media.example.test/media/"))
    }
}
