import Foundation

/// On-device transcript summarization via Apple's FoundationModels framework —
/// the read-side companion to `TranscriptCleaner`. Given a (cleaned) transcript
/// it produces a short neutral summary plus concrete action items, on demand,
/// for the Transcription Studio Summary tab.
///
/// **Load-bearing decision** (see CLAUDE.md): like cleanup, this uses Apple's
/// on-device model rather than a bundled LLM — zero bundle weight, zero cost,
/// zero API keys, zero telemetry. It is gated on macOS 26 +
/// `SystemLanguageModel.default.availability`; when unavailable the Summary tab
/// shows an `InlineWarning` instead of a dead button (no `FillerWordFilter`-style
/// fallback exists for summaries — there's nothing sensible to degrade to).
///
/// The whole framework surface lives behind `if #available(macOS 26.0, iOS 26.0, *)` because
/// the app's deployment target is macOS 14 — referencing any FoundationModels symbol
/// unguarded would break the 14.0 build.
///
/// The prompt + structured-output recipe mirrors the cleanup recipe that was
/// tuned in a Phase-0 prototype: `@Generable` structured output kills "assistant
/// chat" behavior (preambles, answering the dictated content, hallucination), and
/// the `<transcript>` delimiter framing makes the model treat the transcript as
/// text to summarize rather than instructions to follow (prompt-injection defense).
/// Greedy sampling makes it deterministic for a given model version.
/// Who committed to an action item.
///
/// **This being an enum rather than a String is the point (2026-08-11).** The
/// dominant cause of wrong owners across this whole product category is a name
/// from the transcript being promoted into an owner slot — if `Others` says
/// "Sarah will do it", Sarah is a *mentioned person*, not a speaker, and a free
/// String field invites the model to write "Sarah". Under guided generation an
/// enum makes that **structurally impossible** rather than merely discouraged:
/// there is no token sequence the model can emit that names someone who wasn't
/// on the call. It is a type-system answer to a prompt problem, and strictly
/// stronger than any wording.
///
/// It works here specifically because two-way attribution is free and exact:
/// the microphone *is* "Me" and the system output *is* "Others", so it comes
/// from the audio path rather than from inferring voices (see `CallSpeaker`).
/// Nothing needs to be diarized, so nothing can be misattributed.
///
/// `others` is genuinely **plural** — it is one side of a call, not one person.
public enum ActionItemOwner: String, Codable, Equatable {
    case me
    case others
    case unassigned

    /// How the owner reads in the UI, or `nil` when there's nothing to say.
    /// `unassigned` shows no tag at all rather than an "Unassigned" label — an
    /// item nobody took on is the normal case for a solo dictation, and tagging
    /// every one of them would be noise.
    public var label: String? {
        switch self {
        case .me:         return "You"
        case .others:     return "Them"
        case .unassigned: return nil
        }
    }
}

/// One commitment lifted from a transcript, with the words that prove it.
public struct ActionItem: Codable, Equatable {
    /// The task, as a short imperative phrase in the transcript's own words.
    public var text: String
    /// Who committed. Never a person's name — see `ActionItemOwner`.
    public var owner: ActionItemOwner = .unassigned
    /// The verbatim sentence the commitment came from. **Load-bearing:** it is
    /// what `SummaryGuard` checks to drop invented items, and what lets the UI
    /// show why an item is there. An item that cannot cite the transcript is not
    /// a real item.
    public var quote: String = ""

    public init(text: String, owner: ActionItemOwner = .unassigned, quote: String = "") {
        self.text = text
        self.owner = owner
        self.quote = quote
    }

    // Tolerant decoding: rows written before this type existed are a bare JSON
    // array of strings, handled by `TranscriptStore.decodeActionItems`. This
    // covers a stored object that predates `owner`/`quote`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text  = try c.decode(String.self, forKey: .text)
        owner = try c.decodeIfPresent(ActionItemOwner.self, forKey: .owner) ?? .unassigned
        quote = try c.decodeIfPresent(String.self, forKey: .quote) ?? ""
    }
}
