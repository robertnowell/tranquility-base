import CryptoKit
import Foundation
import GRDB

/// Durable queue backing the whole loop.
///
/// Two writers touch this file: the shell hook (via the `sqlite3` CLI, on every
/// turn end across every session) and the app. WAL mode plus a busy timeout is what
/// makes that safe — the hook must never block or fail a real Claude Code turn.
public final class QueueStore: Sendable {
    public let dbQueue: DatabaseQueue

    // MARK: - Locations

    /// The on-disk home, deliberately NOT renamed with the product.
    ///
    /// This directory holds the live event database, the callsign roster, the voice
    /// assignments, every recording, and the model-call log the prompt-replay harness
    /// reads. Renaming it is a data migration wearing a rename's clothes: the app
    /// would come up healthy and empty, every session would be re-minted a new
    /// callsign in a new voice, and the replay corpus would be orphaned. When it
    /// moves, it moves behind a one-time migration with a fallback read path — not
    /// as a side effect of the 2026 rename (Voice Dispatch → Tranquility Base).
    /// `VOICE_DISPATCH_SUPPORT_DIR` overrides this, for exactly one caller:
    /// `scripts/bundle-test.sh`'s isolated test build. That build gets a
    /// different bundle id so TCC treats it as a different app with its own
    /// permission grants, but this directory is a hardcoded path, not keyed
    /// to bundle id at all, and every OTHER piece of state lives here: the
    /// queue database, session ownership, secrets.json (real API keys), the
    /// capture marker, the hotkey lock. Found live, 26 Aug: a "TCC-isolated"
    /// test build ran for two minutes alongside the real app, both reading
    /// and writing the same `queue.sqlite` and the same session-sweep
    /// state, real API keys included. TCC isolation had bought nothing,
    /// because this was never gated on bundle id at all. Unset in every
    /// normal launch, so the real app's own path is unchanged by
    /// construction.
    public static var supportDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["VOICE_DISPATCH_SUPPORT_DIR"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("VoiceDispatch", isDirectory: true)
    }

    public static var databaseURL: URL {
        supportDirectory.appendingPathComponent("queue.sqlite")
    }

    public static var audioDirectory: URL {
        supportDirectory.appendingPathComponent("audio", isDirectory: true)
    }

    // MARK: - Open

    public init(url: URL? = nil) throws {
        let dbURL = url ?? Self.databaseURL
        try? PrivateStorage.createDirectory(at: dbURL.deletingLastPathComponent())
        try? PrivateStorage.createDirectory(at: Self.audioDirectory)
        defer {
            // GRDB creates the database 0644, and the -wal and -shm siblings too.
            // The directory being 0700 already denies access, but the file modes
            // should not depend on that alone.
            PrivateStorage.protect(dbURL)
            PrivateStorage.protect(URL(fileURLWithPath: dbURL.path + "-wal"))
            PrivateStorage.protect(URL(fileURLWithPath: dbURL.path + "-shm"))
        }

        var config = Configuration()
        // The hook may be writing from another process at any moment. Wait rather
        // than fail; 2s is far longer than any insert should ever need.
        config.busyMode = .timeout(2.0)
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }

