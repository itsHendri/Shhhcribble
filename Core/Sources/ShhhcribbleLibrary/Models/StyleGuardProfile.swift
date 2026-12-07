import Foundation

/// The guard a style's output must pass. The rules live with the text
/// pipeline (`StyleGuard` in ShhhcribbleCore); the profile lives here because
/// a stored `Style` carries it.
public enum StyleGuard {
    /// How faithful a style's output must be to its input.
    ///
    /// **Why this exists.** The coverage floor above assumes a transform *keeps*
    /// the speaker's material and only re-expresses it. That holds for Email,
    /// Message, Bullets and Agent. It does **not** hold for an **extraction**
    /// style: "Action items" is a *filter* — it deliberately discards everything
    /// that isn't a commitment, which on a real standup dictation is 70–80% of
    /// the words. Measured against the bench corpus, such an output lands near
    /// 0.3 coverage and the 0.4 floor would reject **every correct result**,
    /// dropping the user to the filler floor every single time.
    ///
    /// So extraction swaps *whole-output coverage* for **per-line citation**:
    /// each line must be traceable to words that were actually said. That is the
    /// check the shape of the job actually admits — an extractor may drop
    /// anything, but it may never invent.
    ///
    /// **The profile is code-owned, not user-authored.** It is set only by
    /// `Style.seededPresets`, is never written by `updateStyle`, and has no UI.
    /// A user cannot hand their own style the looser profile. (They *can* edit
    /// the Action items preset's prompt and keep `.extract` — accepted: both
    /// profiles are anti-fabrication checks, so that can only ever trade one
    /// faithfulness test for another, never remove the guard.)
    public enum Profile: String, Codable, Equatable {
        /// Re-express the speaker's material — the default, and what Email,
        /// Message and Bullets use.
        case reshape
        /// Discard most of the input and keep a subset — guarded by list format
        /// plus per-line citation instead of a coverage floor.
        case extract
        /// Compress the speaker's material into far fewer words while keeping
        /// its substance. Per-line citation, plus a low collapse floor.
        ///
        /// **Added on measured evidence (2026-08-11), and it is not a
        /// hypothetical.** Run over **52 real dictations from the library**, the
        /// Agent style was rejected **26 times — exactly half** — and 22 of those
        /// were the coverage floor. The rejected outputs sat at 0.08–0.29
        /// coverage, median **0.23**, against a floor of 0.30. Every one of them
        /// silently dropped the user to the filler floor: they picked a style and
        /// got a plain transcript, with no indication why.
        ///
        /// The twelve hand-written fixtures showed **zero** of this. They were
        /// tidier than real speech, so the style looked fine on them — which is
        /// the whole argument for benching against the real library.
        ///
        /// Lowering `minCoverage` was not the fix: a total-collapse hijack
        /// measures ~0.14, and real Agent output reaches 0.08, so the two
        /// populations *overlap* and no single threshold separates them. Citation
        /// does, because it asks a different question — not "how much survived"
        /// but "did these words come from the speaker".
        case condense
    }
}
