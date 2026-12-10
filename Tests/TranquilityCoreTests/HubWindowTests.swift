import XCTest
import WebKit
import PDFKit
@testable import TranquilityCore

@MainActor
final class HubWindowTests: XCTestCase {
    private func hub() -> HubWindow {
        let h = HubWindow(base: { URL(string: "https://hq.example.test") })
        h.activates = false
        h.dataStore = .nonPersistent()
        return h
    }

    /// A fresh install has no hq.json yet, and pairing must still open in the
    /// window, or its sign-in lands in the browser and the app and the hub are
    /// two logins (29 Sep).
    func testWithNoConfiguredHubThePairingPageStillOpensInTheWindow() {
        let h = HubWindow(base: { HubApp.defaultBaseURL })
        XCTAssertTrue(h.isHub(URL(string: "https://hq.tranquilitybase.dev/connect?code=x&device=y")!))
    }

    /// "Open Image in New Window" on an image the page carries inline (29 Sep):
    /// the app decodes it; a data: page is never loaded.
    func testAnInlineImageIsDecodedHereAndADataPageIsNotLoaded() {
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
        let image = HubWindow.inlineImage(URL(string: "data:image/png;base64,\(png)")!)
        XCTAssertEqual(image?.size.width, 1)
        XCTAssertNil(HubWindow.inlineImage(URL(string: "data:text/html;base64,PGgxPng8L2gxPg==")!))
        XCTAssertEqual(hub().route(URL(string: "data:text/html,<h1>x</h1>")!, mainFrame: true, clicked: false), .cancel)
    }

    func testTheLogNeverCarriesASignInTicket() {
        let d = HubWindow.describe(URL(string: "https://hq.example.test/sign-in?__clerk_ticket=secret")!)
        XCTAssertEqual(d, "https://hq.example.test/sign-in")
    }

    /// One sign-in (29 Sep): the app follows the hub window's session.
    func testSigningOutInTheHubSignsTheAppOutOnceAndAFirstLoadDoesNot() {
        let h = hub()
        var outs = 0, ins: [String] = []
        h.onSignedOut = { outs += 1 }
        h.onSignedIn = { ins.append($0) }
        h.hubSaid(user: nil)            // opened on the sign-in page: not a sign-out
        XCTAssertEqual(outs, 0)
        h.hubSaid(user: "user_1")       // signed in here
        XCTAssertEqual(ins, ["user_1"])
        h.hubSaid(user: "user_1")       // the next page says the same: nothing
        XCTAssertEqual(ins, ["user_1"])
        h.hubSaid(user: nil)            // signed out
        h.hubSaid(user: nil)            // and the sign-in page it lands on
        XCTAssertEqual(outs, 1)
    }

    /// One account (30 Sep): a window that finds nobody signed in asks the
    /// app for a ticket, but never right after a sign-out, and not in a loop.
    func testNobodySignedInAsksForATicketButASignOutDoesNot() async {
        let h = hub()
        var asked = 0
        h.silentSignIn = { _ in asked += 1; return nil }
        h.hubSaid(user: nil)            // opened with an empty web store
        await Task.yield(); await Task.yield()
        XCTAssertEqual(asked, 1)
        h.hubSaid(user: "user_1")       // signed in
        h.hubSaid(user: nil)            // then signed out: stays out
        await Task.yield(); await Task.yield()
        XCTAssertEqual(asked, 1)

        let fresh = hub()
        var tries = 0
        fresh.silentSignIn = { _ in tries += 1; return nil }
        fresh.hubSaid(user: nil)
        fresh.hubSaid(user: "x"); fresh.hubSaid(user: nil); fresh.hubSaid(user: nil)
        await Task.yield(); await Task.yield()
        XCTAssertEqual(tries, 1, "a failed ticket is not retried within the minute")
    }

