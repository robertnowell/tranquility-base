import Foundation

/// A live process that has not heard a word since it came up.
///
/// Ruled 19 Aug, on a session Robert restarted in front of the panel: *"if we
/// restart an agent and it was mid-process when it got shut down, it's kind of
/// mid tool use. It looks like it's in progress, but it's stuck because I just
/// restarted it. It's waiting on my input. But our detector detects it as idle
/// … when you restart an agent, the lamp should immediately be on."*
///
/// Both witnesses were telling the truth and the panel still got it wrong.
/// `04d50469` was killed between a tool call and its result, so the transcript
/// ends mid-turn and `SessionActivity` reads `working` — correctly, the turn
/// really never closed. `claude agents --json` said `idle` — correctly, the
/// resumed process is sitting at a prompt with nothing in flight. The lamp
/// rule wrote in 18 Aug that the process outranks the file on exactly this
/// disagreement (`working` + `idle` = quiet), because the case it was built
/// for was a turn that HAD ended in a shape the file could not express. This
/// is the other case with the same shape, and quiet sent it to Past Agents:
/// abandoned work, filed away, on the morning its owner restarted it on
/// purpose.
///
/// The fact that separates them is the process's own start time. If it came up
/// AFTER the last word in the conversation, then nothing in that file was
/// written by the process that is running now: whatever the file describes
/// belongs to a process that no longer exists, and this one has been told
/// nothing at all. That is not idleness. It is an agent standing to, and the
/// only thing that moves it is a human typing.
///
/// **The width of that is the second ruling, the same evening.** The first cut
/// lit only sessions whose TURN was open when they died, on the argument that
/// a conversation resumed after a clean finish strands nothing. Robert
/// overruled it: *"when I restart an agent, it belongs on the grid, so its lamp
/// should be lit. It doesn't mean its lamp should be amber — green, blue or
/// amber depending on the appropriate state. Anytime I click on an agent to
/// resurrect it, it is no longer idle."* So resumption is the membership fact
/// and it does not care what the old turn was doing; the STATE still picks the
/// colour, and this only supplies the colour for the one case nothing else
/// speaks to — a resumed process with nothing in flight and nothing pending,
/// which every other rule reads as quiet.
///
/// First-hand, like `status: waiting` and unlike a stall: it is not inferred
/// from silence but read from two clocks, both stated outright by the sources
/// that own them. And it retires itself — the moment the session is spoken to,
/// the conversation's last word is newer than the process, and the rule stops
/// matching for good.
public enum AgentRestart {

    /// Whether this process came up after the conversation's last word, and so
    /// has been told nothing since it started.
    ///
    /// - `startedAt`: when the PROCESS came up. Nil (a CLI that does not say)
    ///   means the rule cannot fire, which leaves the row exactly as it was.
    /// - `lastWord`: the newest thing the CONVERSATION did — see `lastWord`.
    ///   Nil is an unreadable or empty transcript, and an unreadable file has
    ///   never been allowed to light a lamp here; it is not evidence of a
    ///   restart, it is an absence of evidence about anything.
    public static func resumed(startedAt: Date?, lastWord: Date?) -> Bool {
        guard let startedAt, let lastWord else { return false }
        return startedAt > lastWord
    }

    /// What the row of a stopped turn says next to its lamp, and what the
    /// hover says in full, or nil when the file shows no open turn.
    ///
    /// Ruled 16 Nov 2026 (ruling 4): a turn that a restart of the Mac stopped
    /// wears amber, the row states the fact, and no summary is written from
    /// half a turn. The words do not name the restart, because the same row
    /// stands for every way a process can end in the middle of a turn, and
    /// because they must read the same before the app starts a new process
    /// and after it (ruling 7).
    ///
    /// One place, because a lamp and its caption derived separately is the bug
    /// of 18 Aug (`d40f56bc`: right lamp, wrong sentence).
    ///
    /// `blocked` gets nil deliberately: it is already amber and the error it
    /// names tells the reader more. `idle` and an unreadable file get nil
    /// since 30 Nov 2026: a finished turn is green, with or without a
    /// process. They said "restarted, waiting on you" from 19 Aug until then.
    public static func stopped(for activity: SessionActivity?)
        -> (short: String, full: String)? {
        switch activity {
        case .working, .stalled:
            return ("stopped mid-turn",
                    "This turn stopped before it finished, because the process that "
                    + "ran it ended. Nothing moves until you send it something. "
                    + "Reply with continue, or tap the row, to resume it.")
        case .blocked, .idle, nil:
            return nil
        }
    }

    /// The conversation's newest moment, from the two sources that can date
    /// one. Stated here rather than at each call site so both bands of the
    /// grid — the waiting rows and the lamp rule — ask the same question.
    ///
    /// The hook is in here for the race #118 named: a prompt is submitted
    /// before its line reaches disk, and for that second the file alone would
    /// still call the session unspoken-to when the user has just spoken to it.
    public static func lastWord(observedAt: Date?,
                                boundary: SessionActivity.TurnBoundary?) -> Date? {
        [observedAt, boundary?.at].compactMap { $0 }.max()
    }
}
