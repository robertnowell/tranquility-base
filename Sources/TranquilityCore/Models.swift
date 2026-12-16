import Foundation
import GRDB

// MARK: - Events (announcements)
//
// An event is "a turn ended in some session, and the user may want to hear about it."
// Events are NOT durability-critical: if one is lost, the information still exists in
// Claude Code's own transcript. That asymmetry is deliberate and keeps the durable
// surface small — only `Utterance` (the user's recorded voice) must never be lost.

public enum HookEventKind: String, Codable, DatabaseValueConvertible, Sendable, CaseIterable {
    case stop = "Stop"
    case notification = "Notification"
    case subagentStop = "SubagentStop"
    /// Not announced. Carries the fact that the user typed into that session,
    /// which retires anything of that session's still waiting to be read out.
    case userPromptSubmit = "UserPromptSubmit"
}

public enum EventStatus: String, Codable, DatabaseValueConvertible, Sendable, CaseIterable {
    /// Written by the hook, not yet processed.
    case new
    /// A spoken summary exists.
    case summarized
    /// The gate vetoed announcing right now; still waiting.
    case held
    /// Spoken to the user.
    case announced
    /// User replied — an Utterance row points at this event.
    case answered
    /// User dismissed it, or it aged out of relevance.
    case dismissed
    /// A newer turn from the same session replaced it, or the user typed into
    /// that session themselves. Never announced, never deleted — the record of
    /// what was skipped is worth keeping.
    case superseded
    /// Summarization failed; a deterministic fallback line is used instead.
    case summaryFailed = "summary_failed"

    /// Statuses that are still candidates to be spoken.
    public static let pendingAnnouncement: [EventStatus] = [.new, .summarized, .held]

    /// Statuses that no longer need any work.
    public static let terminal: Set<EventStatus> = [.answered, .dismissed]
}

public struct QueuedEvent: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    /// There is deliberately no `status` here.
    ///
    /// An event is a fact about what happened, and facts do not change. Everything
    /// that used to live in a status column is now either derived (waiting =
    /// this is the latest event for its session and it is a Stop) or a fact about
    /// the user rather than the world (heard, dismissed), which lives in
    /// `SessionCursor`. Six code paths used to write that column and none of them
    /// owned it.

    public static let databaseTableName = "events"

    public var id: String
    public var createdAtMs: Int64
    public var hookEvent: HookEventKind
    public var sessionId: String
    /// Dedupe key. A turn that fans out to subagents fires one `Stop` plus N
    /// `SubagentStop`, all sharing a `prompt_id`. We announce the `Stop` only.
    public var promptId: String?
    public var cwd: String?
    public var transcriptPath: String?
    public var lastAssistantMessage: String?
    /// What the agent said this turn before `lastAssistantMessage`, when the
    /// source knew it at ingest. Nil for file-based harnesses, whose
    /// transcript is read at announce time instead. See `EarlierThisTurn`.
    public var earlierThisTurn: String?
    /// For `Notification` events: `permission_prompt`, `idle_prompt`, etc.
    public var notificationMatcher: String?
    /// The hook's controlling terminal. "??" means headless. Nil means the row
    /// predates this being recorded, which is unknown rather than headless.
    public var tty: String?
    /// Who started the session, in Claude Code's own word, as the hook's
    /// environment gave it: `cli` is a person at a terminal, `sdk-cli` is
    /// `claude -p`. Nil when the hook did not record it (a row from before
    /// 16 Dec 2026, a Codex session, a polled provider), and then the
    /// conversation file answers. See `SessionDiscovery.isHeadless`.
    public var entrypoint: String?
    public var summaryText: String?
    public var summaryError: String?
    public var announcedAtMs: Int64?

    public init(
        id: String = UUID().uuidString,
        createdAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        hookEvent: HookEventKind,
        sessionId: String,
        promptId: String? = nil,
        cwd: String? = nil,
        transcriptPath: String? = nil,
        lastAssistantMessage: String? = nil,
        earlierThisTurn: String? = nil,
        notificationMatcher: String? = nil,
        tty: String? = nil,
        entrypoint: String? = nil,
        summaryText: String? = nil,
        summaryError: String? = nil,
        announcedAtMs: Int64? = nil
    ) {
        self.id = id
        self.createdAtMs = createdAtMs
        self.hookEvent = hookEvent
        self.sessionId = sessionId
        self.promptId = promptId
        self.cwd = cwd
        self.transcriptPath = transcriptPath
        self.lastAssistantMessage = lastAssistantMessage
        self.earlierThisTurn = earlierThisTurn
        self.notificationMatcher = notificationMatcher
        self.tty = tty
        self.entrypoint = entrypoint
        self.summaryText = summaryText
        self.summaryError = summaryError
        self.announcedAtMs = announcedAtMs
    }

    /// Short human label for the CLI and menu bar — last path component of cwd.
    public var projectLabel: String {
        guard let cwd, !cwd.isEmpty else { return sessionId.prefix(8).description }
        return (cwd as NSString).lastPathComponent
    }
}