    func testAWindowThatOpensSignedInIsASignInNotASignOut() {
        let h = hub()
        var outs = 0, ins = 0
        h.onSignedOut = { outs += 1 }
        h.onSignedIn = { _ in ins += 1 }
        h.hubSaid(user: "user_1")
        XCTAssertEqual(outs, 0)
        XCTAssertEqual(ins, 1)
    }

    /// A report an agent opens never moves an open window (ruled 29 Sep), and
    /// never takes the keys when it opens a closed one (30 Oct).
    func testAnOfferedReportOpensAClosedWindowAndLeavesAnOpenOneAlone() {
        let h = hub()
        XCTAssertFalse(h.offer(URL(string: "https://elsewhere.test/x")!), "not the hub: the caller's")
        XCTAssertTrue(h.offer(URL(string: "https://hq.example.test/d/first")!))
        XCTAssertEqual(h.lastShown?.path, "/d/first")
        XCTAssertEqual(h.window?.isVisible, true, "a closed window opens on the report")
        XCTAssertNotEqual(h.window?.isKeyWindow, true, "an agent's report never takes focus")
        h.window?.orderFront(nil)
        XCTAssertTrue(h.offer(URL(string: "https://hq.example.test/d/second")!))
        XCTAssertNotEqual(h.lastShown?.path, "/d/second", "an open window stays on its page")
    }

    /// The Dock tile brings the window the person has forward, on its own
    /// page, and opens nothing when there is none (30 Oct).
    func testTheDockTileBringsAnExistingWindowForwardAndOpensNone() {
        let h = hub()
        h.bringForward()
        XCTAssertNil(h.window, "no window: the tile opens nothing")
        XCTAssertTrue(h.offer(URL(string: "https://hq.example.test/d/first")!))
        h.bringForward()
        XCTAssertEqual(h.lastShown?.path, "/d/first", "the page it showed stays")
        XCTAssertEqual(h.window?.isVisible, true)
    }

    func testTheHubAndItsOwnSubdomainsAreTheHub() {
        let h = hub()
        XCTAssertTrue(h.isHub(URL(string: "https://hq.example.test/d/x")!))
        XCTAssertTrue(h.isHub(URL(string: "https://clerk.hq.example.test/v1/client")!))
        for other in ["https://hq.example.test.evil.example/", "http://hq.example.test/",
                      "https://example.test/", "file:///etc/passwd"] {
            XCTAssertFalse(h.isHub(URL(string: other)!), other)
        }
    }

    func testOnlyTheHubOpensInTheWindow() {
        let h = hub()
        XCTAssertFalse(h.show(URL(string: "https://example.com/d/x")!))
        XCTAssertNil(h.window)
        XCTAssertTrue(h.show(URL(string: "https://hq.example.test/open?session=abc")!))
        XCTAssertNotNil(h.window)
    }

    func testLinksOffTheHubGoToTheBrowserOnlyWhenClicked() {
        let h = hub()
        var opened: [URL] = []
        h.openExternally = { opened.append($0) }
        let out = URL(string: "https://example.com/elsewhere")!
        XCTAssertEqual(h.route(URL(string: "https://hq.example.test/a/1")!, mainFrame: true, clicked: true), .allow)
        XCTAssertEqual(h.route(out, mainFrame: true, clicked: false), .cancel)
        XCTAssertTrue(opened.isEmpty, "a script's own navigation goes nowhere")
        XCTAssertEqual(h.route(out, mainFrame: true, clicked: true), .cancel)
        XCTAssertEqual(opened, [out])
        let discuss = URL(string: "tranquilitybase://discuss?session=abc")!
        XCTAssertEqual(h.route(discuss, mainFrame: true, clicked: false), .cancel)
        XCTAssertEqual(opened.last, discuss, "Discuss reaches the app")
        XCTAssertEqual(h.route(out, mainFrame: false, clicked: false), .allow, "a frame's own loads (an embed) stay")
    }

