import Foundation

/// Nonsecret observations and picker preferences. Removing a choice does not
/// remove its profile or change the immutable owner of existing conversations.
public struct AccountPresentation: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case unchecked, signedIn, signedOut, attention }
    public var state: State = .unchecked
    public var email: String?
    public var organization: String?
    public var message: String?
    public var checkedAt: Date?
    public var hidden: Bool = false
    public var nickname: String?
    public init() {}

    public var status: String {
        switch state {
        case .unchecked: return "Checking sign-in…"
        case .signedIn: return "Signed in"
        case .signedOut: return "Not signed in"
        case .attention: return message ?? "Could not verify sign-in"
        }
    }

    public func displayName(label: String) -> String {
        let name = nickname ?? label
        guard let email, !email.isEmpty else { return name }
        if name == "Main" || name.caseInsensitiveCompare(email) == .orderedSame { return email }
        // Older entries put the address in the nickname itself.
        return name.localizedCaseInsensitiveContains(email) ? name : name + " · " + email
    }

    public func menuName(label: String) -> String {
        let suffix: String
        switch state {
        case .signedOut: suffix = " · Not signed in"
        case .attention: suffix = " · Check sign-in"
        case .unchecked: suffix = " · Checking sign-in"
        case .signedIn: suffix = ""
        }
        return "Claude · " + displayName(label: label) + suffix
    }

    /// Same email can have different organizations. An unverified nickname is
    /// never identity evidence, and an absent organization cannot prove a match.
    public func matches(_ other: Self) -> Bool {
        guard state == .signedIn, other.state == .signedIn,
              let email, let otherEmail = other.email,
              let organization, !organization.isEmpty,
              let otherOrganization = other.organization else { return false }
        return email.caseInsensitiveCompare(otherEmail) == .orderedSame && organization == otherOrganization
    }
}

public final class AccountPresentationStore: @unchecked Sendable {
    public static let shared = AccountPresentationStore(
        fileURL: QueueStore.supportDirectory.appendingPathComponent("account-presentation.json"))
    public let fileURL: URL
    private let lock = NSLock()
    public init(fileURL: URL) { self.fileURL = fileURL }

    private func read() throws -> [String: AccountPresentation] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [:] }
        return try JSONDecoder().decode([String: AccountPresentation].self, from: Data(contentsOf: fileURL))
    }
    public func all() -> [String: AccountPresentation] {
        lock.lock(); defer { lock.unlock() }
        return (try? read()) ?? [:]
    }
    public func value(_ id: String) -> AccountPresentation { all()[id] ?? AccountPresentation() }

    /// Reads only local identity observations. Call off-main, once on hover.
    /// A conversation's owner never comes from the new-agent default or a nickname.
    public func sessionTooltip(sessionID: String, harness: String,
                               accounts: SavedAccountStore = .shared,
                               bindings: SessionAccountStore = .shared) -> String {
        let name = AgentRoster.validated.first { $0.id == harness }?.name ?? harness
        let unavailable = name + "\nAccount email unavailable"
        guard harness == ClaudeCodeAdapter().id,
              let binding = bindings.binding(sessionID) else { return unavailable }
        let account = accounts.account(binding.targetID)
        if binding.targetID == ClaudeCodeAdapter().id {
            guard binding.configDirectory == SavedAccountStore.defaultRoot.path else { return unavailable }
        } else {
            guard let account, account.root.path == binding.configDirectory else { return unavailable }
        }
        let observation = value(binding.targetID)
        guard let email = observation.email ?? account?.email, !email.isEmpty else { return unavailable }
        let status = observation.state == .signedIn ? "" : "\n" + observation.status
        return name + "\n" + email + status
    }

    public func update(_ id: String, _ mutate: (inout AccountPresentation) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        let descriptor = try SavedAccountStore.acquireWriteLock(fileURL)
        defer { SavedAccountStore.releaseWriteLock(descriptor) }
        var values = try read() // Never overwrite a corrupt file with an empty registry.
        var value = values[id] ?? AccountPresentation()
        mutate(&value)
        values[id] = value
        try SavedAccountStore.write(values, to: fileURL)
    }

    /// Performs native status reads off the UI thread. No token leaves the CLI.
    public func refresh(accounts: SavedAccountStore = .shared) {
        let main = SavedAccount(id: UUID().uuidString, label: "Main",
                                configDirectory: SavedAccountStore.defaultRoot.path)
        let targets = [(ClaudeCodeAdapter().id, main, true)] + accounts.all().map { ($0.id, $0, false) }
        for (id, account, isMain) in targets {
            do {
                let identity = try SavedAccountIdentity.read(account: account, usesDefaultProfile: isMain)
                if !isMain && account.email == nil {
                    // Pin first verified identity without replacing any newer settings.
                    if var current = accounts.account(id), current.email == nil {
                        current.email = identity.email; current.organization = identity.organization
                        try accounts.save(current)
                    }
                }
                try update(id) {
                    $0.state = .signedIn; $0.email = identity.email; $0.organization = identity.organization
                    $0.message = nil; $0.checkedAt = Date()
                }
            } catch {
                let signedOut: Bool
                if case AccountConfigurationError.signedOut = error { signedOut = true } else { signedOut = false }
                try? update(id) {
                    $0.state = signedOut ? .signedOut : .attention
                    $0.message = signedOut ? nil : error.localizedDescription
                    // Keep the last observed address, but pair it with current state.
                    if $0.email == nil { $0.email = account.email; $0.organization = account.organization }
                    $0.checkedAt = Date()
                }
            }
        }
    }
}