        dbQueue = try DatabaseQueue(path: dbURL.path, configuration: config)
        try Self.migrator.migrate(dbQueue)
    }

    // MARK: - Schema

    static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()

        m.registerMigration("v1_events_and_utterances") { db in
            try db.create(table: "events") { t in
                t.column("id", .text).primaryKey()
                t.column("createdAtMs", .integer).notNull()
                t.column("hookEvent", .text).notNull()
                t.column("sessionId", .text).notNull()
                t.column("promptId", .text)
                t.column("cwd", .text)
                t.column("transcriptPath", .text)
                t.column("lastAssistantMessage", .text)
                t.column("notificationMatcher", .text)
                t.column("status", .text).notNull().defaults(to: EventStatus.new.rawValue)
                t.column("summaryText", .text)
                t.column("summaryError", .text)
                t.column("announcedAtMs", .integer)
            }
            try db.create(index: "idx_events_status", on: "events", columns: ["status"])
            try db.create(index: "idx_events_created", on: "events", columns: ["createdAtMs"])

            // Dedupe guard. A turn that fans out to subagents shares one promptId;
            // the hook only writes Stop, but a double-fire would otherwise duplicate.
            try db.execute(sql: """
                CREATE UNIQUE INDEX IF NOT EXISTS idx_events_dedupe
                ON events(sessionId, promptId)
                WHERE promptId IS NOT NULL AND hookEvent = 'Stop'
                """)

            try db.create(table: "utterances") { t in
                t.column("id", .text).primaryKey()
                t.column("eventId", .text).references("events", onDelete: .setNull)
                t.column("createdAtMs", .integer).notNull()
                t.column("status", .text).notNull()
                t.column("audioPath", .text)
                t.column("audioBytes", .integer)
                t.column("audioSha256", .text)
                t.column("audioDurationMs", .integer)
                t.column("transcriptText", .text)
                t.column("transcriptProvider", .text)
                t.column("transcriptFinality", .text)
                t.column("targetKind", .text)
                t.column("targetSessionId", .text)
                t.column("targetPid", .integer)
                t.column("targetTty", .text)
                t.column("dispatchAttempts", .integer).notNull().defaults(to: 0)
                t.column("lastDispatchAtMs", .integer)
                t.column("lastError", .text)
                t.column("confirmedAtMs", .integer)
                t.column("discardedReason", .text)
            }
            try db.create(index: "idx_utterances_status", on: "utterances", columns: ["status"])
        }

        // Headless runs are machine-driven: `claude -p` from launchd or cron. There
        // is no tab to open and no session to answer, and because every run gets a
        // NEW session id, supersession cannot collapse them either — a daily job
        // adds one more near-identical unread row every day.
        //
        // The signal is the hook's own controlling terminal, which is inherited by
        // children and severed by setsid. Measured both ways rather than reasoned
        // about: a real `claude -p` run records "??", the same hook under a pty
        // records "ttys147". Nullable on purpose, so rows written before this
        // shipped are unknown rather than assumed headless.
        m.registerMigration("v2_event_tty") { db in
            try db.alter(table: "events") { t in t.add(column: "tty", .text) }
        }

        // Derived state. The single biggest change in the app's life.
        //
        // Session state was a mutable `status` column written by six paths — intake,
        // supersession, user-typed retirement, dismissal, announcement, and the
        // interrupt handler. They raced and clobbered each other. Fixing individual
        // rules stopped changing the outcome, which is the signal that the model is
        // wrong rather than the rules.
        //
        // Now: events are append-only and never updated. What the user has seen
        // lives in one small cursor per session. Waiting is a query. Supersession
        // stops existing — "superseded" is just "not the latest" — and typing into
        // a session retires nothing, because a user_prompt_submit is simply a later
        // event.
        m.registerMigration("v3_derived_state") { db in
            try db.create(table: "session_cursor") { t in
                t.column("sessionId", .text).primaryKey()
                // Event ids, not timestamps. See the index comment below.
                t.column("heardThrough", .integer)
                t.column("dismissedThrough", .integer)
                // When you heard it, which is what the reply window is about. The
                // event's own timestamp is when the AGENT finished, and those are
                // different questions — the old code used the latter and a reply
                // window therefore expired against hook wall-clock rather than
                // against your attention.
                t.column("heardAtMs", .integer)
            }

            // Carry the old statuses across so nothing already dealt with comes back.
            // `superseded` needs no cursor: it is simply not the latest any more.
            try db.execute(sql: """
                INSERT INTO session_cursor (sessionId, heardThrough)
                SELECT sessionId, max(rowid) FROM events
                WHERE status IN ('announced', 'answered') GROUP BY sessionId
                """)
            try db.execute(sql: """
                INSERT INTO session_cursor (sessionId, dismissedThrough)
                SELECT sessionId, max(rowid) FROM events
                WHERE status = 'dismissed' GROUP BY sessionId
                ON CONFLICT(sessionId) DO UPDATE SET
                    dismissedThrough = excluded.dismissedThrough
                """)

            // Exactly one max(), over a column that cannot tie.
            //
            // SQLite guarantees bare columns come from the max row — but only when
            // the maximum is unique: "If the same minimum or maximum value occurs on
            // two or more rows, then bare values might be selected from any of those
            // rows. The choice is arbitrary." Aggregating on a timestamp therefore
            // returns the WRONG row whenever two hooks fire in the same millisecond,
            // silently flipping the state. rowids cannot tie, so the guarantee
            // becomes total.
            try db.execute(sql: """
                CREATE VIEW latest_per_session AS
                SELECT sessionId, max(rowid) AS latestId, hookEvent, createdAtMs,
                       cwd, tty, promptId, transcriptPath, lastAssistantMessage,
                       notificationMatcher, summaryText
                FROM events GROUP BY sessionId
                """)

            // rowid cannot appear in an index — it is the b-tree key itself, and is
            // carried along for free by any index entry. Indexing sessionId is
            // therefore enough to make the grouping a range scan per session rather
            // than a table scan.
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_events_session_latest
                ON events(sessionId, hookEvent, tty)
                """)

            // The v1 index on status has to go first: SQLite refuses to drop a
            // column an index still references.
            try db.execute(sql: "DROP INDEX IF EXISTS idx_events_status")

            // Drop the column so nothing can write it again. Any code still
            // referencing it now fails to build, which is the point.
            try db.alter(table: "events") { $0.drop(column: "status") }
        }

        // Phase 1b: the spoken callsign ("promotions copy"), minted once at the
        // session's first successful summary and FROZEN for the session's
        // lifetime. Its own table rather than a column on events, because it is a
        // fact about the session, not about any one turn — and events are
        // append-only facts that never change.
        //
        // Nothing mints into it since 18 Aug (the spoken callsign is dead — see
        // Coordinator.strippingModelLabels). The table and its rows stay: they
        // still seed the recogniser's lexicon and still name a session in the
        // grid until its tab has a title, and dropping a table is not how you
        // keep a decision reversible.
        m.registerMigration("v4_session_callsign") { db in
            try db.create(table: "session_callsign") { t in
                t.column("sessionId", .text).primaryKey()
                t.column("callsign", .text).notNull()
                t.column("mintedAtMs", .integer).notNull()
            }
        }

        // WS-E groundwork: dogfood counters (attribution errors, terminal
        // drop-backs, spoken-update actionability). Append-only like events;
        // counters are computed by query (`dogfoodCounts`), never stored.
        m.registerMigration("v5_dogfood_event") { db in
            try db.create(table: "dogfood_event") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("atMs", .integer).notNull()
                t.column("kind", .text).notNull()
                t.column("sessionId", .text)
                t.column("note", .text)
            }
            try db.create(index: "idx_dogfood_at", on: "dogfood_event", columns: ["atMs"])
        }

        // The store's first summary table. Briefs lived only in the in-memory
        // PreparedSummaries, so a restart lost every card field (depth-1 amnesia)
        // and the v1 events.summaryText column was never written. A brief is a
        // fact ABOUT one event, so it keys on the event's rowid — the same
        // (session, latestId) identity PreparedSummaries enforces — and one row
        // per event means the table accumulates history as events do.
        //
        // Deliberately the seed schema of the product's retention layer (the
        // argument IR): topic / goal / happened / nextStep / question / risk are
        // the argument's fields, recap / proposal its spoken projection, and
        // callsign / provider / atMs its provenance. Future retention features
        // read THIS table; name new columns in those terms.
        m.registerMigration("v6_briefs") { db in
            try db.create(table: "brief") { t in
                // The events rowid this brief summarizes. INTEGER PRIMARY KEY,
                // so re-generating for the same event replaces (last write wins,
                // exactly as PreparedSummaries.put does in memory).
                t.column("eventRowid", .integer).primaryKey()
                t.column("sessionId", .text).notNull()
                t.column("atMs", .integer).notNull()
                t.column("topic", .text).notNull()
                t.column("goal", .text)
                t.column("happened", .text).notNull()
                t.column("nextStep", .text)
                t.column("question", .text)
                t.column("risk", .text)
                t.column("recap", .text)
                t.column("proposal", .text)
                t.column("callsign", .text)
                t.column("provider", .text).notNull()
            }
            try db.create(index: "idx_brief_session", on: "brief", columns: ["sessionId"])
            try db.create(index: "idx_brief_at", on: "brief", columns: ["atMs"])
        }

        // The ⌃⌃ briefing joins the argument: model-written why-plus-risk,
        // spoken only on request. Nullable by design — old rows fall back to
        // the card fields at composition time.
        m.registerMigration("v7_brief_rationale") { db in
            try db.alter(table: "brief") { t in
                t.add(column: "rationale", .text)
            }
        }

        // Each session keeps one voice for life (ruled 05 Aug): the same session
        // always sounds the same across runs, so the ear links a voice to a
        // stream of work before the callsign even lands — and disambiguates two
        // sessions on the same subject, which names alone cannot.
        m.registerMigration("v8_session_voice") { db in
            try db.create(table: "session_voice") { t in
                t.column("sessionId", .text).primaryKey()
                t.column("voiceId", .text).notNull()
                t.column("assignedAtMs", .integer).notNull()
            }
        }

        // The ⌃⌃ ladder's remaining rungs (ruled 05 Aug: findings → solution →
        // why). Nullable like rationale: older rows simply have shorter ladders.
        m.registerMigration("v9_brief_ladder") { db in
            try db.alter(table: "brief") { t in
                t.add(column: "findings", .text)
                t.add(column: "solution", .text)
            }
        }

        // Callsigns are spoken names, and TTS mangles joined compounds — the
        // frozen "facts-cache inventory" came out garbled every announcement
        // (ruled 06 Aug: plain words, no hyphens, three words at worst). This
        // normalizes separators in already-minted signs; the words themselves
        // are unchanged, so the name has not drifted — it is finally being
        // said correctly.
        m.registerMigration("v10_speakable_callsigns") { db in
            try db.execute(sql: """
                UPDATE session_callsign
                SET callsign = TRIM(REPLACE(REPLACE(callsign, '-', ' '), '_', ' '))
                """)
        }

        // The hub's written header (A/B'd 11 Aug, shipped 15 Aug): the
        // headline names the finding, the deck names what is left. Old rows
        // stay null and render the derived header, exactly as before.
        m.registerMigration("v11_brief_headline") { db in
            try db.alter(table: "brief") { t in
                t.add(column: "headline", .text)
                t.add(column: "deck", .text)
            }
        }

        // The pull requests a turn named, so the hub can link them (ruled
        // 18 Aug). Old rows stay null and the turn renders exactly as before,
        // which is also what a turn that opened no PR looks like — the two are
        // the same fact and share one representation.
        m.registerMigration("v12_brief_pull_requests") { db in
            try db.alter(table: "brief") { t in
                t.add(column: "pullRequests", .text)
            }
        }

        // Backfill (18 Aug, same day). v12 shipped the column and the first
        // filler asked the model for a URL copied verbatim; it filled 2 briefs
        // in 1,299, because assistants write "PR #117" and paste the URL once.
        // The reader is deterministic now, so every brief already in the table
        // has an answer sitting in the event it summarises — the same function
        // over the same text, which is a recomputation and not an invention.
        //
        // Without this the ruling only applies to turns that have not happened
        // yet, and the operator opens a hub that still lists none of the pull
        // requests it has been opening all day. That is the complaint that
        // produced this migration, and it was the right complaint.
        // v13 backfilled `pullRequests` from a regex over each turn's text.
        // The migration is retired rather than removed — GRDB records which
        // migrations have run, and deleting a registered name makes an already
        // migrated database refuse to open. It does nothing now, and v15 wipes
        // what it wrote.
        m.registerMigration("v13_backfill_pull_requests") { _ in }

        // The branch a turn was on. Already deterministic on `SessionBrief`
        // and thrown away at the door until now, because nothing read it — the
        // hub asks GitHub what pull request a BRANCH has, so this is the whole
        // input (ruled 18 Aug, after two text-scraping mechanisms failed).
        m.registerMigration("v14_brief_branch") { db in
            try db.alter(table: "brief") { t in
                t.add(column: "branch", .text)
            }
        }

        // Everything the scrapers wrote, cleared. Not "the wrong-looking ones"
        // — all of it: the column mixed pull requests a turn OPENED with ones
        // it merely mentioned, at 172 rows for 107 distinct pull requests, and
        // nothing in the data distinguishes them. One of them was a link to a
        // pull request that never existed. Data you cannot tell apart from
        // fabrication is not partly good.
        m.registerMigration("v15_clear_scraped_pull_requests") { db in
            try db.execute(sql: "UPDATE brief SET pullRequests = NULL")
        }

        // Give the old briefs their branch back, from the transcript the
        // branch came from originally — recovery, not invention. Only for
        // sessions whose transcript names exactly ONE branch: a session that
        // moved between worktrees does not say which turn sat where, and
        // attributing them all to the first branch found would hand some turns
        // another branch's pull request. Unanimous or nothing.
        m.registerMigration("v16_backfill_brief_branch") { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT b.rowid AS briefRowid, e.transcriptPath AS path
                FROM brief b JOIN events e ON e.rowid = b.eventRowid
                WHERE b.branch IS NULL AND e.transcriptPath IS NOT NULL
                """)
            var branchByPath: [String: String?] = [:]
            for row in rows {
                guard let path: String = row["path"] else { continue }
                let branch: String?
                if let cached = branchByPath[path] { branch = cached }
                else {
                    branch = TranscriptArchive.soleBranch(in: URL(fileURLWithPath: path))
                    branchByPath[path] = branch
                }
                guard let branch else { continue }
                try db.execute(sql: "UPDATE brief SET branch = ? WHERE rowid = ?",
                               arguments: [branch, row["briefRowid"] as Int64])
            }
        }

        // A callsign with a vowelless word in it was never sayable, and the
        // freeze made that permanent — "promotions stlth" (STLTH is a brand
        // spelled without vowels) sat frozen on a session for its whole life.
        // The gate that stops it being minted is `Callsign.isSpeakable`; this
        // clears the ones minted before the gate existed.
        //
        // DELETED rather than rewritten. A callsign is frozen because a name
        // that drifts is not a name — but the freeze is only worth defending
        // for a name that was valid to begin with, and there is no honest way
        // to rewrite this one here: the topic it was minted from is a fact
        // about a turn, not about the session, and the row does not carry it.
        // Dropping the row un-freezes the session, so it mints again at its
        // next summary, through the gate.
        //
        // Written hours before the spoken callsign was dropped altogether
        // (18 Aug, Coordinator.strippingModelLabels), which makes this a
        // tidy-up rather than a repair: nothing says these names out loud any
        // more. It stays because the stored name still seeds the recogniser's
        // lexicon and still shows in the grid for a session whose tab has no
        // title yet, and an unsayable name is no better in a lexicon.
        // Named "v12" until 23 Aug even though it registers after v16 —
        // GRDB orders migrations by registration order, never by the
        // number in the name, so the mislabel never affected correctness,
        // only readability (found in the store-riders cleanup pass).
        // Renaming an already-applied migration is not free: GRDB tracks
        // applied migrations by name in `grdb_migrations`, so this one
        // re-runs once on any machine that already had "v12_vowelless_
        // callsigns" recorded — safe here specifically because the body
        // is idempotent (it only deletes rows that are STILL unspeakable,
        // and the minting path that could ever produce one was removed
        // the same day this migration was written, per the comment
        // above), not safe as a general pattern for renaming migrations.
        m.registerMigration("v17_vowelless_callsigns") { db in
            for row in try Row.fetchAll(db, sql: "SELECT sessionId, callsign FROM session_callsign") {
                let callsign: String = row["callsign"]
                guard callsign.split(separator: " ")
                    .contains(where: { !Callsign.isSpeakable(String($0)) })
                else { continue }
                try db.execute(sql: "DELETE FROM session_callsign WHERE sessionId = ?",
                               arguments: [row["sessionId"] as String])
            }
        }

        // Every session gets TWO voices, not one: an ElevenLabs voice and a system
        // voice, each assigned round-robin from its own roster. ElevenLabs is used
        // whenever it is available; when it is not — no key, or the render fails —
        // the session falls back to ITS OWN system voice, the same one every time.
        //
        // A redundancy rather than a mode switch, which is what makes it work
        // identically with or without a key: the only difference is which of the
        // session's two voices you hear. It also keeps "the voice says who" true
        // through a fallback. Before this, a degraded read used one machine-wide
        // default, so every session that fell back became the same person.
        //
        // Nullable, and backfilled on next ask rather than here: the system seed
        // reads the installed voices, which is not something a migration should
        // reach for.
        m.registerMigration("v17_session_system_voice") { db in
            try db.alter(table: "session_voice") { t in
                t.add(column: "systemVoiceId", .text)
            }
        }

        // Rows minted from the single mixed roster carry an APPLE id in the cloud
        // column. Left alone they would never use ElevenLabs again — the chain
        // reads "no cloud voice" and skips it — which is the opposite of the rule
        // that ElevenLabs is used whenever it is available.
        //
        // So the Apple id becomes the session's SYSTEM voice, which is what it
        // has actually been for weeks, and the cloud column is emptied so the
        // next ask mints a real one. Moved rather than dropped, and the same
        // shape as v12_vowelless_callsigns: make the row re-mint instead of
        // rewriting it into a guess.
        m.registerMigration("v18_apple_ids_out_of_the_cloud_column") { db in
            try db.execute(sql: """
                UPDATE session_voice
                   SET systemVoiceId = COALESCE(systemVoiceId, voiceId),
                       voiceId = ''
                 WHERE voiceId LIKE 'com.apple.%'
                """)
        }

        m.registerMigration("v19_transcription_outcome") { db in
            try db.alter(table: "utterances") { t in
                t.add(column: "transcriptionOutcome", .text)
                t.add(column: "captureId", .text)
            }
        }
        // Which ⌃⌃ rungs were SPOKEN for an event, with the exact text. A
        // fact about the user, like the cursor, not about the brief: the reply
        // that answers a turn quotes everything the user heard of it
        // (`HeardContext`), and until 13 Sep pulls left no record, so the
        // quote stopped at the announcement while the user had walked the
        // whole ladder. Ruled 13 Sep: "rung 0 through rung n, concatenated
        // into a paragraph." Stored as spoken, not recomposed from the brief
        // at reply time, so the quote cannot drift from what was said.
        m.registerMigration("v20_ladder_heard") { db in
            try db.create(table: "ladder_heard") { t in
                t.column("eventRowid", .integer).notNull()
                t.column("sessionId", .text).notNull()
                t.column("kind", .text).notNull()
                t.column("spoken", .text).notNull()
                t.column("atMs", .integer).notNull()
                t.primaryKey(["eventRowid", "kind"])
            }
        }
        m.registerMigration("v20_managed_summary_binding") { db in
            try db.execute(sql: """
                CREATE TABLE event_summary_source (
                    eventId TEXT PRIMARY KEY NOT NULL REFERENCES events(id),
                    source BLOB NOT NULL
                );
                CREATE TABLE brief_receipt (
                    eventRowid INTEGER PRIMARY KEY REFERENCES brief(eventRowid),
                    receipt BLOB NOT NULL
                );
                """)
        }
        m.registerMigration("v21_earlier_this_turn") { db in
            // What the agent said before its final message, when the source
            // knew it at ingest (a polled provider). File-based harnesses
            // leave it null and the transcript is read at announce time.
            try db.execute(sql: "ALTER TABLE events ADD COLUMN earlierThisTurn TEXT")
            try db.execute(sql: "DROP VIEW latest_per_session")
            try db.execute(sql: """
                CREATE VIEW latest_per_session AS
                SELECT sessionId, max(rowid) AS latestId, hookEvent, createdAtMs,
                       cwd, tty, promptId, transcriptPath, lastAssistantMessage,
                       notificationMatcher, summaryText, earlierThisTurn
                FROM events GROUP BY sessionId
                """)
        }
        m.registerMigration("v22_typed_drafts") { db in
            // Half-written typed messages (ruled 17 Sep 2026: "I don't like
            // losing half-written messages"). One row per session, written
            // as you type, gone when sent. Same file, same durability as the
            // utterances: a crash keeps everything but the last few hundred
            // milliseconds.
            try db.execute(sql: """
                CREATE TABLE typed_drafts (
                    sessionId TEXT PRIMARY KEY NOT NULL,
                    text TEXT NOT NULL,
                    updatedAtMs INTEGER NOT NULL
                )
                """)
        }
        m.registerMigration("v23_event_entrypoint") { db in
            // Who started the session, recorded by the hook from Claude
            // Code's own environment. Until now the only record was the
            // `entrypoint` line of the conversation file, and a `claude -p`
            // run with --no-session-persistence writes no file: nothing said
            // it was a machine's run, so it got a row and was read aloud
            // (16 Dec 2026: ten rows from two runs of a five-way reviewer).
            // Nullable on purpose, like `tty`: a row written before this is
            // unknown, and the file answers for it.
            try db.execute(sql: "ALTER TABLE events ADD COLUMN entrypoint TEXT")
            try db.execute(sql: "DROP VIEW latest_per_session")
            try db.execute(sql: """
                CREATE VIEW latest_per_session AS
                SELECT sessionId, max(rowid) AS latestId, hookEvent, createdAtMs,
                       cwd, tty, promptId, transcriptPath, lastAssistantMessage,
                       notificationMatcher, summaryText, earlierThisTurn, entrypoint
                FROM events GROUP BY sessionId
                """)
        }
        return m
    }

    /// Emitted as SQL for the shell hook, so the hook can create the schema on a
    /// cold machine without the app having run first.
    public static func bootstrapSQL() throws -> String {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vd-bootstrap-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = try QueueStore(url: tmp)
        return try store.dbQueue.read { db in
            try String.fetchAll(db, sql: """
                SELECT sql FROM sqlite_master WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite_%'
                """).joined(separator: ";\n") + ";"
        }
    }

    // MARK: - Writes

    /// Insert an event. Returns nil if it was a duplicate (same session + promptId),
    /// which is the normal outcome for a re-fired hook.
    @discardableResult
    public func insert(event: QueuedEvent, summarySource: GatewaySource? = nil) throws -> QueuedEvent? {
        try dbQueue.write { db in
            do {
                try event.insert(db)
            } catch let error as DatabaseError where error.resultCode == .SQLITE_CONSTRAINT {
                return nil
            }
            if let summarySource {
                try Self.bindSummarySource(summarySource, eventId: event.id, db: db)
            }
            return event
        }
    }

    /// Insert a turn the APP wrote, with its brief, in ONE transaction.
    ///
    /// Every other event here is read off a hook and describes something a
    /// session did; this is the other kind — a turn whose words the app already
    /// knows, so there is nothing to summarize. Today there is exactly one: the
    /// greeting a freshly launched agent wears (`LaunchGreeting`).
    ///
    /// The transaction is the point, not tidiness. Between an event landing and
    /// its brief landing, that event is simply a waiting session with no brief,
    /// and the announcer's prewarm — which runs on a five-second timer and takes
    /// whatever it finds — would answer it the only way it knows: with a model
    /// call, on a session that has said nothing, producing a summary of an empty
    /// transcript. Written together, the brief is never absent, and the restore
    /// path (`restoredSummary`) reads the words the app authored for free.
    ///
    /// Returns the event's rowid — the identity a brief is keyed by — or nil if
    /// the event was a duplicate, in which case nothing was written at all.
    @discardableResult
    public func insert(
        event: QueuedEvent, brief: SessionBrief, provider: String,
        callsign: String? = nil, at: Date = Date()
    ) throws -> Int64? {
        try dbQueue.write { db in
            do {
                try event.insert(db)
            } catch let error as DatabaseError where error.resultCode == .SQLITE_CONSTRAINT {
                return nil
            }
            let rowid = db.lastInsertedRowID
            try QueueStore.briefRow(
                brief, sessionId: event.sessionId, eventRowid: rowid,
                provider: provider, callsign: callsign, at: at).save(db)
            return rowid
        }
    }

    /// Retire everything still waiting for a session.
    ///
    /// Used for both supersession (a newer turn arrived) and self-answering (the
    /// user typed into that session). Rows are marked, never deleted — knowing
    /// what was skipped is part of the record.
    ///
    /// `includeAnnounced` covers the case that matters for catching up: if you have
    /// since typed into a session, the agent is no longer the last turn there and
    /// the session is not waiting on you, so replaying its summary later would be
    /// describing a conversation you have already moved past.
    @discardableResult
    public func supersedePending(
        sessionId: String, before: Int64? = nil, includeAnnounced: Bool = false
    ) throws -> Int {
        try dbQueue.write { db in
            var pending = EventStatus.pendingAnnouncement.map { $0.rawValue }
            if includeAnnounced { pending.append(EventStatus.announced.rawValue) }
            var sql = """
                UPDATE events SET status = 'superseded'
                WHERE sessionId = ? AND status IN (\(pending.map { _ in "?" }.joined(separator: ",")))
                """
            var arguments: [DatabaseValueConvertible] = [sessionId] + pending
            if let before {
                sql += " AND createdAtMs < ?"
                arguments.append(before)
            }
            // Log which rows were retired and by what rule. This is the one path
            // with no observability, and it is where every "nothing waiting" bug so
            // far has actually happened: rows are retired correctly-looking code
            // and nobody can see which rule did it.
            let doomed = try String.fetchAll(
                db, sql: sql.replacingOccurrences(
                    of: "UPDATE events SET status = 'superseded'", with: "SELECT id FROM events"),
                arguments: StatementArguments(arguments))
            try db.execute(sql: sql, arguments: StatementArguments(arguments))
            if !doomed.isEmpty {
                QueueStore.trace?("superseded \(doomed.map { $0.prefix(8) }.joined(separator: ",")) "
                    + "session=\(sessionId.prefix(8)) before=\(before.map(String.init) ?? "any") "
                    + "includeAnnounced=\(includeAnnounced)")
            }
            return db.changesCount
        }
    }

    public func update(event: QueuedEvent) throws {
        try dbQueue.write { db in try event.update(db) }
    }

    public func update(utterance: Utterance) throws {
        try dbQueue.write { db in try utterance.save(db) }
    }

    /// Cross the irreversible delivery boundary exactly once.
    ///
    /// A read followed by `update(utterance:)` is not a claim: two countdown
    /// callbacks can both read `.ready` before either writes `.dispatching`,
    /// and both will then type the same words. The status predicate and the
    /// transition live in ONE SQLite statement, so the database serializes the
    /// decision across tasks and processes. Only its winner may call a
    /// transport.
    @discardableResult
    public func claimForDispatch(
        utteranceId: String, targetKind: TransportKind, sessionId: String,
        pid: Int?, tty: String?, atMs: Int64
    ) throws -> Bool {
        try dbQueue.write { db in
            try db.execute(
                sql: """
                    UPDATE utterances
                    SET status = ?, targetKind = ?, targetSessionId = ?,
                        targetPid = ?, targetTty = ?,
                        dispatchAttempts = dispatchAttempts + 1,
                        lastDispatchAtMs = ?
                    WHERE id = ? AND status = ?
                    """,
                arguments: [
                    UtteranceStatus.dispatching.rawValue, targetKind.rawValue, sessionId,
                    pid, tty, atMs, utteranceId, UtteranceStatus.ready.rawValue,
                ])
            return db.changesCount == 1
        }
    }

    /// Cancel only while the utterance is still on the reversible side of the
    /// same boundary. A late Don't Send must never overwrite `.dispatching`
    /// after the transport has already won the claim.
    @discardableResult
    public func discardIfReady(utteranceId: String) throws -> Bool {
        try dbQueue.write { db in
            try db.execute(
                sql: "UPDATE utterances SET status = ? WHERE id = ? AND status = ?",
                arguments: [UtteranceStatus.discarded.rawValue, utteranceId,
                            UtteranceStatus.ready.rawValue])
            return db.changesCount == 1
        }
    }

    // MARK: - Reads

    public func events(status: EventStatus? = nil, limit: Int = 50) throws -> [QueuedEvent] {
        try dbQueue.read { db in
            var request = QueuedEvent.order(Column("createdAtMs").desc).limit(limit)
            if let status {
                request = QueuedEvent
                    .filter(Column("status") == status.rawValue)
                    .order(Column("createdAtMs").desc)
                    .limit(limit)
            }
            return try request.fetchAll(db)
        }
    }

    public func utterance(id: String) throws -> Utterance? {
        try dbQueue.read { db in try Utterance.fetchOne(db, key: id) }
    }

    // MARK: - Typed drafts (17 Sep 2026)

    /// Keep what is on the typed line for a session. Empty text is the
    /// absence of a draft and deletes the row, so "cleared" and "never
    /// typed" are one state.
    public func saveDraft(_ text: String, session: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        try dbQueue.write { db in
            if trimmed.isEmpty {
                try db.execute(sql: "DELETE FROM typed_drafts WHERE sessionId = ?", arguments: [session])
            } else {
                try db.execute(
                    sql: """
                        INSERT INTO typed_drafts (sessionId, text, updatedAtMs) VALUES (?, ?, ?)
                        ON CONFLICT(sessionId) DO UPDATE SET text = excluded.text, updatedAtMs = excluded.updatedAtMs
                        """,
                    arguments: [session, text, Int64(Date().timeIntervalSince1970 * 1000)])
            }
        }
    }

    /// The draft for a session, or nil.
    public func draft(session: String) throws -> String? {
        try dbQueue.read { db in
            try String.fetchOne(db, sql: "SELECT text FROM typed_drafts WHERE sessionId = ?", arguments: [session])
        }
    }

    public func clearDraft(session: String) throws {
        try dbQueue.write { db in
            try db.execute(sql: "DELETE FROM typed_drafts WHERE sessionId = ?", arguments: [session])
        }
    }

    /// Every draft, newest first: what Recents will list one day, and what
    /// a test reads back after a reopen.
    public func drafts() throws -> [(session: String, text: String, updatedAtMs: Int64)] {
        try dbQueue.read { db in
            try Row.fetchAll(db, sql: "SELECT sessionId, text, updatedAtMs FROM typed_drafts ORDER BY updatedAtMs DESC")
                .map { ($0["sessionId"], $0["text"], $0["updatedAtMs"]) }
        }
    }

    /// The first thing the user said to a session through this app, or nil.
    /// A remote agent has no transcript on this Mac to read an opening from;
    /// the utterance the app dispatched is the same fact from the other side.
    public func firstUtteranceText(to sessionId: String) throws -> String? {
        try dbQueue.read { db in
            try String.fetchOne(db, sql: """
                SELECT transcriptText FROM utterances
                WHERE targetSessionId = ? AND transcriptText IS NOT NULL AND transcriptText != ''
                ORDER BY createdAtMs ASC LIMIT 1
                """, arguments: [sessionId])
        }
    }

    public func utterances(status: UtteranceStatus? = nil, limit: Int = 50) throws -> [Utterance] {
        try dbQueue.read { db in
            var request = Utterance.order(Column("createdAtMs").desc).limit(limit)
            if let status {
                request = Utterance
                    .filter(Column("status") == status.rawValue)
                    .order(Column("createdAtMs").desc)
                    .limit(limit)
            }
            return try request.fetchAll(db)
        }
    }

    /// How many sessions are waiting to be heard.
    ///
    /// This used to add in utterances stuck mid-flight, which made the badge read
    /// "3 waiting" while there was nothing at all to announce — so tapping did
    /// nothing and the app looked broken. Replies in limbo are a real problem, but
    /// they are a different problem, and a number labelled "waiting" next to a key
    /// that plays announcements has to mean announcements. See `unsentReplyCount`.
    ///
    /// Defined positively, as exactly the rows `nextToAnnounce` would offer. It used
    /// to be everything NOT in a terminal set, which reported 52 when two rows were
    /// actually waiting: `announced` was never terminal, and `superseded` was added
    /// later without anyone remembering to exclude it. A negative filter over an
    /// enum you keep extending grows wrong every time it is extended, silently.
    /// Replies that were recorded and never confirmed as delivered. Surfaced apart
    /// from the waiting count because the action they want is different.
    public func unsentReplyCount() throws -> Int {
        try dbQueue.read { db in
            try Utterance
                .filter(UtteranceStatus.inFlight.map(\.rawValue).contains(Column("status")))
                .fetchCount(db)
        }
    }

    /// Set by the app so retirements explain themselves.
    public nonisolated(unsafe) static var trace: (@Sendable (String) -> Void)?

    /// Sessions waiting on you, newest first.
    ///
    /// The whole model in one query. A session is waiting when its latest event is a
    /// Stop that you have neither heard through nor dismissed. Nothing is stored:
    /// supersession is "not the latest", and typing into a session stops it waiting
    /// because the user_prompt_submit is simply a later event.
    ///
    /// No tty filter. Recording the hook's controlling terminal looked like a way
    /// to spot machine-driven runs, and it is not: a hook spawned by a real
    /// interactive session records "??" just as a `claude -p` run does, because
    /// neither hook process has a terminal of its own. Filtering on it hid live
    /// conversations, which is the one failure that must never happen here. Whether
    /// a session is machine-driven is decided by liveness, in the Coordinator, where
    /// the agents API is available.
    ///
    /// Ordered by rowid, never by timestamp. Wall-clock time is stamped
    /// independently by each short-lived hook process and is not monotonic — Kafka
    /// orders by offset for exactly this reason, and a clock step silently loses the
    /// newer write. rowids are assigned under the writer lock and cannot tie.
    ///
    /// Carries the stored brief's composed topic (v6 `brief`, joined on the
    /// latest event's rowid) so the grid can label rows with the 3–6-word
    /// composed field instead of a prose prefix. Per-event, not per-session:
    /// a newer turn with no brief yet is nil, never last turn's label.
    /// ONE list, ONE predicate: undismissed. Each row carries its own heard
    /// edge, so "should this be announced" is a filter on the list, not a
    /// second query.
    ///
    /// It used to be `latestId > max(heardThrough, dismissedThrough)`, which
    /// collapsed two different questions — "has this been told to me" and
    /// "have I dealt with it" — into one predicate. Right for announcing,
    /// wrong for the lamp: the act of listening extinguished the row and
    /// zeroed the badge with the answer still owed (Robert, 12 Aug: "read is
    /// not the same as idle — it can be read and still waiting on you";
    /// app.log: "announce: spoke via elevenlabs" → "menubar: count=0
    /// (quiet)" seconds apart). The same species as isPaused conflating
    /// paused-with-finished, in SQL.
    ///
    /// A session leaves this list three ways, all of them the user's:
    /// a reply is DELIVERED (the dispatch arms advance dismissedThrough),
    /// the lamp is clicked ("I don't care about this one"), or the session
    /// dies and the sweep retires it. Hearing is not on that list: hearing
    /// only flips `heard`, which stops the re-announcement and nothing else.
    // MARK: - Reads that only change when the database does

    /// The hottest reads, answered again only when the database has changed.
    ///
    /// Measured 30 Sep: the 1.5 s poll, the grid and the hub mirror ran the
    /// `latest_per_session` view queries about fifty times a minute between
    /// them, 12 ms each, almost always against a database nobody had written.
    /// The key is exact, not a timeout, so nothing read here is ever stale:
    /// `PRAGMA data_version` moves when ANY other connection commits (the
    /// tbase CLI, another store in this process), and `total_changes()` moves
    /// on every row this connection writes, which data_version deliberately
    /// does not report. Both cost microseconds. Liveness, sweeps and anything
    /// that depends on the clock are outside this and still run every call.
    private final class ReadMemo: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (token: String, value: any Sendable)] = [:]
        func get<T>(_ key: String, _ token: String) -> T? {
            lock.lock(); defer { lock.unlock() }
            guard let hit = entries[key], hit.token == token else { return nil }
            return hit.value as? T
        }
        func put(_ key: String, _ token: String, _ value: any Sendable) {
            lock.lock(); entries[key] = (token, value); lock.unlock()
        }
    }
    private let reads = ReadMemo()

    static func changeToken(_ db: Database) throws -> String {
        let version = try Int64.fetchOne(db, sql: "PRAGMA data_version") ?? 0
        let written = try Int64.fetchOne(db, sql: "SELECT total_changes()") ?? 0
        return "\(version)|\(written)"
    }

    private func memoRead<T: Sendable>(_ key: String, _ fetch: (Database) throws -> T) throws -> T {
        try dbQueue.read { db in
            let token = try Self.changeToken(db)
            if let hit: T = reads.get(key, token) { return hit }
            let value = try fetch(db)
            reads.put(key, token, value)
            return value
        }
    }

    public func waitingSessions(limit: Int = 200) throws -> [WaitingSession] {
        try memoRead("waitingSessions|\(limit)") { db in
            try WaitingSession.fetchAll(db, sql: """
                SELECT l.sessionId, l.latestId, l.createdAtMs, l.cwd, l.tty,
                       l.promptId, l.transcriptPath, l.lastAssistantMessage,
                       l.notificationMatcher, l.summaryText, l.hookEvent, l.earlierThisTurn,
                       l.entrypoint,
                       cs.callsign, b.topic AS briefTopic,
                       c.heardThrough AS heardThrough
                FROM latest_per_session l
                LEFT JOIN session_cursor c ON c.sessionId = l.sessionId
                LEFT JOIN session_callsign cs ON cs.sessionId = l.sessionId
                LEFT JOIN brief b ON b.eventRowid = l.latestId
                WHERE l.hookEvent = ?
                  AND l.latestId > coalesce(c.dismissedThrough, 0)
                ORDER BY l.latestId DESC
                LIMIT ?
                """, arguments: [HookEventKind.stop.rawValue, limit])
        }
    }

    /// The turns that wait under the lamp rule (ruling 7, 30 Nov 2026): the
    /// last undismissed turn of each agent in the on file, and each turn that
    /// arrived since the first day.
    ///
    /// The lamp rule is the condition of the query, and the limit is counted
    /// after `keep` (ruling 8, 2 Dec 2026). `waitingSessions` takes the
    /// newest 200 rows before any filter runs. Measured 1 Dec 2026 on
    /// Robert's Mac: 189 of those 200 were scheduled runs that the filter
    /// then removed, row 200 was 6.8 days old, and 4 of 15 lit agents with an
    /// owed turn were at ranks 291 to 3047. A lit agent left the list about 7
    /// days after its last turn, and ruling 7 says no age turns a lamp off.
    ///
    /// - `on`: the on file. No limit: the person chose each one, and each
    ///   has at most one row here.
    /// - `since`: the first day. Rows this new are read newest first, and
    ///   `limit` counts only the rows `keep` accepts, so scheduled runs
    ///   cannot push a person's agent out.
    /// - `keep`: which rows are a person's agent. It is the caller's, because
    ///   the answer is in the transcript and not in this database.
    ///
    /// Newest first, like `waitingSessions`.
    public func litWaitingSessions(
        on: Set<String>, since: Date, limit: Int = 200,
        keep: (WaitingSession) -> Bool
    ) throws -> [WaitingSession] {
        let sinceMs = Int64(since.timeIntervalSince1970 * 1000)
        let ids = on.sorted()
        // One entry, and the lamp rule rides the token: a lamp click must not
        // be answered from the rows of the rule before it.
        let variant = "\(limit)|\(sinceMs)|\(ids.joined(separator: ","))"
        let select = """
            SELECT l.sessionId, l.latestId, l.createdAtMs, l.cwd, l.tty,
                   l.promptId, l.transcriptPath, l.lastAssistantMessage,
                   l.notificationMatcher, l.summaryText, l.hookEvent, l.earlierThisTurn,
                   l.entrypoint,
                   cs.callsign, b.topic AS briefTopic,
                   c.heardThrough AS heardThrough
            FROM latest_per_session l
            LEFT JOIN session_cursor c ON c.sessionId = l.sessionId
            LEFT JOIN session_callsign cs ON cs.sessionId = l.sessionId
            LEFT JOIN brief b ON b.eventRowid = l.latestId
            WHERE l.hookEvent = ?
              AND l.latestId > coalesce(c.dismissedThrough, 0)
            """
        return try dbQueue.read { db in
            let token = try Self.changeToken(db) + "|" + variant
            if let hit: [WaitingSession] = reads.get("litWaitingSessions", token) { return hit }
            let idList = String(data: try JSONEncoder().encode(ids), encoding: .utf8) ?? "[]"
            var rows = try WaitingSession.fetchAll(db, sql: select + """

                  AND l.sessionId IN (SELECT value FROM json_each(?))
                """, arguments: [HookEventKind.stop.rawValue, idList]).filter(keep)
            let recent = try WaitingSession.fetchCursor(db, sql: select + """

                  AND l.createdAtMs >= ?
                  AND l.sessionId NOT IN (SELECT value FROM json_each(?))
                ORDER BY l.latestId DESC
                """, arguments: [HookEventKind.stop.rawValue, sinceMs, idList])
            var kept = 0
            while kept < limit, let row = try recent.next() {
                guard keep(row) else { continue }
                rows.append(row)
                kept += 1
            }
            rows.sort { $0.latestId > $1.latestId }
            reads.put("litWaitingSessions", token, rows)
            return rows
        }
    }

    /// How many sessions are waiting ON THE USER. Identical predicate to
    /// `waitingSessions`, so the badge and the keypress can never disagree —
    /// they used to, and the badge read "2 waiting" while nothing could be
    /// played.
    public func pendingCount() throws -> Int {
        try waitingSessions().count
    }

    /// Advance a cursor. The only write in the model, and therefore the only thing
    /// that can be wrong, so it says what it did.
    public func advanceCursor(
        sessionId: String, heardThrough: Int64? = nil, dismissedThrough: Int64? = nil
    ) throws {
        try dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO session_cursor (sessionId, heardThrough, dismissedThrough, heardAtMs)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(sessionId) DO UPDATE SET
                    heardThrough = max(coalesce(heardThrough, 0), coalesce(excluded.heardThrough, 0)),
                    dismissedThrough = max(coalesce(dismissedThrough, 0), coalesce(excluded.dismissedThrough, 0)),
                    heardAtMs = coalesce(excluded.heardAtMs, heardAtMs)
                """, arguments: [sessionId, heardThrough, dismissedThrough,
                                  heardThrough == nil ? nil
                                      : Int64(Date().timeIntervalSince1970 * 1000)])
        }
        QueueStore.trace?("cursor \(sessionId.prefix(8)) heard=\(heardThrough.map(String.init) ?? "-") "
                          + "dismissed=\(dismissedThrough.map(String.init) ?? "-")")
    }

    /// The session whose cursor was advanced most recently by hearing something,
    /// provided that event is still its latest. One query, no scan over statuses.
    public func mostRecentlyHeard(since cutoffMs: Int64) throws -> WaitingSession? {
        try dbQueue.read { db in
            try WaitingSession.fetchOne(db, sql: """
                SELECT l.sessionId, l.latestId, l.createdAtMs, l.cwd, l.tty,
                       l.promptId, l.transcriptPath, l.lastAssistantMessage,
                       l.notificationMatcher, l.summaryText, l.hookEvent, l.earlierThisTurn,
                       l.entrypoint,
                       cs.callsign
                FROM session_cursor c
                JOIN latest_per_session l ON l.sessionId = c.sessionId
                LEFT JOIN session_callsign cs ON cs.sessionId = l.sessionId
                WHERE c.heardThrough IS NOT NULL
                  AND c.heardThrough = l.latestId
                  AND c.heardAtMs >= ?
                ORDER BY c.heardAtMs DESC
                LIMIT 1
                """, arguments: [cutoffMs])
        }
    }

    /// Latest per session regardless of BOTH cursors — dismissed included.
    /// (Previously "waitingSessionsIncludingHeard", a name that stopped
    /// meaning anything once waiting() itself included heard rows.) Used by
    /// the quiet band, which shows even sessions you have dealt with, and by
    /// reply paths that must find a session you dismissed moments ago.
    public func allKnownSessions(limit: Int = 500) throws -> [WaitingSession] {
        try memoRead("allKnownSessions|\(limit)") { db in
            try WaitingSession.fetchAll(db, sql: """
                SELECT l.sessionId, l.latestId, l.createdAtMs, l.cwd, l.tty,
                       l.promptId, l.transcriptPath, l.lastAssistantMessage,
                       l.notificationMatcher, l.summaryText, l.hookEvent, l.earlierThisTurn,
                       l.entrypoint,
                       cs.callsign, b.topic AS briefTopic
                FROM latest_per_session l
                LEFT JOIN session_callsign cs ON cs.sessionId = l.sessionId
                LEFT JOIN brief b ON b.eventRowid = l.latestId
                ORDER BY l.latestId DESC LIMIT ?
                """, arguments: [limit])
        }
    }

    /// One session's latest event, whatever its age: `allKnownSessions` for a
    /// single id, without that list's limit.
    ///
    /// The reply path looked its target up in `allKnownSessions()`, which is
    /// the newest 500 sessions. On a machine with scheduled runs that is about
    /// a week (measured 14 Sep: 502 sessions in a week, 460 of them cron jobs),
    /// so a reply to an older agent found "no target" and kept the words in
    /// the unsent log. That did not show while such an agent had no lamp. It
    /// has one now (ruling 7, 30 Nov 2026), and a lit agent takes a reply at
    /// any age.
    public func knownSession(_ sessionId: String) throws -> WaitingSession? {
        try dbQueue.read { db in
            try WaitingSession.fetchOne(db, sql: """
                SELECT l.sessionId, l.latestId, l.createdAtMs, l.cwd, l.tty,
                       l.promptId, l.transcriptPath, l.lastAssistantMessage,
                       l.notificationMatcher, l.summaryText, l.hookEvent, l.earlierThisTurn,
                       l.entrypoint,
                       cs.callsign, b.topic AS briefTopic
                FROM latest_per_session l
                LEFT JOIN session_callsign cs ON cs.sessionId = l.sessionId
                LEFT JOIN brief b ON b.eventRowid = l.latestId
                WHERE l.sessionId = ?
                """, arguments: [sessionId])
        }
    }

    /// The session's most recent finished turn, regardless of cursors and
    /// regardless of what came after it.
    ///
    /// This is the "hear it again" query. The waiting query is deliberately strict —
    /// unheard Stops only — but an explicit request from a review page means "read
    /// me this session's last summary", and that stays answerable after you have
    /// heard it, dismissed it, or typed since.
    /// The full session id a short one names, when it names exactly one.
    ///
    /// A page's footer carries the 8-character slug when the page was claimed by
    /// its path, which is most pages under the agents tree. `latestStop` is an
    /// exact lookup on the full id, so those footers resolved to nothing and the
    /// Discuss button told you the running agent was gone (measured on 107 pages
    /// already written, which cannot be re-stamped).
    ///
    /// Ambiguity refuses rather than guesses: two sessions sharing a prefix is
    /// rare and picking one would open the wrong conversation, which is worse
    /// than the invitation the caller falls back to.
    public func sessionId(matching prefix: String) throws -> String? {
        // 64, not 36: a full UUID is exactly 36 characters, so `< 36` refused
        // the one input that is not a prefix at all. The bound is a sanity
        // limit on a string that arrives from a URL, matching the hook's.
        guard !prefix.isEmpty, prefix.count <= 64,
              prefix.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return nil }
        return try dbQueue.read { db in
            let ids = try String.fetchAll(db, sql: """
                SELECT DISTINCT sessionId FROM events
                WHERE sessionId LIKE ? ESCAPE '\\' LIMIT 2
                """, arguments: [prefix + "%"])
            return ids.count == 1 ? ids.first : nil
        }
    }

    /// The newest Stop this session recorded, or nil if it has none.
    ///
    /// The GROUP BY is load-bearing. `max()` with no grouping is an aggregate
    /// over the whole table, and SQLite answers an aggregate over zero rows with
    /// ONE row of NULLs rather than no rows at all. `fetchOne` then hands the
    /// decoder a NULL where a String is required and this throws, for a session
    /// that simply has no events. Invisible while every caller already knew the
    /// session had briefs; it surfaced the moment hubs were asked for sessions
    /// that never fired a hook, which is every Codex session there is.
    public func latestStop(for sessionId: String) throws -> WaitingSession? {
        try dbQueue.read { db in
            try WaitingSession.fetchOne(db, sql: """
                SELECT e.sessionId, max(e.rowid) AS latestId, e.createdAtMs, e.cwd,
                       e.tty, e.promptId, e.transcriptPath, e.lastAssistantMessage,
                       e.notificationMatcher, e.summaryText, e.hookEvent, e.earlierThisTurn,
                       e.entrypoint,
                       cs.callsign
                FROM events e
                LEFT JOIN session_callsign cs ON cs.sessionId = e.sessionId
                WHERE e.sessionId = ? AND e.hookEvent = ?
                GROUP BY e.sessionId
                """, arguments: [sessionId, HookEventKind.stop.rawValue])
        }
    }

    /// Every session that has ever finished a turn: one Stop under its id,
    /// whether a hook wrote it or the spool did for a remote agent. One query
    /// for the whole grid, on the (sessionId, hookEvent) index; the events
    /// table holds ~20k rows and this answers in a millisecond.
    ///
    /// This is the fact a lit row's tap decides on (card or door). It is
    /// deliberately not `latest_per_session`, whose latest event for a
    /// working session is the prompt you just sent, and not the waiting
    /// list, which a delivered reply removes the session from.
    public func sessionsWithARecordedTurn() throws -> Set<String> {
        try memoRead("sessionsWithARecordedTurn") { db in
            Set(try String.fetchAll(db, sql: """
                SELECT DISTINCT sessionId FROM events WHERE hookEvent = ?
                """, arguments: [HookEventKind.stop.rawValue]))
        }
    }

    /// The newest turn boundary each session recorded — one query for the
    /// whole grid rather than one per row. `UserPromptSubmit` means the agent
    /// was handed work; `Stop` means it finished. Whichever is newer is the
    /// session's current edge. Subagent stops are deliberately excluded: a
    /// sub-agent finishing says nothing about the parent turn.
    public func latestTurnBoundaries() throws -> [String: SessionActivity.TurnBoundary] {
        try memoRead("latestTurnBoundaries") { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT sessionId, hookEvent, MAX(createdAtMs) AS atMs
                FROM events
                WHERE hookEvent IN (?, ?)
                GROUP BY sessionId
                """, arguments: [
                HookEventKind.userPromptSubmit.rawValue, HookEventKind.stop.rawValue])
            var out: [String: SessionActivity.TurnBoundary] = [:]
            for row in rows {
                guard let id: String = row["sessionId"],
                      let raw: String = row["hookEvent"],
                      let kind = HookEventKind(rawValue: raw),
                      let atMs: Int64 = row["atMs"] else { continue }
                out[id] = SessionActivity.TurnBoundary(
                    kind: kind, at: Date(timeIntervalSince1970: Double(atMs) / 1000))
            }
            return out
        }
    }

    public func cursor(for sessionId: String) throws -> SessionCursor? {
        try dbQueue.read { db in try SessionCursor.fetchOne(db, key: sessionId) }
    }

    // MARK: - Callsigns

    public func callsign(for sessionId: String) throws -> String? {
        try dbQueue.read { db in
            try String.fetchOne(
                db, sql: "SELECT callsign FROM session_callsign WHERE sessionId = ?",
                arguments: [sessionId])
        }
    }

    /// Mint a callsign. FROZEN: the first write wins for the session's lifetime —
    /// a concurrent mint loses silently and the stored value is returned, so two
    /// racing announcers can never speak two different names for one session.
    @discardableResult
    public func mintCallsign(_ callsign: String, for sessionId: String) throws -> String {
        try dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO session_callsign (sessionId, callsign, mintedAtMs)
                VALUES (?, ?, ?) ON CONFLICT(sessionId) DO NOTHING
                """, arguments: [sessionId, callsign,
                                  Int64(Date().timeIntervalSince1970 * 1000)])
            return try String.fetchOne(
                db, sql: "SELECT callsign FROM session_callsign WHERE sessionId = ?",
                arguments: [sessionId]) ?? callsign
        }
    }

    /// The mint-time collision set: callsigns of OTHER sessions with recent
    /// activity. Bounded by recency rather than by the agents API so minting is
    /// deterministic and testable — a session that last spoke two days ago no
    /// longer competes for names.
    public func activeCallsigns(
        excluding sessionId: String, activeWithin: TimeInterval = 48 * 3600
    ) throws -> [String] {
        let cutoff = Int64((Date().timeIntervalSince1970 - activeWithin) * 1000)
        return try dbQueue.read { db in
            try String.fetchAll(db, sql: """
                SELECT c.callsign FROM session_callsign c
                JOIN latest_per_session l ON l.sessionId = c.sessionId
                WHERE c.sessionId != ? AND l.createdAtMs >= ?
                """, arguments: [sessionId, cutoff])
        }
    }


    // MARK: - Briefs (v6 — the retention layer's seed table)

    /// Persist a generated brief for one event. Last write wins for the same
    /// event, mirroring `PreparedSummaries.put` — a re-prepare after an
    /// interrupted announcement replaces rather than duplicates.
    public func saveBrief(
        _ brief: SessionBrief, sessionId: String, eventRowid: Int64,
        provider: String, callsign: String?, at: Date = Date(),
        managedReceipt: GatewayReceipt? = nil
    ) throws {
        let row = QueueStore.briefRow(brief, sessionId: sessionId, eventRowid: eventRowid,
                                      provider: provider, callsign: callsign, at: at)
        try dbQueue.write { db in
            try row.save(db)
            try Self.saveSummaryReceipt(managedReceipt, brief: row, db: db)
        }
    }

    /// One brief, as a row. Shared by the two writers — a generated summary
    /// landing after the fact, and an app-authored turn landing with its event —
    /// so a column added to `SessionBrief` cannot reach one and miss the other.
    private static func briefRow(
        _ brief: SessionBrief, sessionId: String, eventRowid: Int64,
        provider: String, callsign: String?, at: Date
    ) -> StoredBrief {
        StoredBrief(
            eventRowid: eventRowid, sessionId: sessionId,
            atMs: Int64(at.timeIntervalSince1970 * 1000),
            topic: brief.topic, goal: brief.goal, happened: brief.happened,
            nextStep: brief.nextStep, question: brief.question, risk: brief.risk,
            rationale: brief.rationale,
            findings: brief.findings, solution: brief.solution,
            recap: brief.recap, proposal: brief.proposal,
            headline: brief.headline, deck: brief.deck,
            branch: brief.branch,
            callsign: callsign, provider: provider)
    }

    /// The brief for one specific event — the read-through the in-memory
    /// PreparedSummaries falls back to after a restart.
    public func storedBrief(sessionId: String, eventRowid: Int64) throws -> StoredBrief? {
        try dbQueue.read { db in
            try StoredBrief
                .filter(Column("eventRowid") == eventRowid)
                .filter(Column("sessionId") == sessionId)
                .fetchOne(db)
        }
    }

    /// The text id of one event, from the rowid the announce path keys on.
    /// A reply binds to the event it answers through `Utterance.eventId`,
    /// which is the text key (a foreign key onto `events.id`), while briefs
    /// and cursors key on the rowid; this is the one crossing.
    public func eventId(forRowid rowid: Int64) throws -> String? {
        try dbQueue.read { db in
            try String.fetchOne(db, sql: "SELECT id FROM events WHERE rowid = ?",
                                arguments: [rowid])
        }
    }

    /// The brief for an event addressed by its text id: what Tranquility Base
    /// spoke for the turn a reply answers (`HeardContext`). Read at compose
    /// time from the utterance's own bound event, so a newer turn landing
    /// during the undo window cannot swap the quote.
    public func storedBrief(sessionId: String, eventId: String) throws -> StoredBrief? {
        try dbQueue.read { db in
            try StoredBrief.fetchOne(db, sql: """
                SELECT b.* FROM brief b JOIN events e ON e.rowid = b.eventRowid
                WHERE e.id = ? AND b.sessionId = ?
                """, arguments: [eventId, sessionId])
        }
    }

    // MARK: - Ladder rungs heard (v20)

    /// A ⌃⌃ rung was spoken for this event. Idempotent per (event, kind): a
    /// walk that wraps and re-hears FINDINGS records it once, with the text
    /// spoken most recently.
    public func recordRungHeard(
        sessionId: String, eventRowid: Int64, kind: String, spoken: String,
        at: Date = Date()
    ) throws {
        try dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO ladder_heard (eventRowid, sessionId, kind, spoken, atMs)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(eventRowid, kind) DO UPDATE SET
                    spoken = excluded.spoken, atMs = excluded.atMs
                """, arguments: [eventRowid, sessionId, kind, spoken,
                                  Int64(at.timeIntervalSince1970 * 1000)])
        }
    }

    /// The rungs spoken for one event, as (kind, spoken) in the order they
    /// were first heard. The caller puts them in ladder order.
    public func rungsHeard(sessionId: String, eventRowid: Int64) throws -> [(kind: String, spoken: String)] {
        try dbQueue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT kind, spoken FROM ladder_heard
                WHERE eventRowid = ? AND sessionId = ? ORDER BY atMs, rowid
                """, arguments: [eventRowid, sessionId])
            .map { (kind: $0["kind"] as String, spoken: $0["spoken"] as String) }
        }
    }

    /// One session's briefs, newest first — the home base's whole content.
    ///
    /// This is the "future retention read" the brief table's comment named. It
    /// deliberately reads briefs and not events: an event is that a turn ended,
    /// a brief is what the turn was, and only the second is worth a page.
    public func briefs(for sessionId: String, limit: Int = 200) throws -> [StoredBrief] {
        try dbQueue.read { db in
            try StoredBrief
                .filter(Column("sessionId") == sessionId)
                .order(Column("atMs").desc)
                .limit(limit)
                .fetchAll(db)
        }
    }

    /// The most recent goal this session actually carried — the newest brief
    /// that HAS one, not the newest brief.
    ///
    /// 20.6% of briefs write no goal: a plumbing turn genuinely has no aim to
    /// state, and the summariser is told to use null rather than pad. Reading
    /// the newest brief therefore handed the next turn a nil about one turn in
    /// five, the carry chain broke, and the model started over — which is the
    /// drift the rung exists to remove, returning every few turns.
    ///
    /// A gap is not a change of subject. The goal survives it.
    ///
    /// There was briefly a second clause here, excluding goals written before
    /// the "we are X-ing, in Z" template shipped, so that live sessions would
    /// stop handing forward answers written under the instruction it replaced.
    /// It did its job in a day and is gone: a dated constant in a query that
    /// runs every turn is a permanent cost for a one-time problem. Sessions
    /// that predate the template keep whatever they were carrying, which is
    /// the correct trade — they will end, and every session started since
    /// writes to the template from its first turn.
    public func carriedGoal(for sessionId: String) throws -> String? {
        try dbQueue.read { db in
            try String.fetchOne(db, sql: """
                SELECT goal FROM brief
                WHERE sessionId = ? AND goal IS NOT NULL AND goal != ''
                ORDER BY atMs DESC LIMIT 1
                """, arguments: [sessionId])
        }
    }

    /// Newest first, for the lexicon harvest and future retention reads.
    public func recentBriefs(limit: Int = 400) throws -> [StoredBrief] {
        try dbQueue.read { db in
            try StoredBrief.order(Column("atMs").desc).limit(limit).fetchAll(db)
        }
    }

    /// Briefs in arrival order past a cursor: the mirror's cursor is the last
    /// event row it shipped, so this is exactly what it has not sent.
    public func briefs(after cursor: Int64, limit: Int = 100) throws -> [StoredBrief] {
        try dbQueue.read { db in
            try StoredBrief.filter(Column("eventRowid") > cursor)
                .order(Column("eventRowid")).limit(limit).fetchAll(db)
        }
    }

    // MARK: - Session voices (v8)

    /// The session's durable voice, assigning one round-robin on first ask.
    ///
    /// Stored, never derived from the roster's current shape: the roster can
    /// grow or reorder without reshuffling anyone's voice — an assignment is a
    /// fact about the session, exactly like its callsign. Returns nil only when
    /// the roster is empty (no catalog yet), which callers treat as "the
    /// default voice".
    public func voiceId(for sessionId: String, roster: [String]) throws -> String? {
        guard !roster.isEmpty else { return nil }
        return try dbQueue.write { db in
            if let existing = try String.fetchOne(
                db, sql: "SELECT voiceId FROM session_voice WHERE sessionId = ?",
                arguments: [sessionId]) {
                return existing
            }
            let count = try Int.fetchOne(db, sql: "SELECT count(*) FROM session_voice") ?? 0
            let assigned = roster[count % roster.count]
            try db.execute(
                sql: "INSERT INTO session_voice (sessionId, voiceId, assignedAtMs) VALUES (?, ?, ?)",
                arguments: [sessionId, assigned,
                            Int64(Date().timeIntervalSince1970 * 1000)])
            Self.trace?("voice: assigned \(assigned) to \(sessionId.prefix(8)) (assignment #\(count + 1))")
            return assigned
        }
    }

    /// The session's pair: the cloud voice it speaks in, and the system voice it
    /// falls back to. Both durable, both assigned on first ask.
    ///
    /// The system half is backfilled for sessions that predate it, so an agent
    /// assigned a voice last week gains a consistent fallback rather than
    /// inheriting the machine default.
    ///
    /// Deliberately ONE call rather than two: the two ids are established
    /// together or not at all, and a caller that could ask for the cloud voice
    /// without the fallback is a caller that will.
    public func voices(for sessionId: String, roster: [String],
                       systemRoster: [String]) throws -> (cloud: String?, system: String?) {
        try dbQueue.write { db in
            let row = try Row.fetchOne(
                db, sql: "SELECT voiceId, systemVoiceId FROM session_voice WHERE sessionId = ?",
                arguments: [sessionId])

            // The rotation counter is the row count, exactly as the single-voice
            // path defines it, so the two rosters advance in step and "next"
            // stays one definition.
            let count = try Int.fetchOne(db, sql: "SELECT count(*) FROM session_voice") ?? 0

            guard let row else {
                let cloud = roster.isEmpty ? nil : roster[count % roster.count]
                let system = systemRoster.isEmpty
                    ? nil : systemRoster[count % systemRoster.count]
                guard cloud != nil || system != nil else { return (nil, nil) }
                try db.execute(
                    sql: """
                        INSERT INTO session_voice (sessionId, voiceId, systemVoiceId, assignedAtMs)
                        VALUES (?, ?, ?, ?)
                        """,
                    arguments: [sessionId, cloud ?? "", system,
                                Int64(Date().timeIntervalSince1970 * 1000)])
                Self.trace?("voice: assigned \(cloud ?? "none") + system"
                            + " \(system ?? "none") to \(sessionId.prefix(8))"
                            + " (assignment #\(count + 1))")
                return (cloud, system)
            }

            var cloud: String? = (row["voiceId"] as String?).flatMap { $0.isEmpty ? nil : $0 }
            var system: String? = row["systemVoiceId"] as String?
            // Defended on READ, not only by v18. An Apple id in the cloud column
            // is the session's system pick — what it has actually been read in —
            // so it moves, and the cloud half is re-minted below. The migration
            // handles the rows that exist today; this handles the invariant, the
            // same way the rosters filter on the way out rather than trusting
            // what is on disk.
            if let stored = cloud, SystemVoiceCatalog.isSystemVoice(stored) {
                system = system ?? stored
                cloud = nil
            }
            // The system half is sticky only while it is still APPROVED. Unlike
            // the cloud voice, which stays put when the roster is edited, a
            // system voice off the roster is re-picked: ruled 22 Sep after
            // three agents were read in Bad News, Bahh and Albert, voices that
            // were never checked. Reading an agent in an unapproved voice is
            // the failure; changing its fallback voice is not.
            if let stored = system, !systemRoster.contains(stored) {
                Self.trace?("voice: \(stored) is off the system roster;"
                            + " re-picking for \(sessionId.prefix(8))")
                system = nil
            }
            if cloud != nil, system != nil { return (cloud, system) }

            // Backfill whichever half is missing — the system one for a session
            // that predates there being two, the cloud one for a session whose
            // cloud column v18 emptied because it held an Apple id.
            //
            // Keyed on the session's own assignment SLOT rather than the live row
            // count, so a session's voice does not depend on how many others
            // happened to exist when it was first heard.
            let slot = try Int.fetchOne(
                db, sql: """
                    SELECT count(*) FROM session_voice
                    WHERE assignedAtMs < (SELECT assignedAtMs FROM session_voice WHERE sessionId = ?)
                    """,
                arguments: [sessionId]) ?? 0
            if cloud == nil, !roster.isEmpty { cloud = roster[slot % roster.count] }
            if system == nil, !systemRoster.isEmpty { system = systemRoster[slot % systemRoster.count] }
            if cloud == (row["voiceId"] as String?).flatMap({ $0.isEmpty ? nil : $0 }),
               system == row["systemVoiceId"] as String? {
                return (cloud, system)
            }
            try db.execute(
                sql: "UPDATE session_voice SET voiceId = ?, systemVoiceId = ? WHERE sessionId = ?",
                arguments: [cloud ?? "", system, sessionId])
            Self.trace?("voice: completed the pair for \(sessionId.prefix(8)) —"
                        + " \(cloud ?? "none") + system \(system ?? "none")")
            return (cloud, system)
        }
    }

    /// The voice the next session to ask will be given, without giving it.
    ///
    /// For the one speaker that has to talk BEFORE its session exists: a launch
    /// greeting is spoken while Claude Code is still starting, and it has to be
    /// the voice that agent then keeps — otherwise the first thing you hear
    /// from a session is a stranger, and the second is somebody else. The
    /// launcher peeks here, speaks in that voice, and hands it to
    /// `assignVoice` when the session id arrives.
    ///
    /// Same arithmetic as `voiceId(for:roster:)`, deliberately: two definitions
    /// of "next" is how the peek and the assignment come to disagree.
    public func nextVoiceInRotation(roster: [String]) throws -> String? {
        guard !roster.isEmpty else { return nil }
        return try dbQueue.read { db in
            let count = try Int.fetchOne(db, sql: "SELECT count(*) FROM session_voice") ?? 0
            return roster[count % roster.count]
        }
    }

    /// Give a session a specific voice, if it does not already have one.
    ///
    /// First ask wins, exactly as `voiceId(for:roster:)` establishes — this is
    /// the same rule reached from the other direction, for a caller that
    /// already knows the answer because it has been speaking in it.
    @discardableResult
    public func assignVoice(_ voiceId: String, to sessionId: String,
                            at: Date = Date()) throws -> String {
        try dbQueue.write { db in
            if let existing = try String.fetchOne(
                db, sql: "SELECT voiceId FROM session_voice WHERE sessionId = ?",
                arguments: [sessionId]) {
                return existing
            }
            try db.execute(
                sql: "INSERT INTO session_voice (sessionId, voiceId, assignedAtMs) VALUES (?, ?, ?)",
                arguments: [sessionId, voiceId, Int64(at.timeIntervalSince1970 * 1000)])
            Self.trace?("voice: bound \(voiceId) to \(sessionId.prefix(8)) (spoken first)")
            return voiceId
        }
    }

    // MARK: - Boot reconciliation
    //
    // Runs once at launch. The rule that matters: an utterance that was mid-dispatch
    // when we died is AMBIGUOUS — we cannot know whether the keystrokes landed, and a
    // duplicate injection is worse than a dropped one. Those are never auto-resolved
    // here; they are handed to a verifier that reads the target transcript, and if
    // that is inconclusive, to a human.

    public struct ReconciliationReport: Sendable {
        public var requeuedForTranscription: [String] = []
        public var needsDeliveryCheck: [String] = []
        public var orphanedAudio: [String] = []
        public var missingAudio: [String] = []
        /// Live captures no row claimed that held speech, now rows of their
        /// own so Recents can play and retry them.
        public var adoptedAudio: [String] = []
    }

    /// `soleOwner` says the caller holds the app's ownership lock, so no other
    /// process can be writing a `.wav.live` right now and a file modified a
    /// moment ago is a capture the dead process was mid-word on — the one
    /// case this sweep exists for. Without it (tbase's reconcile, run beside
    /// a live app) the age guard stays.
    ///
    /// Measured 14 Sep 2026 21:53: a deploy killed the app at key-up, the
    /// replacement booted four seconds later, and the age guard skipped the
    /// 2m04s file as "may still be under a writer". It sat invisible until
    /// the NEXT deploy adopted it three and a half minutes on.
    public func reconcileOnBoot(audioDirectory: URL = QueueStore.audioDirectory,
                                soleOwner: Bool = false) throws -> ReconciliationReport {
        var report = ReconciliationReport()

        try dbQueue.write { db in
            let inFlight = try Utterance
                .filter(UtteranceStatus.inFlight.map(\.rawValue).contains(Column("status")))
                .fetchAll(db)

            for var u in inFlight {
                // Resolved, not tested by hand. A row interrupted mid-utterance
                // has its audio at `<id>.wav.live`, so a bare fileExists against
                // the recorded `audioPath` reports MISSING for the one case
                // write-ahead exists to survive — and this sweep would discard it
                // on the first launch after the crash, with the audio intact
                // beside it. `resolve` is the only place that knows both states.
                let found = AudioStore.resolve(audioPath: u.audioPath)

                switch u.status {
                case .recorded, .transcribing:
                    switch found {
                    case .finished:
                        // Nothing external was touched. Safe to retry from disk.
                        u.status = .recorded
                        report.requeuedForTranscription.append(u.id)
                    case .interrupted(let url):
                        // The process died holding the microphone. The audio is
                        // readable to the last flushed frame, so this is
                        // recoverable — promote it and let it transcribe by the
                        // ordinary path. Discarding here would be the durability
                        // feature undone by the cleanup feature.
                        if let partial = LiveAudioCapture.takePartialTranscript(beside: url) {
                            u.transcriptText = partial
                            u.transcriptProvider = "streamed-partial"
                        }
                        if let promoted = try? LiveAudioCapture.adopt(
                            LiveAudioCapture.Interrupted(
                                utteranceId: u.id, url: url,
                                byteCount: ((try? FileManager.default
                                    .attributesOfItem(atPath: url.path))?[.size] as? Int) ?? 0,
                                modifiedAt: Date(timeIntervalSince1970: 0))) {
                            u.audioPath = promoted.path
                            u.status = .recorded
                            report.requeuedForTranscription.append(u.id)
                        } else {
                            u.status = .discarded
                            u.discardedReason = "interrupted capture could not be promoted"
                            report.missingAudio.append(u.id)
                        }
                    case .missing:
                        u.status = .discarded
                        u.discardedReason = "audio missing at boot reconciliation"
                        report.missingAudio.append(u.id)
                    }
                    try u.update(db)

                case .transcribed, .ready:
                    // Transcript exists, nothing was injected yet — safe to continue.
                    u.status = .ready
                    try u.update(db)

                case .dispatching, .dispatchedUnconfirmed:
                    // AMBIGUOUS. Do not resend. Hand to the delivery checker, which
                    // scans the target transcript for our exact text before deciding.
                    report.needsDeliveryCheck.append(u.id)

                default:
                    break
                }
            }
        }

        report.adoptedAudio = try adoptKeptLiveCaptures(in: audioDirectory, minimumAge: soleOwner ? 0 : 5)
        report.orphanedAudio = try orphanedAudioFiles(in: audioDirectory)
        return report
    }

    /// Nothing claimed this audio, and it is speech: give it a row.
    ///
    /// A `.wav.live` file with no row is what two endings leave behind — a
    /// process that died holding the microphone, and `Recorder.abandon` when
    /// the capture held speech (ruled 10 Sep 2026, after a five-minute hold
    /// was unlinked at release). Both used to sit invisible until the 72h
    /// reap deleted them: the durable copy existed and nothing could reach
    /// it, which is loss with extra steps. `LiveAudioCapture.adopt` says the
    /// decision to offer audio back is the app's; this is that decision, and
    /// the rule is the recorder's own — at least `keepAfterSeconds` of audio.
    /// Shorter orphans are a press that died, and stay with the reap.
    ///
    /// The row is `.recorded`, never transcribed unasked (13 Aug ruling: the
    /// machine does not spend on failed rows without a human). It lands in
    /// the recent-audio pane as a row without a transcript, with Play and
    /// Retry, dated by the file rather than by this boot.
    ///
    /// A file modified in the last few seconds may still be under a writer —
    /// the app is single-instance, but the guard costs nothing and a capture
    /// in progress appends every ~64ms — so those wait for the next boot.
    @discardableResult
    func adoptKeptLiveCaptures(in directory: URL, now: Date = Date(),
                               minimumAge: TimeInterval = 5) throws -> [String] {
        let known = Set(try dbQueue.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM utterances")
        })
        let floorMs = Int64(LiveAudioCapture.keepAfterSeconds * 1000)
        var adopted: [String] = []
        for interrupted in LiveAudioCapture.interrupted(in: directory) {
            guard !known.contains(interrupted.utteranceId) else { continue }
            guard now.timeIntervalSince(interrupted.modifiedAt) >= minimumAge else { continue }
            // The recorder's own keep rule, applied to a file it never got to
            // judge: committed length, or speech by the same silence floor.
            // Ruled 14 Sep 2026: "any audio we have access to should not be
            // lost, unless it's part of cleanup; if it has a chance of having
            // user data and is salvageable, it should be salvaged." Under
            // half a second, or never above the floor, is room tone — cleanup.
            let ms = interrupted.durationMs()
            let committed = ms >= floorMs
            let spoken = ms >= 500 && interrupted.peak() >= Recorder.silenceFloor
            guard committed || spoken else { continue }
            guard let id = try? adopt(interrupted, outcome: "adopted_at_boot", trace: "boot") else { continue }
            adopted.append(id)
        }
        return adopted
    }

    /// The recorder just kept this file, and the app is still running: give
    /// it a row NOW, not at the next boot.
    ///
    /// Earned 14 Sep 2026. `abandon` had kept a file since 10 Sep, but the
    /// only thing that ever read a kept file was `reconcileOnBoot` — so a
    /// capture kept at 15:55 was invisible in Recents at 15:56, and the app
    /// runs for days between boots. A 6s kept file from 13 Sep was never
    /// going to be adopted at all: the recorder keeps anything with speech,
    /// the boot sweep adopts ten seconds or more, and the gap between the two
    /// rules was the 72h reap. There is no floor here: the caller is the
    /// recorder's own decision that this was speech, and the file is closed,
    /// so neither boot guard applies.
    ///
    /// Same row the boot sweep writes — `.recorded`, no transcript, dated by
    /// the file — so Recents shows it with Play and Retry at once.
    @discardableResult
    public func adoptKeptCapture(at url: URL, because reason: String) throws -> String? {
        guard url.pathExtension == LiveAudioCapture.liveExtension,
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let interrupted = LiveAudioCapture.Interrupted(
            utteranceId: AudioStore.utteranceId(of: url), url: url,
            byteCount: (attributes[.size] as? Int) ?? 0,
            modifiedAt: (attributes[.modificationDate] as? Date) ?? Date())
        if try utterance(id: interrupted.utteranceId) != nil { return nil }
        return try adopt(interrupted, outcome: "adopted_" + reason, trace: reason)
    }

    /// One row for one kept file, whichever sweep found it.
    private func adopt(_ interrupted: LiveAudioCapture.Interrupted,
                       outcome: String, trace: String) throws -> String {
        // Read before the move: the sidecar is named for the live file.
        let partial = LiveAudioCapture.takePartialTranscript(beside: interrupted.url)
        let url = try LiveAudioCapture.adopt(interrupted)
        let data = (try? Data(contentsOf: url)) ?? Data()
        var row = Utterance(
            id: interrupted.utteranceId,
            createdAtMs: Int64(interrupted.modifiedAt.timeIntervalSince1970 * 1000),
            status: .recorded,
            audioPath: url.path,
            audioBytes: Int64(data.count),
            audioSha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
            audioDurationMs: interrupted.durationMs())
        row.transcriptionOutcome = outcome
        if let partial {
            // The words the stream had heard before the process died: on the
            // row now, as the floor. Still `.recorded`, so the one unasked
            // pass over the audio can replace them with a full transcript,
            // and a pass that fails leaves them standing.
            row.transcriptText = partial
            row.transcriptProvider = "streamed-partial"
        }
        try update(utterance: row)
        Self.trace?("\(trace): adopted kept capture \(row.id.prefix(16)) "
            + "(\(interrupted.durationMs() / 1000)s"
            + (partial.map { ", \($0.count) chars of partial transcript" } ?? "")
            + ") into Recents")
        return row.id
    }

    /// Audio files on disk with no row pointing at them.
    private func orphanedAudioFiles(in directory: URL) throws -> [String] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil) else { return [] }
        let known = Set(try dbQueue.read { db in try String.fetchAll(db, sql: "SELECT id FROM utterances") })
        return files
            // Audio only: a `.partial` sidecar is not an orphan recording, and
            // a `.partial` whose audio is gone is cleaned by the reap.
            .filter { $0.pathExtension == "wav" || $0.pathExtension == LiveAudioCapture.liveExtension }
            // Through AudioStore, not by hand: a bare deletingPathExtension turns
            // `u4.wav.live` into `u4.wav`, which matches no row id, so every
            // interrupted capture reported as an orphan forever — breaking the one
            // diagnostic that would have shown them piling up.
            .map { AudioStore.utteranceId(of: $0) }
            .filter { !known.contains($0) }
    }

    // MARK: - Retention
    //
    // Structurally status-aware: the query can only ever select `confirmed` or
    // `discarded`. OpenWhispr's equivalent sweep was status-blind and reaped audio
    // belonging to un-retried failures, leaving a retry button pointing at nothing.
    // Age affects visibility, never deletion.

    @discardableResult
    public func reapAudio(olderThan interval: TimeInterval = 72 * 3600) throws -> Int {
        let cutoff = Int64(Date().addingTimeInterval(-interval).timeIntervalSince1970 * 1000)
        let reapable = UtteranceStatus.reapable.map(\.rawValue)

        let rows: [Utterance] = try dbQueue.read { db in
            try Utterance
                .filter(reapable.contains(Column("status")))
                .filter(Column("createdAtMs") < cutoff)
                .filter(Column("audioPath") != nil)
                .fetchAll(db)
        }

        var deleted = 0
        for var u in rows {
            // Through the resolver: a row reaped while its capture was still
            // live has its audio at `.wav.live`, and following `audioPath`
            // literally would leave the file behind forever.
            switch AudioStore.resolve(audioPath: u.audioPath) {
            case .finished(let url), .interrupted(let url):
                try? FileManager.default.removeItem(at: url)
                deleted += 1
            case .missing:
                break
            }
            u.audioPath = nil
            try update(utterance: u)
        }
        return deleted + (try reapAbandonedLiveCaptures(olderThan: interval))
    }

    /// Live captures no row will ever claim.
    ///
    /// A `.wav.live` file is written from the first frame, before any row exists
    /// for it. A process that dies in that window leaves audio that the
    /// row-driven sweep above cannot see by construction — nothing points at it.
    /// Left alone that is unbounded growth at 32KB/s of uncompressed WAV, and it
    /// is how the audio directory reached 339MB across 2,586 files without
    /// anyone noticing.
    ///
    /// Age is the only safe test, and it must be generous: a file still being
    /// appended to is a recording in progress, and deleting one would be far
    /// worse than keeping it. The default reap interval (72h) is orders of
    /// magnitude longer than any utterance, so a live file older than that is
    /// unambiguously abandoned.
    @discardableResult
    func reapAbandonedLiveCaptures(
        olderThan interval: TimeInterval,
        in directory: URL = QueueStore.audioDirectory
    ) throws -> Int {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return 0 }

        let known = Set(try dbQueue.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM utterances")
        })
        let cutoff = Date().addingTimeInterval(-interval)

        var deleted = 0
        for url in files where url.pathExtension == LiveAudioCapture.liveExtension {
            // A row still claims it: leave it to the row-driven pass, which
            // knows the row's status and therefore whether it is reapable.
            guard !known.contains(AudioStore.utteranceId(of: url)) else { continue }
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            guard modified < cutoff else { continue }
            try? fm.removeItem(at: url)
            try? fm.removeItem(at: LiveAudioCapture.partialURL(beside: url))
            deleted += 1
        }
        // A sidecar with no audio beside it in either state describes
        // nothing. Adoption consumes sidecars, finish and discard remove
        // them, so one here is a crash between two writes; it goes.
        for url in files where url.pathExtension == LiveAudioCapture.partialExtension {
            let id = url.deletingPathExtension().lastPathComponent
            let finished = directory.appendingPathComponent("\(id).wav")
            let live = finished.appendingPathExtension(LiveAudioCapture.liveExtension)
            if !fm.fileExists(atPath: finished.path), !fm.fileExists(atPath: live.path) {
                try? fm.removeItem(at: url)
            }
        }
        return deleted
    }
}