    /// hf-o8t.11: a link clicked inside a document navigated the document's
    /// frame to an outside site, inside the Hub window.
    func testALinkClickedInADocumentLeavesForTheBrowser() {
        let h = hub()
        var opened: [URL] = []
        h.openExternally = { opened.append($0) }
        let out = URL(string: "https://example.com/elsewhere")!
        XCTAssertEqual(h.route(out, mainFrame: false, clicked: true), .cancel)
        XCTAssertEqual(opened, [out])
        XCTAssertEqual(h.route(URL(string: "https://hq.example.test/open?session=a&slug=b")!,
                               mainFrame: false, clicked: true), .allow, "a hub link stays in place")
        XCTAssertEqual(h.route(URL(string: "about:srcdoc")!, mainFrame: false, clicked: false), .allow)
        XCTAssertEqual(opened.count, 1)
    }
}

/// The window on the real hub, signed in, rendered, and written to a PNG.
/// Opt-in: TB_HUB_LIVE is an address to open (a one-time sign-in link works),
/// TB_HUB_SHOT where to write the picture. A throwaway store: nothing persists.
@MainActor
final class HubWindowLiveTests: XCTestCase {
    func testTheWindowShowsTheWebHub() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env["TB_HUB_LIVE"], let url = URL(string: raw) else {
            throw XCTSkip("set TB_HUB_LIVE to run")
        }
        let h = HubWindow()
        h.activates = false
        h.dataStore = .nonPersistent()
        XCTAssertTrue(h.show(url))
        let then = env["TB_HUB_THEN"].flatMap(URL.init(string:))
        var went = false
        for _ in 0..<200 {
            try await Task.sleep(nanoseconds: 100_000_000)
            let path = h.webView?.url?.path ?? ""
            if let then, !went, !path.hasPrefix("/sign-in"), h.webView?.isLoading == false {
                went = true
                h.webView?.load(URLRequest(url: then))
                continue
            }
            if (then == nil || went), h.webView?.isLoading == false, !path.hasPrefix("/sign-in") { break }
        }
        try await Task.sleep(nanoseconds: 4_000_000_000)
        XCTAssertFalse(h.webView?.url?.path.hasPrefix("/sign-in") ?? true, "signed in: \(h.webView?.url?.absoluteString ?? "")")
        if let path = env["TB_HUB_SHOT"], let web = h.webView {
            let image = try await web.takeSnapshot(configuration: WKSnapshotConfiguration())
            let png = NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
            try png.write(to: URL(fileURLWithPath: path))
        }
    }
}

final class HubDoorLinkTests: XCTestCase {
    func testTheHubLinkCarriesItsAddress() {
        let page = "https://hq.example.test/open?session=abc&slug=plan"
        let link = URL(string: "tranquilitybase://hub?url=" + page.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)!
        guard case let .hub(url) = DeepLink.parse(link) else { return XCTFail("not a hub link") }
        XCTAssertEqual(url?.absoluteString, page)
        guard case let .hub(none) = DeepLink.parse(URL(string: "tranquilitybase://hub")!) else { return XCTFail() }
        XCTAssertNil(none)
    }

}

/// One code (29 Sep): the app presses its own Connect.
@MainActor
final class HubWindowSelfConnectTests: XCTestCase {
    private func hub() -> HubWindow {
        let h = HubWindow(base: { URL(string: "https://hq.example.test") })
        h.activates = false
        h.dataStore = .nonPersistent()
        return h
    }


    /// The app opened its own Connect page with a code it invented: the
    /// window recognises it and approves without a phrase to compare.
    func testTheAppsOwnConnectPageIsRecognised() {
        let h = hub()
        h.ownConnectCode = { "own-code_1" }
        let url = URL(string: "https://hq.example.test/connect?code=own-code_1&device=robaroni-mac")!
        XCTAssertEqual(h.selfConnectCode(url), "own-code_1")
    }