// MARK: - Utterances (the durable half)
//
// An utterance is one recorded voice reply. Its audio file is written to disk at
// key-up BEFORE any network call, and the row is the crash log: no audio is ever
// deleted while its row still needs it.

public enum UtteranceStatus: String, Codable, DatabaseValueConvertible, Sendable, CaseIterable {
    /// Audio is on disk. This is the durability floor — from here on, the audio
    /// is never deleted until the row reaches `confirmed` or `discarded`.
    case recorded
    case transcribing
    case transcribed
    /// Transcript exists and a dispatch target is resolved.
    case ready
    /// Pre-flight passed; we are about to inject.
    case dispatching
    /// Keystrokes sent, read-back not yet confirmed.
    case dispatchedUnconfirmed = "dispatched_unconfirmed"
    case confirmed
    /// Transcription exhausted every provider. Audio retained for manual retry.
    case transcriptionFailed = "transcription_failed"
    /// Dispatch failed for a knowable reason (target gone, never became ready).
    case dispatchFailed = "dispatch_failed"
    /// We crashed between sending keystrokes and confirming. We do NOT know whether
    /// the text landed, and a duplicate injection is worse than a dropped one — so
    /// this state is never auto-resolved. A human decides.
    case ambiguousAfterCrash = "ambiguous_after_crash"
    case discarded

    /// The ONLY statuses whose audio the retention sweep may delete.
    public static let reapable: Set<UtteranceStatus> = [.confirmed, .discarded]

    /// Statuses the boot sweep must pick back up.
    public static let inFlight: Set<UtteranceStatus> = [
        .recorded, .transcribing, .transcribed, .ready, .dispatching, .dispatchedUnconfirmed,
    ]

    public var isTerminal: Bool {
        switch self {
        case .confirmed, .discarded, .transcriptionFailed, .dispatchFailed, .ambiguousAfterCrash:
            return true
        default:
            return false
        }
    }
}

/// How much we trust that the transcript is the complete utterance.
/// Never a bare string — Clicky's silent-truncation bug came from treating a
/// timed-out partial as if it were a real final.
public enum TranscriptFinality: String, Codable, DatabaseValueConvertible, Sendable {
    /// The provider explicitly signalled end of turn. Trustworthy.
    case explicitEndOfTurn = "explicit_end_of_turn"
    /// A fallback timer fired before any end-of-turn signal. May be truncated.
    case fallbackTimeout = "fallback_timeout"
    /// Produced by a file-based recovery pass over the whole saved audio.
    case recoveryForcedFinal = "recovery_forced_final"

    public var isTrustworthy: Bool {
        self != .fallbackTimeout
    }
}

/// Which transport owns the target. Stored so a post-crash recovery resolves
/// through the same one it originally used.
///
/// `.iTerm2`/`.wezterm`/`.kitty` deleted 23 Aug — dead-code-sweep checklist
/// item, never constructed anywhere in the codebase (only `.terminalApp` and
/// `.tmux` ever are; grep confirms it). YAGNI stands, per
/// `docs/log/architecture-program.md`'s own ruling — tmux is the transport — but the
/// axis these three were never actually a real answer to (`architecture-
/// program.md` amended the same day): it isn't which TERMINAL EMULATOR runs
/// the pane, it's how TB talks to the agent at all (a tmux TTY today; an
/// SDK-headless or Codex app-server session, should either ever get built,
/// would be a different axis entirely, not another case here).
/// Decode-safe to remove without a migration: `targetKind` is `TransportKind?`
/// and this enum's `DatabaseValueConvertible` conformance is GRDB's default
/// `RawRepresentable` synthesis, which decodes an unmatched raw string (an
/// old "iterm2" row, say) to `nil` — the column's own already-optional type —
/// rather than throwing. No case removed here was ever written to a row in
/// the first place.
public enum TransportKind: String, Codable, DatabaseValueConvertible, Sendable {
    case terminalApp = "terminal_app"
    case tmux
    /// An agent somewhere else, answered through its provider's API rather
    /// than by typing into a pane.
    ///
    /// A THIRD TRANSPORT, not a third kind of agent. The distinction is the
    /// 14 Sep ruling: the user picks an agent, and how the words get there is
    /// ours to carry. This enum is where "how" legitimately lives, because it
    /// is the transport's own name for itself.
    case remote
}

