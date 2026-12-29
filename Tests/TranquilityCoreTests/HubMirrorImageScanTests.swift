import XCTest
@testable import TranquilityCore

/// 1 Oct 2026: a gallery of 62 inline webp screenshots was never split, so
/// the page went up whole at 15.6 MB and the hub answered 413 forever.
final class HubMirrorImageScanTests: XCTestCase {
    private func page(imageBytes: Int, count: Int = 1) -> String {
        let b64 = Data((0..<imageBytes).map { UInt8($0 % 251) }).base64EncodedString()
        let imgs = (0..<count).map { "<img id=shot-\($0) src=\"data:image/webp;base64,\(b64)\">" }.joined()
        return "<!doctype html><title>g</title><p>↓ gallery</p>\(imgs)<p>end</p>"
    }

    func testALargeInlineImageIsFound() {
        let html = page(imageBytes: 300_000)
        // The pattern this replaced finds nothing in the same page.
        let old = try! NSRegularExpression(
            pattern: "data:(image/(?:jpeg|jpg|png|gif|webp|avif));base64,([A-Za-z0-9+/=\\s]{40,})")
        XCTAssertEqual(old.numberOfMatches(in: html, range: NSRange(location: 0, length: (html as NSString).length)), 0)
        let found = HubMirror.embeddedFiles(in: html)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.mime, "image/webp")
        XCTAssertEqual(Data(base64Encoded: found.first!.base64)?.count, 300_000)
        XCTAssertEqual(HubMirror.filesToMove(html), false, "an image goes in one call")
        XCTAssertTrue(html.contains(found.first!.find), "the text to replace is exactly what is in the page")
    }

    func testManyImagesAndWrappedBase64() {
        let html = page(imageBytes: 5_000, count: 62)
        XCTAssertEqual(HubMirror.embeddedFiles(in: html).count, 62)
        let wrapped = "<img src=\"data:image/png;base64,\(Data(repeating: 7, count: 300).base64EncodedString().chunked(76))\">"
        let one = HubMirror.embeddedFiles(in: wrapped)
        XCTAssertEqual(one.count, 1)
        XCTAssertEqual(Data(base64Encoded: one[0].base64)?.count, 300)
    }

    func testATinyDataURIIsLeftAlone() {
        XCTAssertTrue(HubMirror.embeddedFiles(in: "<img src=\"data:image/png;base64,AAAA\">").isEmpty)
        XCTAssertTrue(HubMirror.embeddedFiles(in: "<a href=\"data:text/plain;base64,AAAA\">x</a>").isEmpty)
        XCTAssertNil(HubMirror.filesToMove("<p>nothing inside</p>"))
    }

    /// 29 Dec 2026: a 13.0 MB screen recording and a 10.0 MB patch stayed in
    /// their pages, because only an image was known to be a file.
    func testAVideoASoundAndADownloadAreFound() {
        let b64 = String(repeating: "A", count: 400)
        let video = HubMirror.embeddedFiles(in: "<video controls src=\"data:video/webm;base64,\(b64)\"></video>")
        XCTAssertEqual(video.map(\.mime), ["video/webm"])
        XCTAssertNil(video.first?.name)
        let source = HubMirror.embeddedFiles(in: "<audio><source src='data:AUDIO/MPEG;base64,\(b64)'></audio>")
        XCTAssertEqual(source.map(\.mime), ["audio/mpeg"], "the type is read in any case")
        let link = HubMirror.embeddedFiles(in: "<p><a class=\"dl\" download=\"final.patch.gz\"\n   href=\"data:application/gzip;base64,\(b64)\" title=\"t\">patch</a>")
        XCTAssertEqual(link.map(\.mime), ["application/gzip"])
        XCTAssertEqual(link.first?.name, "final.patch.gz")
        let after = HubMirror.embeddedFiles(in: "<a href='data:text/plain;base64,\(b64)' download='notes.txt'>n</a>")
        XCTAssertEqual(after.first?.name, "notes.txt", "the name may come after the address")
        let bare = HubMirror.embeddedFiles(in: "<a href=\"data:text/plain;base64,\(b64)\">n</a>")
        XCTAssertEqual(bare.count, 1)
        XCTAssertNil(bare.first?.name)
        XCTAssertEqual(HubMirror.filesToMove("<video src=\"data:video/webm;base64,\(b64)\">"), true,
                       "a file that is not an image goes up in parts")
    }

    /// What is the page itself stays in it: fetched from another origin, a
    /// font or a stylesheet would be lost.
    func testThePagesOwnPartsAreNotFiles() {
        let b64 = String(repeating: "A", count: 400)
        for html in [
            "<style>@font-face{src:url(data:font/woff2;base64,\(b64))}</style>",
            "<link rel=\"stylesheet\" href=\"data:text/css;base64,\(b64)\">",
            "<script src=\"data:text/javascript;base64,\(b64)\"></script>",
            "<iframe src=\"data:text/html;base64,\(b64)\"></iframe>",
            "<img src=\"data:image/svg+xml;base64,\(b64)\">",
            "<area href=\"data:text/plain;base64,\(b64)\">",
            "<p>href=\"data:text/plain;base64,\(b64)\"</p>",
        ] {
            XCTAssertTrue(HubMirror.embeddedFiles(in: html).isEmpty, html.prefix(40).description)
        }
    }

    /// An address is moved only when it was read to its end. Each of these
    /// would have been cut short and replaced by an address in the middle of
    /// the page's own words.
    func testAnAddressThatIsNotReadToItsEndStaysInThePage() {
        let b64 = Data((0..<3_000).map { UInt8($0 % 251) }).base64EncodedString()
        for html in [
            // Nobody closed the address, and the words after it are base64 letters too.
            "<p>Paste data:video/webm;base64,\(b64) into the player and press Enter</p>",
            // A percent escape in the middle of the payload.
            "<video src=\"data:video/webm;base64,\(b64.prefix(400))%2B\(b64.dropFirst(400))\"></video>",
            "<audio src='data:audio/mpeg;base64,\(b64)\"></audio>",
            "<div style=\"background:url(data:image/png;base64,\(b64)%3D)\"></div>",
            "<img src=\"data:image/png;base64,\(b64)&amp;x=1\">",
        ] {
            XCTAssertTrue(HubMirror.embeddedFiles(in: html).isEmpty, html.prefix(48).description)
        }
        // The same files, written whole, are found, in either quote and in `url(`.
        for html in [
            "<video src=\"data:video/webm;base64,\(b64)\"></video>",
            "<audio src='data:audio/mpeg;base64,\(b64)'></audio>",
            "<div style=\"background:url(data:image/png;base64,\(b64))\"></div>",
            "<img src=data:image/png;base64,\(b64)>",
        ] {
            XCTAssertEqual(HubMirror.embeddedFiles(in: html).count, 1, html.prefix(48).description)
        }
    }

    func testATypeWithParametersIsFoundAndNamedWithoutThem() {
        let b64 = Data((0..<3_000).map { UInt8($0 % 251) }).base64EncodedString()
        let found = HubMirror.embeddedFiles(in: "<audio src=\"data:audio/webm;codecs=opus;base64,\(b64)\"></audio>")
        XCTAssertEqual(found.map(\.mime), ["audio/webm"])
        XCTAssertEqual(found.first?.find, "data:audio/webm;codecs=opus;base64,\(b64)")
        XCTAssertEqual(found.first?.base64, b64)
    }

    /// Each file is known by where it sits, so the same bytes in a link and
    /// in a frame are one file to move and one to leave.
    func testAFileIsKnownByItsPlace() {
        let b64 = Data((0..<3_000).map { UInt8($0 % 251) }).base64EncodedString()
        let html = "<iframe src=\"data:text/html;base64,\(b64)\"></iframe><a download=\"page.html\" href=\"data:text/html;base64,\(b64)\">save</a>"
        let found = HubMirror.embeddedFiles(in: html)
        XCTAssertEqual(found.count, 1)
        let at = try! XCTUnwrap(found.first?.at)
        XCTAssertEqual((html as NSString).substring(with: at), "data:text/html;base64,\(b64)")
        XCTAssertGreaterThan(at.location, (html as NSString).range(of: "</iframe>").location, "the one in the link, not the one in the frame")
    }
}

private extension String {
    func chunked(_ n: Int) -> String {
        stride(from: 0, to: count, by: n).map { i -> String in
            let s = index(startIndex, offsetBy: i), e = index(s, offsetBy: min(n, count - i))
            return String(self[s..<e])
        }.joined(separator: "\n")
    }
}
