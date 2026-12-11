import XCTest
@testable import TranquilityCore

/// Which build may point this Mac's agent rules at itself (#820).
///
/// The test build has its own data directory, so it has its own rules store,
/// and its launch reconcile repaired every hook path, skill and `hq` command
/// on the Mac toward that store. The rule is one function; the second half of
/// this file holds the reconcile to asking it before it touches anything,
/// because the app layer has no unit tests and a guard that is only a
/// function nobody calls is the fault again.
final class AgentRulesOwnershipTests: XCTestCase {

    func testTheInstalledAppOwnsTheRules() {
        XCTAssertTrue(AppIdentity.ownsAgentRules(channel: .production, environment: [:]))
        XCTAssertTrue(AppIdentity.ownsAgentRules(channel: .development, environment: [:]))
    }

    func testTheTestChannelNeverOwnsThem() {
        XCTAssertFalse(AppIdentity.ownsAgentRules(channel: .test, environment: [:]))
    }

    func testAnOverriddenDataDirectoryNeverOwnsThemWhateverTheChannel() {
        let elsewhere = ["VOICE_DISPATCH_SUPPORT_DIR": "/Users/someone/Library/Application Support/VoiceDispatchTEST"]
        for channel in [AppChannel.production, .development, .test] {
            XCTAssertFalse(AppIdentity.ownsAgentRules(channel: channel, environment: elsewhere), channel.rawValue)
        }
    }

    func testAnEmptyOverrideIsNoOverride() {
        // QueueStore.supportDirectory reads an empty value as unset, and so does this.
        XCTAssertTrue(AppIdentity.ownsAgentRules(channel: .production,
                                                 environment: ["VOICE_DISPATCH_SUPPORT_DIR": ""]))
    }

    /// The reconcile asks first. Read from the source, because nothing else
    /// can reach the app layer: the guard must come before the first line
    /// that stages rules or repairs a hook, a skill or a command.
    func testTheReconcileAsksBeforeItTouchesTheHomeDirectory() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/TranquilityApp/RulesReconcile.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let guardAt = try XCTUnwrap(text.range(of: "guard AppIdentity.ownsAgentRules() else {"),
                                    "RulesReconcile.run no longer asks whether this build owns the Mac's rules")
        for write in ["RulesStore.stage(", "RulesStore.recordApp(", "HookManifest.repairAll(",
                      "SkillManifest.repairAll(", "SkillManifest.repairShims(", "SkillManifest.repairOpenCodePlugin(",
                      "mirror.postHealth("] {
            let at = try XCTUnwrap(text.range(of: write), "\(write) is gone from the reconcile; update this list")
            XCTAssertLessThan(guardAt.lowerBound, at.lowerBound, "\(write) runs before the ownership guard")
        }
    }
}