public struct Utterance: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    public static let databaseTableName = "utterances"

    public var id: String
    public var eventId: String?
    public var createdAtMs: Int64
    public var status: UtteranceStatus

    // Audio — the durable artifact. `id` is also the filename stem.
    public var audioPath: String?
    public var audioBytes: Int64?
    public var audioSha256: String?
    public var audioDurationMs: Int64?

    // Transcript
    public var transcriptText: String?
    public var transcriptProvider: String?
    public var transcriptFinality: TranscriptFinality?
    public var transcriptionOutcome: String? = nil
    public var captureId: String? = nil

    // Dispatch target, captured at record time and re-resolved at dispatch time.
    public var targetKind: TransportKind?
    public var targetSessionId: String?
    public var targetPid: Int?
    public var targetTty: String?

    public var dispatchAttempts: Int
    public var lastDispatchAtMs: Int64?
    public var lastError: String?
    public var confirmedAtMs: Int64?
    public var discardedReason: String?

    public init(
        id: String = UUID().uuidString,
        eventId: String? = nil,
        createdAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        status: UtteranceStatus = .recorded,
        audioPath: String? = nil,
        audioBytes: Int64? = nil,
        audioSha256: String? = nil,
        audioDurationMs: Int64? = nil,
        transcriptText: String? = nil,
        transcriptProvider: String? = nil,
        transcriptFinality: TranscriptFinality? = nil,
        targetKind: TransportKind? = nil,
        targetSessionId: String? = nil,
        targetPid: Int? = nil,
        targetTty: String? = nil,
        dispatchAttempts: Int = 0,
        lastDispatchAtMs: Int64? = nil,
        lastError: String? = nil,
        confirmedAtMs: Int64? = nil,
        discardedReason: String? = nil
    ) {
        self.id = id
        self.eventId = eventId
        self.createdAtMs = createdAtMs
        self.status = status
        self.audioPath = audioPath
        self.audioBytes = audioBytes
        self.audioSha256 = audioSha256
        self.audioDurationMs = audioDurationMs
        self.transcriptText = transcriptText
        self.transcriptProvider = transcriptProvider
        self.transcriptFinality = transcriptFinality
        self.targetKind = targetKind
        self.targetSessionId = targetSessionId
        self.targetPid = targetPid
        self.targetTty = targetTty
        self.dispatchAttempts = dispatchAttempts
        self.lastDispatchAtMs = lastDispatchAtMs
        self.lastError = lastError
        self.confirmedAtMs = confirmedAtMs
        self.discardedReason = discardedReason
    }
}

/// How far the user has got with one session.
///
/// The only mutable state left in the model, and the only thing that can therefore
/// be wrong. Watermarks rather than booleans, because dismissal is scoped to the
/// item that existed when you dismissed it — Android states it plainly: "If the
/// previous notification is dismissed, a new notification is created instead." A
/// boolean would silence a session for ever; a watermark lets the next turn revive
/// it with nothing written.
public struct SessionCursor: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "session_cursor"

    public var sessionId: String
    /// Event id heard through to the end. Stopping half way does not advance it.
    public var heardThrough: Int64?
    /// Event id explicitly dismissed.
    public var dismissedThrough: Int64?
    /// When you heard it. The reply window measures from your attention, not from
    /// when the agent happened to finish.
    public var heardAtMs: Int64?

    public init(sessionId: String, heardThrough: Int64? = nil,
                dismissedThrough: Int64? = nil, heardAtMs: Int64? = nil) {
        self.sessionId = sessionId
        self.heardThrough = heardThrough
        self.dismissedThrough = dismissedThrough
        self.heardAtMs = heardAtMs
    }

    /// The high-water mark past which this session has nothing to say.
    public var seenThrough: Int64 { max(heardThrough ?? 0, dismissedThrough ?? 0) }
}

/// One persisted brief — a fact about one event, durable across restarts.
///
/// This is the seed row of the product's retention layer: the argument fields
/// (topic, goal, happened, nextStep, question, risk), their spoken projection
/// (recap, proposal), and provenance (callsign, provider, atMs). The in-memory
/// `PreparedSummaries` remains the fast path; this is what it reads through to
/// when the process is new and the memory is gone.
public struct StoredBrief: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "brief"

    /// The events rowid this brief summarizes — the same identity
    /// `PreparedSummaries` keys on (a brief is a brief OF an event).
    public var eventRowid: Int64
    public var sessionId: String
    public var atMs: Int64
    public var topic: String
    public var goal: String?
    public var happened: String
    public var nextStep: String?
    public var question: String?
    public var risk: String?
    /// The ⌃⌃ briefing (v7). Nil on rows written before the column existed.
    public var rationale: String?
    /// Ladder rungs one and two (v9). Nil on older rows; the rung is skipped.
    public var findings: String?
    public var solution: String?
    public var recap: String?
    public var proposal: String?
    /// The hub's written header (v11). Nil on rows written before the columns
    /// existed; the page renders its derived header instead.
    public var headline: String?
    public var deck: String?
    /// Dead since 18 Aug: two scraping mechanisms wrote here, both wrong, and
    /// v15 cleared it. The column stays because SQLite drops are not worth a
    /// table rebuild; nothing reads or writes it. Pull requests come from
    /// `GitHubPullRequests`, keyed on `branch`.
    public var pullRequests: String?
    /// The branch this turn was on (v14) — deterministic, never model-written,
    /// and the only input the hub needs to ask GitHub for the pull request.
    public var branch: String?
    /// The minted callsign at generation time; nil when not yet minted.
    public var callsign: String?
    /// Which provider generated it ("anthropic", "anthropic+digit-scrubbed", …)
    /// so a restored brief carries its provenance.
    public var provider: String

    /// The brief as the rest of the pipeline consumes it. `branch` IS
    /// persisted now (v14): the hub asks GitHub which pull request a branch
    /// has, so a brief that drops its branch is a turn whose PR can never be
    /// found again.
    public var brief: SessionBrief {
        SessionBrief(
            topic: topic, goal: goal, happened: happened, nextStep: nextStep,
            question: question, risk: risk, rationale: rationale,
            findings: findings, solution: solution, branch: branch,
            recap: recap, proposal: proposal,
            headline: headline, deck: deck)
    }

}

