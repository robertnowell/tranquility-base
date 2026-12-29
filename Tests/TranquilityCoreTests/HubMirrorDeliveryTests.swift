import XCTest
@testable import TranquilityCore

/// 29 Dec 2026: three reports sat on a Mac's disk for 23, 14 and 15 minutes
/// while their Open Report door showed a hub notice that the report had not
/// arrived. The link carried 16 KB a second, and every pass spent it on two
/// old pages, 13.1 and 11.9 MB, that the hub refused each time.
///
/// What these tests hold: a refused page is not sent again; the small things
/// go first and the new page before the old; a page's video and its download
/// leave it in parts; a failing upload tells its agent; and the door reads
/// the copy on this Mac while the hub has none.
final class HubMirrorDeliveryTests: XCTestCase {

    /// A hub with the real one's ceilings, a route for files, and a record
    /// of every call and its size.
    final class Hub: HubMirror.Transport, @unchecked Sendable {
        struct Call { let path: String; let json: [String: Any]; let bytes: Int }
        private let lock = NSLock()
        private var _calls: [Call] = []
        var calls: [Call] { lock.withLock { _calls } }
        var held: Set<String> = []
        var pageCeiling = 4 * 1024 * 1024
        var takesFiles = true
        var parts: [String: [Int: Data]] = [:]
        var files: [String: String] = [:]
        /// Throw for a call, to stand for a link that drops it.
        var drop: (@Sendable (String, [String: Any]) -> Error?)?
        /// Answer a call with this status and nothing else.
        var status: (@Sendable (String, [String: Any]) -> Int?)?

        /// The first bytes of the types the real hub serves as themselves
        /// (hq-app `lib/files.ts`). A fixture that is not its type gets 415
        /// here as it would there.
        static func looksLike(_ type: String, _ d: Data) -> Bool {
            func at(_ i: Int, _ xs: [UInt8]) -> Bool { d.count >= i + xs.count && Array(d[(d.startIndex + i)..<(d.startIndex + i + xs.count)]) == xs }
            switch type {
            case "image/png": return at(0, [0x89, 0x50, 0x4e, 0x47])
            case "image/jpeg": return at(0, [0xff, 0xd8, 0xff])
            case "image/webp": return at(0, Array("RIFF".utf8)) && at(8, Array("WEBP".utf8))
            case "video/webm", "audio/webm": return at(0, [0x1a, 0x45, 0xdf, 0xa3])
            case "audio/mpeg": return at(0, Array("ID3".utf8))
            default: return false
            }
        }
        static let shown: Set<String> = ["image/png", "image/jpeg", "image/webp", "video/webm", "audio/webm", "audio/mpeg"]

        func post(_ path: String, json: [String: Any]) async throws -> (status: Int, body: Data) {
            let size = (try? JSONSerialization.data(withJSONObject: json).count) ?? 0
            lock.withLock { _calls.append(Call(path: path, json: json, bytes: size)) }
            if let error = drop?(path, json) { throw error }
            func answer(_ status: Int, _ object: [String: Any]) -> (status: Int, body: Data) {
                (status, (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
            }
            if let forced = status?(path, json) { return answer(forced, ["error": "forced"]) }
            switch path {
            case "api/ingest/known":
                let hashes = (json["hashes"] as? [String]) ?? []
                let have = lock.withLock { held }
                return answer(200, ["known": hashes.filter { have.contains($0) }])
            case "api/ingest":
                let html = (json["html"] as? String) ?? ""
                if html.utf8.count > pageCeiling { return answer(413, ["error": "document over 4 MB"]) }
                lock.withLock { _ = held.insert(HubMirror.sha256(html)) }
                return answer(201, ["id": "doc"])
            case "api/ingest/assets":
                let sha = (json["sha256"] as? String) ?? "x"
                let type = (json["content_type"] as? String) ?? ""
                let data = Data(base64Encoded: (json["data_base64"] as? String) ?? "") ?? Data()
                guard ["image/png", "image/jpeg", "image/webp"].contains(type) else { return answer(415, ["error": "not an image type this bucket takes"]) }
                guard !data.isEmpty, data.count <= 3_500_000 else { return answer(413, ["error": "one image per call"]) }
                guard Self.looksLike(type, data) else { return answer(415, ["error": "the bytes are not the image type they claim"]) }
                return answer(200, ["url": "https://media.example.test/media/\(sha.prefix(16)).png"])
            case "api/ingest/files":
                guard takesFiles else { return answer(404, [:]) }
                let sha = (json["sha256"] as? String) ?? ""
                let count = (json["parts"] as? Int) ?? 0
                let type = (json["content_type"] as? String) ?? ""
                return lock.withLock {
                    if let url = files[sha] { return answer(200, ["url": url]) }
                    if let part = json["part"] as? Int, let data = Data(base64Encoded: (json["data_base64"] as? String) ?? "") {
                        guard part < count, data.count <= HubMirror.filePart else { return answer(400, ["error": "bad part"]) }
                        if part == 0, Self.shown.contains(type), !Self.looksLike(type, data) {
                            return answer(415, ["error": "the bytes are not the type they claim"])
                        }
                        parts[sha, default: [:]][part] = data
                    }
                    let have = parts[sha] ?? [:]
                    if json["complete"] as? Bool == true {
                        // The real hub answers what it has, with 200, until it has every part.
                        guard have.count == count else { return answer(200, ["have": have.keys.sorted()]) }
                        let whole = (0..<count).reduce(into: Data()) { $0.append(have[$1]!) }
                        guard whole.count == json["bytes"] as? Int, HubMirror.sha256(whole) == sha else {
                            return answer(400, ["error": "the parts are not the file"])
                        }
                        let url = "https://media.example.test/media/\(sha)\(Self.shown.contains(type) ? ".bin" : "/" + ((json["name"] as? String) ?? "file.bin"))"
                        files[sha] = url
                        return answer(200, ["url": url])
                    }
                    return answer(200, ["have": have.keys.sorted()])
                }
            default:
                return answer(200, [:])
            }
        }
        func count(_ path: String) -> Int { calls.filter { $0.path == path }.count }
        func slugs() -> [String] { calls.filter { $0.path == "api/ingest" }.compactMap { $0.json["slug"] as? String } }
        func page(_ slug: String) -> String? {
            calls.last { $0.path == "api/ingest" && $0.json["slug"] as? String == slug }?.json["html"] as? String
        }
    }

    /// A clock a test moves by hand.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var at = Date()
        var now: Date { lock.withLock { at } }
        func advance(_ seconds: TimeInterval) { lock.withLock { at = at.addingTimeInterval(seconds) } }
    }

