import XCTest
@testable import TranquilityCore

final class AccountPresentationTests: XCTestCase {
    func testDefaultStatusDoesNotChangeTheNativeCredentialNamespace() {
        let account = SavedAccount(label: "Main", configDirectory: SavedAccountStore.defaultRoot.path)
        let inherited = ["CLAUDE_CONFIG_DIR": "/other/profile", "ANTHROPIC_API_KEY": "test-only", "HOME": "/home/test"]
        let main = SavedAccountIdentity.statusEnvironment(account: account, usesDefaultProfile: true, base: inherited)
        XCTAssertNil(main["CLAUDE_CONFIG_DIR"])
        XCTAssertNil(main["ANTHROPIC_API_KEY"])
        XCTAssertEqual(main["HOME"], "/home/test")
        let saved = SavedAccountIdentity.statusEnvironment(account: account, usesDefaultProfile: false, base: inherited)
        XCTAssertEqual(saved["CLAUDE_CONFIG_DIR"], account.root.path)
        XCTAssertNil(saved["ANTHROPIC_API_KEY"])
    }

    func testVerifiedAddressAndPendingNicknameHaveDifferentMeaning() {
        var value = AccountPresentation()
        value.state = .signedOut
        XCTAssertNil(value.email)
        XCTAssertTrue(value.menuName(label: "Work · work@example.test").hasSuffix("Not signed in"))
        value.state = .signedIn; value.email = "work@example.test"
        XCTAssertEqual(value.menuName(label: "Main"), "Claude · work@example.test")
        XCTAssertEqual(value.displayName(label: "Work · work@example.test"), "Work · work@example.test")
        XCTAssertEqual(value.displayName(label: "Work"), "Work · work@example.test")
        value.state = .signedOut
        XCTAssertTrue(value.menuName(label: "Work").contains("work@example.test · Not signed in"))
    }

    func testDuplicateRequiresVerifiedEmailAndOrganization() {
        var a = AccountPresentation(); a.state = .signedIn; a.email = "work@example.test"; a.organization = "team-a"
        var b = a; b.email = "WORK@example.test"
        XCTAssertTrue(a.matches(b))
        b.organization = "team-b"
        XCTAssertFalse(a.matches(b))
        b.organization = nil
        XCTAssertFalse(a.matches(b))
        b = a; b.state = .signedOut
        XCTAssertFalse(a.matches(b))
    }

    func testRemovalPreservesProfilesAndExistingConversationOwnership() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let accounts = SavedAccountStore(fileURL: root.appendingPathComponent("accounts.json"))
        let bindings = SessionAccountStore(fileURL: root.appendingPathComponent("bindings.json"))
        let presentations = AccountPresentationStore(fileURL: root.appendingPathComponent("presentation.json"))
        let account = SavedAccount(label: "Work", configDirectory: root.appendingPathComponent("profile").path)
        try accounts.save(account)
        let session = UUID().uuidString
        try bindings.bind(session, targetID: account.id, root: account.root)
        try presentations.update(account.id) { $0.hidden = true }
        XCTAssertTrue(presentations.value(account.id).hidden)
        XCTAssertEqual(accounts.account(account.id), account)
        XCTAssertEqual(bindings.binding(session)?.targetID, account.id)
        XCTAssertEqual(accounts.targetID(root: account.root), account.id)
        XCTAssertNil(HarnessLaunch.forExistingSession(session, accounts: accounts, bindings: bindings).resolutionError)
        // A delayed sign-in observation cannot undo a removal or rename.
        try presentations.update(account.id) { $0.nickname = "Team" }
        try presentations.update(account.id) { $0.state = .signedIn; $0.email = "team@example.test" }
        let reopened = AccountPresentationStore(fileURL: presentations.fileURL)
        XCTAssertTrue(reopened.value(account.id).hidden)
        XCTAssertEqual(reopened.value(account.id).nickname, "Team")
        try reopened.update(account.id) { $0.hidden = false }
        XCTAssertFalse(presentations.value(account.id).hidden)
    }

    func testCorruptPreferencesAreNotOverwritten() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("presentation.json")
        let bytes = Data("broken".utf8)
        try bytes.write(to: file)
        let store = AccountPresentationStore(fileURL: file)
        XCTAssertThrowsError(try store.update("account") { $0.hidden = true })
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testSessionTooltipUsesBoundAccountAndKeepsRemovedOwnersVisible() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let accounts = SavedAccountStore(fileURL: root.appendingPathComponent("accounts.json"))
        let bindings = SessionAccountStore(fileURL: root.appendingPathComponent("bindings.json"))
        let presentations = AccountPresentationStore(fileURL: root.appendingPathComponent("presentation.json"))
        let account = SavedAccount(label: "Nickname · wrong@example.test",
                                   configDirectory: root.appendingPathComponent("profile").path)
        try accounts.save(account)
        try bindings.bind("work", targetID: account.id, root: account.root)
        try bindings.bind("personal", targetID: "claude-code", root: SavedAccountStore.defaultRoot)
        try presentations.update("claude-code") { $0.state = .signedIn; $0.email = "personal@example.test" }
        try presentations.update(account.id) {
            $0.state = .signedIn; $0.email = "work@example.test"; $0.hidden = true
        }
        func tooltip(_ id: String, harness: String = "claude-code") -> String {
            presentations.sessionTooltip(sessionID: id, harness: harness, accounts: accounts, bindings: bindings)
        }
        XCTAssertEqual(tooltip("work"), "Claude Code\nwork@example.test")
        XCTAssertEqual(tooltip("personal"), "Claude Code\npersonal@example.test")
        XCTAssertEqual(tooltip("unknown"), "Claude Code\nAccount email unavailable")
        XCTAssertEqual(tooltip("work", harness: "codex"), "Codex\nAccount email unavailable")
        try presentations.update(account.id) { $0.state = .signedOut }
        XCTAssertEqual(tooltip("work"), "Claude Code\nwork@example.test\nNot signed in")
        try bindings.bind("wrong-root", targetID: account.id, root: root.appendingPathComponent("other"))
        XCTAssertEqual(tooltip("wrong-root"), "Claude Code\nAccount email unavailable")
    }
}