/// A session with something to say, as returned by the derived query.
///
/// Deliberately not a `QueuedEvent`: it is the answer to a question about a session,
/// not a row from the log. `latestId` is the event it refers to, and is what the
/// cursor is advanced to once you have heard it.
public struct WaitingSession: Codable, FetchableRecord, Sendable {
    public var sessionId: String
    public var latestId: Int64
    public var createdAtMs: Int64
    public var cwd: String?
    public var tty: String?
    public var promptId: String?
    public var transcriptPath: String?
    public var lastAssistantMessage: String?
    public var earlierThisTurn: String?
    public var notificationMatcher: String?
    public var summaryText: String?
    /// The kind of the latest event. `stop` is the only one that waits, but the
    /// summarizer needs to know when it is describing a permission prompt.
    public var hookEvent: HookEventKind
    /// The spoken two-word name minted at the first successful summary and frozen
    /// for the session's lifetime ("promotions copy"). Nil until minted. Exposed
    /// for UI use; the spoken prefix itself is applied by the Coordinator.
    public var callsign: String?
    /// The stored brief's composed topic for this latest event (the 3–6-word
    /// label from the v6 `brief` table), joined in by the grid-feeding queries
    /// (`waitingSessions`, `allKnownSessions`). Nil when no brief
    /// has been generated for the event yet, or on queries that do not join it.
    /// The grid shows THIS, never a prose prefix of summaryText or the raw
    /// assistant message — composed labels are single-line by construction.
    public var briefTopic: String? = nil
    /// The session's heard cursor, joined in by `waitingSessions`. Nil on
    /// queries that do not join it, which reads as "not heard" — the safe
    /// direction, since the worst outcome is announcing something once more.
    public var heardThrough: Int64? = nil
    /// The latest event's `entrypoint` as the hook recorded it. Nil when the
    /// hook recorded none, and on queries that do not select it. Nil means
    /// "ask the conversation file", never "a person".
    public var entrypoint: String? = nil

    /// Has this event been OPENED — any audio reached the user and either
    /// played out or was stopped by them (re-ruled 13 Aug; before that it
    /// meant played-to-the-end, which almost nothing was: "honestly I never
    /// listen to the whole thing"). Derived, never stored per row: one bit on
    /// one list, so "should this be announced" is `!heard` at the announce
    /// site rather than a second SQL predicate the next reader has to choose
    /// between. Heard stops the re-announcement and NOTHING else — read is
    /// not answered (12 Aug).
    public var heard: Bool { latestId <= (heardThrough ?? 0) }

    /// Same derivation the old QueuedEvent used, kept so the summarizer is unchanged.
    public var projectLabel: String {
        guard let cwd, let last = cwd.split(separator: "/").last else { return "session" }
        return String(last)
    }
}

extension WaitingSession {
    /// The shape a drill builds by hand: a session that owes an answer, with
    /// the fields the grid reads. The store is the only production source of
    /// these rows; this exists so a drill about the grid does not have to
    /// write drill rows into the real queue to get one. In an extension so
    /// the memberwise initialiser the tests use survives.
    public init(sessionId: String, latestId: Int64, createdAtMs: Int64,
                cwd: String? = nil, transcriptPath: String? = nil,
                hookEvent: HookEventKind) {
        self.init(sessionId: sessionId, latestId: latestId, createdAtMs: createdAtMs,
                  cwd: cwd, tty: nil, promptId: nil, transcriptPath: transcriptPath,
                  lastAssistantMessage: nil, notificationMatcher: nil, summaryText: nil,
                  hookEvent: hookEvent, callsign: nil)
    }
}