    private var tmp: URL!
    private var support: URL!
    private let clock = Clock()
    private let session = "489b4804-8d64-4a91-a63c-5e493141c772"

    override func setUpWithError() throws {
        tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("hub-delivery-\(UUID().uuidString)", isDirectory: true)
        support = tmp.appendingPathComponent("support")
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("agents/\(session)"),
                                                withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    private func mirror(_ hub: HubMirror.Transport, store: QueueStore? = nil) -> HubMirror {
        let m = HubMirror(transport: hub, agentsRoot: tmp.appendingPathComponent("agents").path,
                          stateURL: tmp.appendingPathComponent("state.json"), device: "test-mac",
                          store: store, artifactRoot: support.path)
        m.liveSessions = { [:] }
        let clock = self.clock
        m.clock = { clock.now }
        return m
    }

    /// Write a page, `age` seconds old by the test's clock.
    @discardableResult
    private func write(_ name: String, _ html: String, age: TimeInterval = 0) -> String {
        let url = tmp.appendingPathComponent("agents/\(session)/\(name)")
        try! html.write(to: url, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.modificationDate: clock.now.addingTimeInterval(-age)],
                                               ofItemAtPath: url.path)
        return url.path
    }

    private func bytes(_ count: Int, seed: UInt8 = 1, head: [UInt8] = []) -> Data {
        Data(head) + Data((0..<(count - head.count)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
    }
    private let png: [UInt8] = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]
    private let webp: [UInt8] = Array("RIFF".utf8) + [0, 0, 0, 0] + Array("WEBP".utf8)
    private let webm: [UInt8] = [0x1a, 0x45, 0xdf, 0xa3]
    private let mp3: [UInt8] = Array("ID3".utf8)
    private func notes() -> [String: [String: Any]] {
        let file = support.appendingPathComponent("hub-refused/\(session).json")
        guard let data = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]]) ?? [:]
    }
    private func page(_ title: String, _ body: String) -> String {
        "<html><head><title>\(title)</title></head><body>\(body)</body></html>"
    }

    // MARK: - A refused page is not sent again

    func testARefusedPageIsSentOnceAndNotAgainUntilItChanges() async throws {
        let hub = Hub()
        hub.pageCeiling = 1_000
        write("big.html", page("Big", String(repeating: "x", count: 2_000)))
        let m = mirror(hub)
        let first = await m.run(docs: true, turns: false)
        XCTAssertEqual(first.failed, 1)
        XCTAssertTrue((notes()["big"]?["reason"] as? String ?? "").contains("HTTP 413"))
        XCTAssertEqual(notes()["big"]?["kind"] as? String, "refused")

        for _ in 0..<3 {
            let again = await m.run(docs: true, turns: false)
            XCTAssertEqual(again.failed, 0, "a refusal already heard is not a failed pass")
            XCTAssertEqual(again.refused, 1)
            XCTAssertEqual(again.note, "ok: 0 documents, 0 turns, 0 notes; 1 page(s) the hub will not take")
        }
        XCTAssertEqual(hub.count("api/ingest"), 1, "the same bytes went up once")
        XCTAssertEqual(hub.count("api/ingest/known"), 1, "and the hub was not asked about them again")

        // A new mirror on the same state file is the app after a restart.
        _ = await mirror(hub).run(docs: true, turns: false)
        XCTAssertEqual(hub.count("api/ingest"), 1, "the refusal is kept across a restart")

        write("big.html", page("Big", "short now"))
        let fixed = await mirror(hub).run(docs: true, turns: false)
        XCTAssertEqual(fixed.documents, 1, "new bytes are a new page")
        XCTAssertNil(notes()["big"], "taken: the note is gone")
        XCTAssertEqual(fixed.refused, 0)
    }

    func testARefusalIsAskedAgainAfterADayAndReportedOnce() async throws {
        let hub = Hub()
        hub.pageCeiling = 1_000
        write("big.html", page("Big", String(repeating: "x", count: 2_000)))
        let m = mirror(hub)
        _ = await m.run(docs: true, turns: false)
        let told = notes()["big"]?["at"] as? String
        clock.advance(23 * 3600)
        _ = await m.run(docs: true, turns: false)
        XCTAssertEqual(hub.count("api/ingest"), 1, "inside the day: not asked")
        clock.advance(2 * 3600)
        let asked = await m.run(docs: true, turns: false)
        XCTAssertEqual(hub.count("api/ingest"), 2, "after a day the hub is asked once more")
        XCTAssertEqual(asked.failed, 1)
        XCTAssertEqual(notes()["big"]?["at"] as? String, told, "the agent is not told the same thing twice")
        _ = await m.run(docs: true, turns: false)
        XCTAssertEqual(hub.count("api/ingest"), 2, "and then not for another day")

        hub.pageCeiling = 4 * 1024 * 1024
        clock.advance(25 * 3600)
        let taken = await m.run(docs: true, turns: false)
        XCTAssertEqual(taken.documents, 1, "a hub that changed its mind gets the page")
        XCTAssertNil(notes()["big"])
    }

    func testAPageOverTheHubsCeilingIsNeverPutOnTheWire() async throws {
        let hub = Hub()
        write("huge.html", page("Huge", String(repeating: "y", count: HubMirror.maxPage + 10)))
        write("small.html", page("Small", "hello"))
        let m = mirror(hub)
        let r = await m.run(docs: true, turns: false)
        XCTAssertEqual(hub.slugs(), ["small"], "only the page that fits was sent")
        XCTAssertEqual(r.documents, 1)
        XCTAssertTrue((notes()["huge"]?["reason"] as? String ?? "").contains("the hub takes 4 MB"))
        let largest = hub.calls.map(\.bytes).max() ?? 0
        XCTAssertLessThan(largest, 10_000, "no call carried the large page")
        let again = await m.run(docs: true, turns: false)
        XCTAssertEqual(again.refused, 1)
        XCTAssertEqual(again.failed, 0)
    }

    /// A page whose images could not be moved this time is not the page the
    /// hub will be asked to take once they move, so a refusal of it is not
    /// kept (1 Oct 2026, the gallery that was prepared again).
    func testARefusalOfAPageThatStillHasItsImagesIsNotKept() async throws {
        final class Refusing: HubMirror.Transport, @unchecked Sendable {
            func post(_ path: String, json: [String: Any]) async throws -> (status: Int, body: Data) {
                // The image is cut off by the link. The page, still whole, is refused.
                if path == "api/ingest/assets" { throw URLError(.networkConnectionLost) }
                return path == "api/ingest/known"
                    ? (200, try JSONSerialization.data(withJSONObject: ["known": []]))
                    : (413, Data())
            }
        }
        let inline = "data:image/webp;base64," + bytes(300_000, head: webp).base64EncodedString()
        write("gallery.html", page("G", "<img src=\"\(inline)\">"))
        _ = await mirror(Refusing()).run(docs: true, turns: false)
        let hub = Hub()
        let r = await mirror(hub).run(docs: true, turns: false)
        XCTAssertEqual(r.images, 1)
        XCTAssertEqual(r.documents, 1)
    }

    // MARK: - Small things first, new pages first

    func testTurnsGoBeforePagesAndTheNewestPageGoesFirst() async throws {
        let store = try QueueStore(url: tmp.appendingPathComponent("q.sqlite"))
        try store.saveBrief(SessionBrief(topic: "a new agent", happened: "started"),
                            sessionId: session, eventRowid: 1, provider: "test", callsign: nil)
        let hub = Hub()
        write("october.html", page("Old", "from october"), age: 70 * 86_400)
        write("november.html", page("Older", "from november"), age: 40 * 86_400)
        write("today.html", page("New", "just written"), age: 5)
        let r = await mirror(hub, store: store).run()
        XCTAssertEqual(r.turns, 1)
        XCTAssertEqual(hub.slugs(), ["today", "november", "october"])
        let order = hub.calls.map(\.path)
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: "api/ingest/turns")),
                          try XCTUnwrap(order.firstIndex(of: "api/ingest")),
                          "the hub knows the agent before it gets the agent's pages")
        XCTAssertEqual(order.last, "api/heartbeat")
    }

    func testAPageThatFailsDoesNotStopThePagesBehindIt() async throws {
        let hub = Hub()
        hub.drop = { path, json in
            path == "api/ingest" && json["slug"] as? String == "today" ? URLError(.timedOut) : nil
        }
        write("today.html", page("New", "just written"), age: 5)
        write("yesterday.html", page("Old", "from yesterday"), age: 86_400)
        let r = await mirror(hub).run(docs: true, turns: false)
        XCTAssertEqual(hub.slugs(), ["today", "yesterday"])
        XCTAssertEqual(r.documents, 1)
        XCTAssertEqual(r.failed, 1)
    }

    // MARK: - Files leave the page

    private func video(_ size: Int) -> (uri: String, data: Data) {
        let data = bytes(size, seed: 9, head: webm)
        return ("data:video/webm;base64," + data.base64EncodedString(), data)
    }

    func testAVideoLeavesThePageInPartsAndThePageFollows() async throws {
        let hub = Hub()
        let clip = video(5_000_000)
        let path = write("proof.html", page("Proof", "<video controls src=\"\(clip.uri)\"></video><p>after</p>"))
        let r = await mirror(hub).run(docs: true, turns: false)
        XCTAssertEqual(r.files, 1)
        XCTAssertEqual(r.documents, 1)
        XCTAssertEqual(r.failed, 0)

        let calls = hub.calls.filter { $0.path == "api/ingest/files" }
        XCTAssertEqual(calls.count, 5, "one question, three parts, one call to close")
        XCTAssertNil(calls[0].json["part"])
        XCTAssertEqual(calls[1...3].compactMap { $0.json["part"] as? Int }, [0, 1, 2])
        XCTAssertEqual(calls[4].json["complete"] as? Bool, true)
        XCTAssertEqual(calls[0].json["content_type"] as? String, "video/webm")
        XCTAssertEqual(calls[0].json["bytes"] as? Int, 5_000_000)
        XCTAssertLessThan(hub.calls.map(\.bytes).max() ?? 0, 4_000_000,
                          "every call is under the platform's body limit")
        XCTAssertEqual(hub.files[HubMirror.sha256(clip.data)] != nil, true, "the hub holds the whole file")

        let after = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertFalse(after.contains("data:video"))
        XCTAssertTrue(after.contains("<video controls src=\"https://media.example.test/media/"))
        XCTAssertTrue(after.contains("<p>after</p>"))
        XCTAssertEqual(hub.page("proof"), after, "the page that went up is the one on disk")

        let again = await mirror(hub).run(docs: true, turns: false)
        XCTAssertEqual(hub.count("api/ingest/files"), 5, "nothing is moved twice")
        XCTAssertEqual(again.documents, 0)
    }

    func testAnUploadThatWasCutOffResumesAtTheMissingPart() async throws {
        let hub = Hub()
        let clip = video(5_000_000)
        write("proof.html", page("Proof", "<video src=\"\(clip.uri)\"></video>"))
        hub.drop = { path, json in
            path == "api/ingest/files" && json["part"] as? Int == 1 ? URLError(.networkConnectionLost) : nil
        }
        let m = mirror(hub)
        let cut = await m.run(docs: true, turns: false)
        XCTAssertEqual(cut.failed, 1)
        XCTAssertEqual(cut.documents, 0, "a page is not sent with a hole in it")
        XCTAssertEqual(hub.count("api/ingest"), 0)
        XCTAssertTrue(notes().isEmpty, "a cut-off upload is not a refusal")

        hub.drop = nil
        let before = hub.calls.count
        let done = await m.run(docs: true, turns: false)
        XCTAssertEqual(done.documents, 1)
        let resumed = hub.calls[before...].filter { $0.path == "api/ingest/files" }
        XCTAssertEqual(resumed.compactMap { $0.json["part"] as? Int }, [1, 2], "part 0 was not sent again")
        XCTAssertEqual(hub.files[HubMirror.sha256(clip.data)] != nil, true)
    }

    func testADownloadLeavesWithItsNameAndThePagesOwnPartsStay() async throws {
        let hub = Hub()
        let patch = bytes(120_000, seed: 3)
        let font = bytes(70_000, seed: 5).base64EncodedString()
        let sheet = bytes(400, seed: 6).base64EncodedString()
        let html = """
        <html><head><title>Diff</title>
        <style>@font-face{font-family:"M";src:url(data:font/woff2;base64,\(font))}</style>
        <link rel="stylesheet" href="data:text/css;base64,\(sheet)">
        </head><body>
        <a class="dl" download="final.patch.gz" href="data:application/gzip;base64,\(patch.base64EncodedString())">The patch</a>
        <script src="data:text/javascript;base64,\(sheet)"></script>
        </body></html>
        """
        let path = write("diff.html", html)
        let r = await mirror(hub).run(docs: true, turns: false)
        XCTAssertEqual(r.files, 1)
        XCTAssertEqual(r.documents, 1)
        let first = try XCTUnwrap(hub.calls.first { $0.path == "api/ingest/files" })
        XCTAssertEqual(first.json["name"] as? String, "final.patch.gz")
        XCTAssertEqual(first.json["content_type"] as? String, "application/gzip")
        XCTAssertEqual(first.json["parts"] as? Int, 1)
        let after = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(after.contains("download=\"final.patch.gz\" href=\"https://media.example.test/media/"))
        XCTAssertTrue(after.contains("data:font/woff2;base64,"), "a font in a stylesheet stays")
        XCTAssertTrue(after.contains("href=\"data:text/css;base64,"), "a stylesheet stays")
        XCTAssertTrue(after.contains("src=\"data:text/javascript;base64,"), "a script stays")
    }

    func testAnImageTooLargeForOneCallGoesUpInParts() async throws {
        let hub = Hub()
        let image = bytes(HubMirror.maxImage + 1_000, seed: 4, head: png)
        write("shot.html", page("Shot", "<img src=\"data:image/png;base64,\(image.base64EncodedString())\">"))
        let r = await mirror(hub).run(docs: true, turns: false)
        XCTAssertEqual(hub.count("api/ingest/assets"), 0)
        XCTAssertEqual(r.files, 1)
        XCTAssertEqual(r.documents, 1)
    }

    func testAReportDoesNotWaitBehindAPageWithALargeFile() async throws {
        let hub = Hub()
        write("recording.html", page("Recording", "<video src=\"\(video(4_500_000).uri)\"></video>"), age: 1)
        write("report.html", page("Report", "the thing somebody wants to read"), age: 60)
        let inline = "data:image/png;base64," + bytes(50_000, head: png).base64EncodedString()
        write("screens.html", page("Screens", "<img src=\"\(inline)\">"), age: 120)
        _ = await mirror(hub).run(docs: true, turns: false)
        XCTAssertEqual(hub.slugs(), ["report", "screens", "recording"])
        let order = hub.calls.map(\.path)
        let report = try XCTUnwrap(hub.calls.firstIndex { $0.json["slug"] as? String == "screens" })
        XCTAssertLessThan(report, try XCTUnwrap(order.firstIndex(of: "api/ingest/files")),
                          "every page that goes in one call is on the hub before the first part of a large file")
    }

    // MARK: - A hub from before files

    func testAHubWithoutFilesStillTakesAPageThatFitsWhole() async throws {
        let hub = Hub()
        hub.takesFiles = false
        write("one.html", page("One", "<video src=\"\(video(300_000).uri)\"></video>"))
        write("two.html", page("Two", "<audio src=\"data:audio/mpeg;base64,\(bytes(200_000, seed: 2, head: mp3).base64EncodedString())\"></audio>"))
        let r = await mirror(hub).run(docs: true, turns: false)
        XCTAssertEqual(r.documents, 2)
        XCTAssertEqual(r.failed, 0)
        XCTAssertTrue(hub.page("one")?.contains("data:video/webm") ?? false, "sent as it was written")
        XCTAssertEqual(hub.count("api/ingest/files"), 1, "a hub that has no such route is asked once, not once a file")
    }

    func testAHubWithoutFilesRefusesALargePageOnceAndIsAskedAgainAfterAnHour() async throws {
        let hub = Hub()
        hub.takesFiles = false
        let path = write("proof.html", page("Proof", "<video src=\"\(video(5_000_000).uri)\"></video>"))
        let m = mirror(hub)
        let first = await m.run(docs: true, turns: false)
        XCTAssertEqual(first.failed, 1)
        XCTAssertEqual(hub.count("api/ingest"), 0, "5 MB never went on the wire")
        XCTAssertTrue((notes()["proof"]?["reason"] as? String ?? "").contains("does not take the files inside it"))
        let asked = hub.calls.filter { $0.path != "api/heartbeat" }.map(\.path)
        XCTAssertEqual(asked, ["api/ingest/files", "api/ingest/known"])
        for _ in 0..<3 { _ = await m.run(docs: true, turns: false) }
        XCTAssertEqual(hub.calls.filter { $0.path != "api/heartbeat" }.count, asked.count,
                       "three more passes sent a heartbeat each and nothing else")

        // The hub gains the route. The app that was told there is none asks
        // again after an hour, and the refusal stands no longer than that.
        hub.takesFiles = true
        clock.advance(50 * 60)
        _ = await m.run(docs: true, turns: false)
        XCTAssertEqual(hub.calls.filter { $0.path != "api/heartbeat" }.count, asked.count, "inside the hour: not asked")
        clock.advance(11 * 60)
        let later = await m.run(docs: true, turns: false)
        XCTAssertEqual(later.files, 1)
        XCTAssertEqual(later.documents, 1)
        XCTAssertFalse(try String(contentsOfFile: path, encoding: .utf8).contains("data:video"))
        XCTAssertNil(notes()["proof"])
    }

    // MARK: - A failing upload tells its agent

    func testAPageThatKeepsFailingTellsItsAgentAfterTenMinutes() async throws {
        let hub = Hub()
        hub.drop = { path, _ in path == "api/ingest" ? URLError(.timedOut) : nil }
        write("report.html", page("Report", "the findings"))
        let m = mirror(hub)
        _ = await m.run(docs: true, turns: false)
        clock.advance(5 * 60)
        _ = await m.run(docs: true, turns: false)
        XCTAssertTrue(notes().isEmpty, "five minutes of failing is not news yet")
        clock.advance(6 * 60)
        _ = await m.run(docs: true, turns: false)
        let note = try XCTUnwrap(notes()["report"])
        XCTAssertEqual(note["kind"] as? String, "waiting")
        XCTAssertEqual(note["told"] as? Bool, false)
        XCTAssertTrue((note["reason"] as? String ?? "").hasPrefix("not on the hub yet: "))
        let at = note["at"] as? String
        clock.advance(60)
        _ = await m.run(docs: true, turns: false)
        XCTAssertEqual(notes()["report"]?["at"] as? String, at, "said once")
        XCTAssertEqual(hub.count("api/ingest"), 4, "and it is tried on every pass, because the page is not at fault")

        hub.drop = nil
        let sent = await m.run(docs: true, turns: false)
        XCTAssertEqual(sent.documents, 1)
        XCTAssertNil(notes()["report"], "arrived: the note is gone")
    }

    func testAHubThatIsDownIsNotARefusal() async throws {
        final class Down: HubMirror.Transport, @unchecked Sendable {
            var asked = 0
            func post(_ path: String, json: [String: Any]) async throws -> (status: Int, body: Data) {
                if path == "api/ingest/known" { return (200, try JSONSerialization.data(withJSONObject: ["known": []])) }
                if path == "api/ingest" { asked += 1; return (503, Data()) }
                return (200, Data("{}".utf8))
            }
        }
        let hub = Down()
        write("report.html", page("Report", "the findings"))
        let m = mirror(hub)
        for _ in 0..<3 { _ = await m.run(docs: true, turns: false) }
        XCTAssertEqual(hub.asked, 3, "a hub that is down is asked again on every pass")
        XCTAssertTrue(notes().isEmpty)
    }

    // MARK: - State from before

    func testAStateFileFromBeforeRefusalsStillLoads() async throws {
        let hub = Hub()
        hub.pageCeiling = 1_000
        write("old.html", page("Old", "sent long ago"))
        write("big.html", page("Big", String(repeating: "x", count: 2_000)))
        _ = await mirror(hub).run(docs: true, turns: false)
        let stateURL = tmp.appendingPathComponent("state.json")
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as? [String: Any])
        let refused = try XCTUnwrap(state["refused"] as? [String: [String: Any]])
        XCTAssertEqual(refused.count, 1)
        XCTAssertNil(refused.values.first?["forMs"], "a refusal that stands a day is written as it was before")
        // The file as the app before this change wrote it: no such key.
        state.removeValue(forKey: "refused")
        try JSONSerialization.data(withJSONObject: state).write(to: stateURL)
        let before = hub.count("api/ingest")
        let r = await mirror(hub).run(docs: true, turns: false)
        XCTAssertEqual(r.documents, 0)
        XCTAssertEqual(hub.slugs().filter { $0 == "old" }.count, 1, "an old state file does not resend what it sent")
        XCTAssertEqual(hub.count("api/ingest"), before + 1, "and the page it knows no refusal for is asked about once")
    }

    func testARefusalDatedAfterNowDoesNotStand() {
        let now = Date()
        func refusal(_ ago: TimeInterval, forMs: Int64? = nil) -> HubMirror.State.Refusal {
            .init(reason: "r", atMs: Int64((now.timeIntervalSince1970 - ago) * 1000), forMs: forMs)
        }
        XCTAssertTrue(HubMirror.stands(refusal(60), now: now))
        XCTAssertTrue(HubMirror.stands(refusal(23 * 3600), now: now))
        XCTAssertFalse(HubMirror.stands(refusal(25 * 3600), now: now))
        XCTAssertFalse(HubMirror.stands(refusal(-3600), now: now), "written while the clock was an hour ahead")
        XCTAssertTrue(HubMirror.stands(refusal(50 * 60, forMs: 3_600_000), now: now))
        XCTAssertFalse(HubMirror.stands(refusal(61 * 60, forMs: 3_600_000), now: now))
        XCTAssertFalse(HubMirror.stands(nil, now: now))
    }

    // MARK: - The door

    func testTheDoorReadsThisMacsCopyWhileTheHubHasNone() async throws {
        let hub = Hub()
        let base = URL(string: "https://hub.example.test")!
        let root = tmp.appendingPathComponent("agents").path
        func door(_ path: String, _ m: HubMirror?) -> PageDestination {
            HubApp.destination(forReportPath: path, base: base, mirror: m, agentsRoot: root)
        }
        let path = write("report.html", page("Report", "the findings"), age: 5)
        let m = mirror(hub)
        XCTAssertFalse(m.holds(path: path))
        XCTAssertFalse(m.readHere(path: path), "written a moment ago on a working link: the hub will show it")

        hub.drop = { p, _ in p == "api/ingest" ? URLError(.timedOut) : nil }
        _ = await m.run(docs: true, turns: false)
        XCTAssertTrue(m.readHere(path: path), "the last pass failed: read it here")
        XCTAssertEqual(door(path, m), .file(path))

        hub.drop = nil
        _ = await m.run(docs: true, turns: false)
        XCTAssertTrue(m.holds(path: path))
        XCTAssertEqual(door(path, m), .hub(URL(string: "https://hub.example.test/open?session=\(session)&slug=report")!))

        try "<html><title>Report</title>changed</html>".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertFalse(m.holds(path: path), "the hub holds the page as it was, not as it is")

        let late = write("late.html", page("Late", "never picked up"), age: 120)
        XCTAssertTrue(m.readHere(path: late), "two minutes on disk and not on the hub is late")
        let draft = write("fresh.html", page("Fresh", "just now"), age: 2)
        XCTAssertFalse(m.readHere(path: draft))
        XCTAssertEqual(door(late, m), .file(late))
        XCTAssertEqual(door(late, nil), .hub(URL(string: "https://hub.example.test/open?session=\(session)&slug=late")!),
                       "a Mac with no mirror reads every page in the hub, as before")
        let own = tmp.appendingPathComponent("agents/\(session)/index.html").path
        try "<html>the agent's own hub</html>".write(toFile: own, atomically: true, encoding: .utf8)
        XCTAssertEqual(door(own, m), .hub(URL(string: "https://hub.example.test/open?session=\(session)")!),
                       "the agent's own hub is not a page the mirror sends")

        // The passes are failing and the file is gone: there is nothing here to read.
        hub.drop = { p, _ in p == "api/ingest" || p == "api/ingest/known" ? URLError(.timedOut) : nil }
        write("another.html", page("Another", "to make the pass fail"))
        _ = await m.run(docs: true, turns: false)
        let gone = tmp.appendingPathComponent("agents/\(session)/gone.html").path
        XCTAssertFalse(m.readHere(path: gone))
        XCTAssertEqual(door(gone, m), .hub(URL(string: "https://hub.example.test/open?session=\(session)&slug=gone")!))
    }

    func testTheResolverSendsAnAgentsOwnHubAndAnUnconnectedMacToTheHub() throws {
        let base = URL(string: "https://hub.example.test")!
        let home = NSString(string: "~/Documents/agents").expandingTildeInPath
        let page = "\(home)/\(session)/never-written-\(UUID().uuidString).html"
        guard case .hub = HubApp.destination(forReportPath: page, base: base, mirror: nil) else {
            return XCTFail("no mirror: every page under the tree is read in the hub, as before")
        }
        let m = mirror(Hub())
        guard case .hub = HubApp.destination(forReportPath: "\(home)/\(session)/index.html", base: base, mirror: m) else {
            return XCTFail("the agent's own hub is not a page the mirror sends")
        }
    }

    // MARK: - The page on disk is the agent's

    func testAPageWrittenAgainWhileItsFilesGoUpIsNotOverwritten() async throws {
        let hub = Hub()
        let clip = video(2_500_000)
        let path = write("proof.html", page("Proof", "<video src=\"\(clip.uri)\"></video><p>first words</p>"))
        let newer = page("Proof", "<video src=\"\(clip.uri)\"></video><p>second words</p>")
        // The agent writes the page again while the second part is on its way.
        hub.drop = { p, json in
            if p == "api/ingest/files", json["part"] as? Int == 1 {
                try? newer.write(toFile: path, atomically: true, encoding: .utf8)
            }
            return nil
        }
        let m = mirror(hub)
        let first = await m.run(docs: true, turns: false)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), newer, "the newer page is still on disk, untouched")
        XCTAssertEqual(first.documents, 0, "and the older text was not sent in its place")
        XCTAssertEqual(hub.count("api/ingest"), 0)

        hub.drop = nil
        let second = await m.run(docs: true, turns: false)
        XCTAssertEqual(second.documents, 1)
        let after = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(after.contains("<p>second words</p>") && !after.contains("data:video"))
        XCTAssertEqual(hub.page("proof"), after)
        XCTAssertEqual(hub.calls.filter { $0.path == "api/ingest/files" && $0.json["part"] != nil }.count, 2,
                       "the file went up once: the second pass was told its address")
    }

    func testAFileInALinkAndInAFrameLeavesTheLinkOnly() async throws {
        let hub = Hub()
        let inner = bytes(40_000, seed: 12).base64EncodedString()
        let frame = "<iframe src=\"data:text/html;base64,\(inner)\"></iframe>"
        let path = write("both.html", page("Both", frame + "<a download=\"inner.html\" href=\"data:text/html;base64,\(inner)\">save it</a>"))
        let r = await mirror(hub).run(docs: true, turns: false)
        XCTAssertEqual([r.files, r.documents], [1, 1])
        let after = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(after.contains(frame), "the frame still carries its own page")
        XCTAssertTrue(after.contains("<a download=\"inner.html\" href=\"https://media.example.test/media/"))
    }

    // MARK: - An answer that will be the same next time

    func testAnImageTheHubRefusesIsNotPostedOnEveryPass() async throws {
        let hub = Hub()
        // A JPEG that its address calls a PNG, in a page too large to go whole.
        let wrong = bytes(1_000_000, seed: 7, head: [0xff, 0xd8, 0xff])
        write("shots.html", page("Shots", "<img src=\"data:image/png;base64,\(wrong.base64EncodedString())\">"
                                 + String(repeating: "z", count: HubMirror.maxPage)))
        let m = mirror(hub)
        let first = await m.run(docs: true, turns: false)
        XCTAssertEqual(first.failed, 1)
        XCTAssertEqual(notes()["shots"]?["kind"] as? String, "refused", "the agent is told the page will not go, not that it is on its way")
        for _ in 0..<5 { clock.advance(20); _ = await m.run(docs: true, turns: false) }
        XCTAssertEqual(hub.count("api/ingest/assets"), 1, "the image was posted once in six passes")
        XCTAssertEqual(hub.count("api/ingest"), 0)
        clock.advance(3600)
        _ = await m.run(docs: true, turns: false)
        XCTAssertEqual(hub.count("api/ingest/assets"), 2, "and once more an hour later")
    }

    func testASmallPageWithAnImageTheHubRefusesGoesWholeOnce() async throws {
        let hub = Hub()
        let wrong = bytes(200_000, seed: 7, head: [0xff, 0xd8, 0xff])
        write("shot.html", page("Shot", "<img src=\"data:image/png;base64,\(wrong.base64EncodedString())\">"))
        let m = mirror(hub)
        let first = await m.run(docs: true, turns: false)
        XCTAssertEqual(first.documents, 1, "a page that fits is sent as it was written")
        XCTAssertEqual(first.failed, 0)
        for _ in 0..<3 { _ = await m.run(docs: true, turns: false) }
        XCTAssertEqual([hub.count("api/ingest/assets"), hub.count("api/ingest")], [1, 1])
    }

    func testAnImageNamedJpgIsSentAsJpeg() async throws {
        let hub = Hub()
        let shot = bytes(100_000, seed: 8, head: [0xff, 0xd8, 0xff])
        write("shot.html", page("Shot", "<img src=\"data:image/jpg;base64,\(shot.base64EncodedString())\">"))
        let r = await mirror(hub).run(docs: true, turns: false)
        XCTAssertEqual(hub.calls.first { $0.path == "api/ingest/assets" }?.json["content_type"] as? String, "image/jpeg")
        XCTAssertEqual([r.images, r.documents], [1, 1])
    }

    func testAPageRefusedWithFilesTheHubDoesNotTakeIsNotPostedAgain() async throws {
        let hub = Hub()
        hub.takesFiles = false
        hub.pageCeiling = 100_000
        write("proof.html", page("Proof", "<video src=\"\(video(300_000).uri)\"></video>"))
        let m = mirror(hub)
        for _ in 0..<4 { _ = await m.run(docs: true, turns: false) }
        XCTAssertEqual(hub.count("api/ingest"), 1, "a 413 for a page whose files will not move is kept")
    }

    // MARK: - A daily limit

    func testADailyLimitOnFilesIsNotAskedAgainForAnHour() async throws {
        let hub = Hub()
        let clip = video(5_000_000)
        write("proof.html", page("Proof", "<video src=\"\(clip.uri)\"></video>"))
        write("report.html", page("Report", "the findings"), age: 30)
        hub.status = { path, json in path == "api/ingest/files" && json["part"] as? Int == 1 ? 429 : nil }
        let m = mirror(hub)
        let first = await m.run(docs: true, turns: false)
        XCTAssertEqual(first.documents, 1, "the report does not wait for the limit")
        XCTAssertEqual(first.failed, 1)
        let sent = hub.calls.filter { $0.path == "api/ingest/files" }.count
        for _ in 0..<5 { clock.advance(20); _ = await m.run(docs: true, turns: false) }
        XCTAssertEqual(hub.calls.filter { $0.path == "api/ingest/files" }.count, sent,
                       "five passes later not one more call was made against the limit")
        XCTAssertEqual(hub.count("api/ingest"), 1)

        hub.status = nil
        clock.advance(3600)
        let later = await m.run(docs: true, turns: false)
        XCTAssertEqual([later.files, later.documents], [1, 1])
        let resumed = hub.calls.suffix(from: hub.calls.count - 6).filter { $0.path == "api/ingest/files" }
        XCTAssertEqual(resumed.compactMap { $0.json["part"] as? Int }, [1, 2], "part 0 was kept by the hub")
    }

    func testADailyLimitOnPagesIsNotAskedAgainForAnHour() async throws {
        let hub = Hub()
        hub.status = { path, _ in path == "api/ingest" ? 429 : nil }
        write("one.html", page("One", "first"), age: 10)
        write("two.html", page("Two", "second"), age: 20)
        let m = mirror(hub)
        let first = await m.run(docs: true, turns: false)
        XCTAssertEqual(hub.count("api/ingest"), 1, "the first 429 is the answer for the second page too")
        XCTAssertGreaterThan(first.failed, 0)
        for _ in 0..<5 { clock.advance(20); _ = await m.run(docs: true, turns: false) }
        XCTAssertEqual(hub.count("api/ingest"), 1)
        XCTAssertTrue(notes().isEmpty, "two minutes: nothing to tell yet")
        clock.advance(11 * 60)
        _ = await m.run(docs: true, turns: false)
        XCTAssertEqual(notes()["one"]?["kind"] as? String, "waiting")
        XCTAssertTrue((notes()["two"]?["reason"] as? String ?? "").contains("daily limit"))
        hub.status = nil
        clock.advance(3600)
        let later = await m.run(docs: true, turns: false)
        XCTAssertEqual(later.documents, 2)
        XCTAssertTrue(notes().isEmpty)
    }

    // MARK: - A large file gives way

    func testALargeFileGivesWayToAPassThatWasAskedFor() async throws {
        let hub = Hub()
        let clip = video(5_000_000)
        write("recording.html", page("Recording", "<video src=\"\(clip.uri)\"></video>"), age: 300)
        let m = mirror(hub)
        let root = tmp.appendingPathComponent("agents/\(session)")
        // While the first part is on its way an agent writes a report, and
        // the app's timer asks for the next pass.
        hub.drop = { [weak m] p, json in
            if p == "api/ingest/files", json["part"] as? Int == 0 {
                try? "<html><head><title>Report</title></head><body>new</body></html>"
                    .write(to: root.appendingPathComponent("report.html"), atomically: true, encoding: .utf8)
                Task { _ = await m?.run(docs: true, turns: false) }
                Thread.sleep(forTimeInterval: 0.3)
            }
            return nil
        }
        let first = await m.run(docs: true, turns: false)
        XCTAssertEqual(first.failed, 0, "giving way is not a failure")
        XCTAssertEqual(first.documents, 0)
        XCTAssertEqual(hub.calls.filter { $0.path == "api/ingest/files" }.compactMap { $0.json["part"] as? Int }, [0],
                       "one part went up, and the pass ended")
        // The pass that was asked for follows by itself.
        hub.drop = nil
        for _ in 0..<100 where hub.files[HubMirror.sha256(clip.data)] == nil || hub.page("recording") == nil {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let order = hub.calls.filter { $0.path == "api/ingest" || ($0.path == "api/ingest/files" && $0.json["part"] != nil) }
            .map { ($0.json["slug"] as? String) ?? "part \($0.json["part"] as? Int ?? -1)" }
        XCTAssertEqual(Array(order.prefix(3)), ["part 0", "report", "part 1"], "the report went up between two parts")
        XCTAssertNotNil(hub.page("recording"), "and the recording's page followed")
        XCTAssertTrue(notes().isEmpty)
    }

    // MARK: - A hub that cannot be reached

    func testAHubThatCannotBeReachedTellsTheAgentAfterTenMinutes() async throws {
        let hub = Hub()
        hub.drop = { _, _ in URLError(.cannotConnectToHost) }
        write("report.html", page("Report", "the findings"))
        let m = mirror(hub)
        _ = await m.run(docs: true, turns: false)
        clock.advance(11 * 60)
        _ = await m.run(docs: true, turns: false)
        XCTAssertEqual(notes()["report"]?["kind"] as? String, "waiting",
                       "the first call of a delivery failed, and the page still told its agent")
    }

    func testAPageTheHubStoredBeforeTheAnswerWasLostIsNotSentAgain() async throws {
        let hub = Hub()
        hub.takesFiles = false
        let html = page("Proof", "<video src=\"\(video(300_000).uri)\"></video>")
        write("proof.html", html)
        // The hub stores the page and the answer is lost on the way back.
        hub.drop = { p, _ in
            guard p == "api/ingest" else { return nil }
            hub.held.insert(HubMirror.sha256(html))
            return URLError(.timedOut)
        }
        let m = mirror(hub)
        _ = await m.run(docs: true, turns: false)
        XCTAssertEqual(hub.count("api/ingest"), 1)
        hub.drop = nil
        let second = await m.run(docs: true, turns: false)
        XCTAssertEqual(hub.count("api/ingest"), 1, "the hub said it holds the page, so 0.4 MB did not go up twice")
        XCTAssertEqual(second.failed, 0)
        XCTAssertTrue(m.holds(path: tmp.appendingPathComponent("agents/\(session)/proof.html").path))
    }
}