    /// The attack the phrase exists for: a stranger's link carries THEIR code.
    /// It must reach the phrase screen, never an automatic Connect.
    func testALinkWithSomebodyElsesCodeIsNeverApprovedAutomatically() {
        let h = hub()
        h.ownConnectCode = { "own-code_1" }
        XCTAssertNil(h.selfConnectCode(URL(string: "https://hq.example.test/connect?code=strangers&device=x")!))
    }

    /// Nothing in flight: every Connect page is a person's decision.
    func testWithNoPairingInFlightNothingIsApproved() {
        let h = hub()
        XCTAssertNil(h.selfConnectCode(URL(string: "https://hq.example.test/connect?code=own-code_1")!))
        h.ownConnectCode = { "" }
        XCTAssertNil(h.selfConnectCode(URL(string: "https://hq.example.test/connect?code=")!))
    }

    /// Only the hub's own Connect page: the same code on another host, or on
    /// another path of the hub, is not it.
    func testOnlyTheHubsConnectPathCounts() {
        let h = hub()
        h.ownConnectCode = { "own-code_1" }
        XCTAssertNil(h.selfConnectCode(URL(string: "https://evil.example/connect?code=own-code_1")!))
        XCTAssertNil(h.selfConnectCode(URL(string: "https://hq.example.test/d/x?code=own-code_1")!))
    }
}

