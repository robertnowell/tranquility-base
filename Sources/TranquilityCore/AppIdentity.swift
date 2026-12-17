import Foundation

/// The macOS identity envelope around one build of the same product.
///
/// Production and development intentionally compile the same target. These
/// values come from Info.plist so the difference stays in packaging rather
/// than growing compile-time branches through product behaviour.
public enum AppChannel: String, Sendable {
    case production
    case development
    case test
}

public enum AppIdentity {
    public static var channel: AppChannel {
        let raw = Bundle.main.object(forInfoDictionaryKey: "TBAppChannel") as? String
        return raw.flatMap(AppChannel.init(rawValue:)) ?? .production
    }

    public static var displayName: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? "Tranquility Base"
    }

    public static var bundleIdentifier: String {
        Bundle.main.bundleIdentifier ?? "com.robertnowell.voice-dispatch"
    }

    public static var updatesEnabled: Bool {
        // Old published bundles predate the key and must retain their updater.
        (Bundle.main.object(forInfoDictionaryKey: "TBUpdatesEnabled") as? Bool) ?? true
    }

    /// Whether this build may point the Mac's agent rules at itself: the hook
    /// paths in each harness's settings, the skills, the `hq` commands on
    /// PATH. Those live in the home directory, and there is one set per Mac.
    ///
    /// A build with its own data directory has its own rules store too, since
    /// the store sits inside that directory. Its launch reconcile then found
    /// every link "wrong" and repaired it toward itself: on 9 Dec 2026 two
    /// launches of the test build moved 10 hook paths and 17 links, and every
    /// agent on the Mac ran a branch's rules until they were put back by hand
    /// (#820). `bundle-test.sh --reset` deletes that directory, which would
    /// have left all of them dangling. Isolation that covers what a build
    /// reads and writes in its own directory has to cover what it writes
    /// outside it as well.
    ///
    /// So: the test channel never owns them, and neither does any build whose
    /// data directory is overridden, whatever its channel says.
    public static func ownsAgentRules(
        channel: AppChannel = channel,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if channel == .test { return false }
        if let dir = environment["VOICE_DISPATCH_SUPPORT_DIR"], !dir.isEmpty { return false }
        return true
    }

    public static var databaseSchemaVersion: Int {
        (Bundle.main.object(forInfoDictionaryKey: "TBDatabaseSchemaVersion") as? Int) ?? 18
    }
}

/// Preferences that describe the product, not one code-signing identity.
///
/// `UserDefaults.standard` follows CFBundleIdentifier. Keeping product choices
/// there would make the two lanes silently disagree about the microphone,
/// voices, panel width, diagnostics, and key verdicts. Sparkle and TCC restart
/// bookkeeping deliberately stay in standard defaults; they belong to one
/// identity and must not leak into the other.
public enum ProductDefaults {
    public static let suiteName = "com.robertnowell.voice-dispatch.shared"

    public static var shared: UserDefaults {
        // `suiteName` is fixed and valid. The fallback makes command-line test
        // bundles usable even on a platform that declines named suites.
        UserDefaults(suiteName: suiteName) ?? .standard
    }

    public static let migratedKeys: [String] = [
        "audioInputPreference",
        "systemVoiceIdentifier",
        "elevenLabsVoiceId",
        "panelCollapsed",
        "diagnostics.sendFailureReports",
        "keycheck.verdict.anthropic-api-key",
        "keycheck.verdict.elevenlabs-api-key",
        "keycheck.verdict.assemblyai-api-key",
        "keycheck.verdict.openai-api-key",
    ]

    /// Import the pre-split production preferences once, key by key.
    ///
    /// Development may be the first new build launched, so its `.standard`
    /// domain is empty. Reading the old production domain explicitly preserves
    /// the choices the installed app already owns. Never overwrite a shared
    /// value: after migration, it is the authority for both lanes.
    public static func migrateLegacyProductionValues() {
        let legacy = UserDefaults.standard.persistentDomain(
            forName: "com.robertnowell.voice-dispatch") ?? [:]
        migrate(keys: migratedKeys, values: legacy, to: shared)
    }

    /// Pure migration seam for the unit test; production reads the legacy
    /// persistent domain above. Existing shared choices always win.
    static func migrate(
        keys: [String],
        values source: [String: Any],
        to destination: UserDefaults
    ) {
        for key in keys where destination.object(forKey: key) == nil {
            guard let value = source[key] else { continue }
            destination.set(value, forKey: key)
        }
    }
}
