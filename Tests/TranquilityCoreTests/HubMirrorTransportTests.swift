import XCTest
@testable import TranquilityCore

/// 29 Dec 2026: on a link that carried 2 to 16 KB a second, four passes gave
/// up on a 0.09 MB report after sixty seconds. A request's timeout counts
/// silence, and the system takes a small body whole and reports it sent, so
/// a small page on a slow link is silent for as long as it takes to arrive.
/// A body now earns silence by its size.
///
/// These open a socket on this machine, because the rule is about bytes
/// moving and nothing short of a socket has bytes that move.
final class HubMirrorTransportTests: XCTestCase {

    /// One connection, read at a chosen pace.
    final class Server: @unchecked Sendable {
        enum Pace {
            /// Read this many bytes, wait, and again, then answer.
            case slow(bytes: Int, every: TimeInterval)
            /// Read this many bytes and then nothing more.
            case stuck(after: Int)
            /// Read the whole request and never answer.
            case silent
        }
        let port: UInt16
        private let listener: Int32
        private let lock = NSLock()
        private var open: [Int32] = []
        private(set) var received = 0

        init(_ pace: Pace, status: Int = 200) throws {
            let sock = socket(AF_INET, SOCK_STREAM, 0)
            listener = sock
            guard sock >= 0 else { throw POSIXError(.EIO) }
            var yes: Int32 = 1
            setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            // A small receive buffer, inherited by the accepted socket, so the
            // sender is held to the pace of the reads.
            var small: Int32 = 16 * 1024
            setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &small, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard bound == 0, listen(sock, 4) == 0 else { throw POSIXError(.EADDRINUSE) }
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) }
            }
            port = UInt16(bigEndian: addr.sin_port)
            Thread.detachNewThread { [weak self] in
                while true {
                    let fd = accept(sock, nil, nil)
                    guard fd >= 0 else { return }
                    self?.lock.withLock { self?.open.append(fd) }
                    Thread.detachNewThread { self?.serve(fd, pace, status) }
                }
            }
        }

        private func serve(_ fd: Int32, _ pace: Pace, _ status: Int) {
            var buffer = [UInt8](repeating: 0, count: 256 * 1024)
            var head = Data()
            var expected: Int?
            var body = 0
            func read(upTo n: Int) -> Int {
                let got = recv(fd, &buffer, min(n, buffer.count), 0)
                guard got > 0 else { return 0 }
                lock.withLock { received += got }
                if expected == nil {
                    head.append(buffer, count: got)
                    if let end = head.range(of: Data("\r\n\r\n".utf8)) {
                        let text = String(decoding: head[..<end.lowerBound], as: UTF8.self).lowercased()
                        let line = text.components(separatedBy: "\r\n").first { $0.hasPrefix("content-length:") }
                        expected = Int(line?.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces) ?? "") ?? 0
                        body = head.count - end.upperBound
                    }
                } else { body += got }
                return got
            }
            var done: Bool { expected.map { body >= $0 } ?? false }
            switch pace {
            case .slow(let bytes, let every):
                while !done { if read(upTo: bytes) == 0 { return }; Thread.sleep(forTimeInterval: every) }
                let answer = "HTTP/1.1 \(status) OK\r\ncontent-type: application/json\r\ncontent-length: 11\r\nconnection: close\r\n\r\n{\"ok\":true}"
                _ = answer.withCString { send(fd, $0, strlen($0), 0) }
                shutdown(fd, SHUT_RDWR)
            case .stuck(let after):
                while lock.withLock({ received }) < after { if read(upTo: 16 * 1024) == 0 { return } }
            case .silent:
                while !done { if read(upTo: buffer.count) == 0 { return } }
            }
        }

        func stop() {
            close(listener)
            lock.withLock { open.forEach { close($0) }; open = [] }
        }
    }

    private func transport(_ server: Server, stall: TimeInterval, perKilobyte: TimeInterval = 0) -> HubMirror.URLSessionTransport {
        var t = HubMirror.URLSessionTransport(base: URL(string: "http://127.0.0.1:\(server.port)")!, token: "t",
                                              session: URLSession(configuration: .ephemeral))
        t.stall = stall
        t.quietPerKilobyte = perKilobyte
        return t
    }

    private func page(_ bytes: Int) -> [String: Any] { ["html": String(repeating: "x", count: bytes)] }

    func testAQuickRequestAnswersWithItsStatusAndBody() async throws {
        let server = try Server(.slow(bytes: 256 * 1024, every: 0), status: 201)
        defer { server.stop() }
        let (status, body) = try await transport(server, stall: 5).post("api/ingest", json: page(2_000))
        XCTAssertEqual(status, 201)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "{\"ok\":true}")
    }

    /// One base64 character in 64 is a slash. Escaped, as the default is,
    /// a 3.5 MB image was a 4.74 MB body, over what a request to the hub may be.
    func testASlashInABodyIsNotEscaped() async throws {
        let server = try Server(.slow(bytes: 64 * 1024, every: 0))
        defer { server.stop() }
        _ = try await transport(server, stall: 5).post("api/ingest/assets", json: ["data_base64": String(repeating: "/", count: 10_000)])
        XCTAssertGreaterThanOrEqual(server.received, 10_000)
        XCTAssertLessThan(server.received, 11_000, "ten thousand slashes are ten thousand bytes, not twenty thousand")
    }

    func testABodyEarnsSilenceByItsSize() {
        let t = HubMirror.URLSessionTransport(base: URL(string: "https://hub.example.test")!, token: "t")
        XCTAssertEqual(t.quiet(for: 0), 60)
        XCTAssertEqual(t.quiet(for: 90 * 1024), 150, "the report of 29 Dec: 150 s, where it had 60")
        XCTAssertEqual(t.quiet(for: 2_000_000), 360, "a part of a large file: the ceiling")
        XCTAssertEqual(t.quiet(for: 64_000_000), 360)
    }

    /// The report of 29 Dec, in small: a body the system takes whole, on a
    /// link slower than the old limit allowed for. 300 KB at 160 KB a second
    /// is about two seconds of silence, against a limit of one.
    func testASmallPageOnASlowLinkArrives() async throws {
        let server = try Server(.slow(bytes: 16 * 1024, every: 0.1))
        defer { server.stop() }
        let began = Date()
        let (status, _) = try await transport(server, stall: 1, perKilobyte: 0.02).post("api/ingest", json: page(300_000))
        XCTAssertEqual(status, 200)
        XCTAssertGreaterThan(Date().timeIntervalSince(began), 1.2, "it took longer than the old limit, and arrived")
        XCTAssertGreaterThanOrEqual(server.received, 300_000)
    }

    /// The same page, the same link, the limit as it was: one length of
    /// silence for every body.
    func testTheSameSmallPageWasGivenUpUnderOneLimitForEveryBody() async throws {
        let server = try Server(.slow(bytes: 16 * 1024, every: 0.1))
        defer { server.stop() }
        do {
            _ = try await transport(server, stall: 1, perKilobyte: 0).post("api/ingest", json: page(300_000))
            XCTFail("one second was enough; the premise of this change is wrong")
        } catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
    }

    /// A large body is not silent while the system keeps taking more of it,
    /// so it runs for many times its limit. Its end is silent, and earns it.
    func testALargeUploadThatKeepsMovingRunsPastItsLimit() async throws {
        let server = try Server(.slow(bytes: 128 * 1024, every: 0.1))
        defer { server.stop() }
        let began = Date()
        let (status, _) = try await transport(server, stall: 1, perKilobyte: 0.001).post("api/ingest/files", json: page(6_000_000))
        XCTAssertEqual(status, 200)
        XCTAssertGreaterThan(Date().timeIntervalSince(began), 3.0)
    }

    func testAnUploadThatStopsMovingIsGivenUp() async throws {
        let server = try Server(.stuck(after: 200_000))
        defer { server.stop() }
        let began = Date()
        do {
            _ = try await transport(server, stall: 1).post("api/ingest", json: page(8_000_000))
            XCTFail("a connection that takes no bytes is not a slow one")
        } catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
        XCTAssertLessThan(Date().timeIntervalSince(began), 8)
    }

    func testAHubThatNeverAnswersIsGivenUp() async throws {
        let server = try Server(.silent)
        defer { server.stop() }
        let began = Date()
        do {
            _ = try await transport(server, stall: 1).post("api/heartbeat", json: ["device": "test-mac"])
            XCTFail("no answer is not an answer")
        } catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
        XCTAssertLessThan(Date().timeIntervalSince(began), 6)
    }
}