/// The same rule in a real WebKit view: a link clicked inside a frame, the
/// way a document sits inside the hub's page.
@MainActor
final class HubWindowFrameLinkTests: XCTestCase {
    func testAClickInsideAFrameOpensTheBrowserAndLeavesTheFrame() async throws {
        let h = HubWindow(base: { URL(string: "https://hq.example.test") })
        h.activates = false
        h.dataStore = .nonPersistent()
        var opened: [URL] = []
        h.openExternally = { opened.append($0) }
        XCTAssertTrue(h.show(URL(string: "https://hq.example.test/")!))
        let web = try XCTUnwrap(h.webView)
        let page = """
        <html><body><iframe id=doc srcdoc="<a id=l href='https://example.com/elsewhere'>out</a>"></iframe></body></html>
        """
        web.loadHTMLString(page, baseURL: URL(string: "https://hq.example.test/d/1"))
        // Wait on CONDITIONS, not on fixed sleeps: on a loaded CI runner the
        // frame was not ready after 0.5s, or the click's navigation had not
        // reached the delegate after 1s, and main went red (30 Sep 2026).
        func until(_ seconds: Double, _ ready: () async -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline, !(await ready()) {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        try await until(10) {
            (try? await web.evaluateJavaScript(
                "!!document.getElementById('doc').contentDocument.getElementById('l')") as? Bool) == true
        }
        _ = try? await web.evaluateJavaScript("document.getElementById('doc').contentDocument.getElementById('l').click(); 1")
        try await until(10) { !opened.isEmpty }
        XCTAssertEqual(opened.map(\.absoluteString), ["https://example.com/elsewhere"])
        let frame = try await web.evaluateJavaScript("document.getElementById('doc').contentWindow.location.href") as? String
        XCTAssertEqual(frame, "about:srcdoc", "the document stayed where it was")
    }
}

/// hf-o8t.5: ⌘F and ⌘P in the Hub window, in a real WebKit view.
@MainActor
final class HubWindowFindPrintTests: XCTestCase {
    private func loaded(_ html: String, at path: String = "/d/1") async throws -> HubWindow {
        let h = HubWindow(base: { URL(string: "https://hq.example.test") })
        h.activates = false
        h.dataStore = .nonPersistent()
        XCTAssertTrue(h.show(URL(string: "https://hq.example.test/")!))
        let web = try XCTUnwrap(h.webView)
        web.loadHTMLString(html, baseURL: URL(string: "https://hq.example.test" + path))
        for _ in 0..<50 { try await Task.sleep(nanoseconds: 100_000_000); if !web.isLoading { break } }
        try await Task.sleep(nanoseconds: 500_000_000)
        return h
    }

    /// Ask the find bar for its current words until it finds them, for up
    /// to ten seconds. A find that misses changes nothing, so asking again
    /// is the same question.
    private func findsWithinTenSeconds(_ bar: HubFindBar) async throws -> Bool {
        var found = await bar.find()
        let deadline = Date().addingTimeInterval(10)
        while !found, Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
            found = await bar.find()
        }
        return found
    }

    func testFindSearchesThePageAndTheDocumentFrameAndSaysWhenItMisses() async throws {
        let h = try await loaded("""
        <html><body><p>alpha beta</p>
        <iframe sandbox="allow-scripts" srcdoc="<p>gamma inside the document</p>"></iframe></body></html>
        """)
        let bar = try XCTUnwrap(h.findBar)
        XCTAssertTrue(bar.isHidden)
        h.hubFind(nil)
        XCTAssertFalse(bar.isHidden)
        // On a busy CI runner the page can arrive later than the half-second
        // `loaded` waits, and the sandboxed frame later still. The frame
        // failed PR 753's audit on 2 Oct 2026. The page itself failed two
        // release runs on 9 Dec 2026 (commits 11070b9a and 0a7fad43), so
        // those releases were not published. Poll each find, up to ten
        // seconds, instead of trusting the wait.
        bar.field.stringValue = "beta"
        let inPage = try await findsWithinTenSeconds(bar)
        XCTAssertTrue(inPage, "find reaches the page's own text")
        bar.field.stringValue = "gamma"
        let inFrame = try await findsWithinTenSeconds(bar)
        XCTAssertTrue(inFrame, "the document is a sandboxed frame; find reaches it")
        bar.field.stringValue = "nowhere-at-all"
        let miss = await bar.find()
        XCTAssertFalse(miss)
        XCTAssertEqual(bar.status.stringValue, "Not found")
        h.closeFind()
        XCTAssertTrue(bar.isHidden)
    }

    func testPrintOnADocumentPrintsTheDocumentAlone() {
        XCTAssertEqual(HubWindow.rawAddress(for: URL(string: "https://h/d/5b0e2a1c-1111-2222-3333-444455556666")!)?.path,
                       "/d/5b0e2a1c-1111-2222-3333-444455556666/raw")
        XCTAssertNil(HubWindow.rawAddress(for: URL(string: "https://h/a/5b0e2a1c-1111-2222-3333-444455556666")!))
        XCTAssertNil(HubWindow.rawAddress(for: URL(string: "https://h/")!))
    }

    func testThePrintOperationRendersThePage() async throws {
        // Off screen, as the ⌘P path prints a document: its raw page loaded
        // in a web view that is in no window.
        let h = try await loaded("<p>the hub page</p>", at: "/")
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 1000))
        var done = false
        let loader = PrintLoader(web) { _ in done = true }
        web.loadHTMLString("<html><body><h1>Printable report</h1><p>body text</p></body></html>", baseURL: nil)
        for _ in 0..<50 where !done { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertTrue(done)
        _ = loader
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("hub-print-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: out) }
        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = out
        let op = web.printOperation(with: info)
        op.showsPrintPanel = false
        op.showsProgressPanel = false
        op.view?.frame = web.bounds
        op.runModal(for: try XCTUnwrap(h.window), delegate: nil, didRun: nil, contextInfo: nil)
        for _ in 0..<50 { try await Task.sleep(nanoseconds: 100_000_000); if FileManager.default.fileExists(atPath: out.path) { break } }
        try await Task.sleep(nanoseconds: 500_000_000)
        let size = (try? FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int) ?? 0
        XCTAssertGreaterThan(size, 1000, "a printed page, not an empty file")
        let text = PDFDocument(url: out)?.string ?? ""
        XCTAssertTrue(text.contains("Printable report"), "the document's words are on the page: \(text.prefix(80))")
    }
}
