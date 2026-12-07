import Foundation

/// A single phrase→replacement substitution in the user's personal dictionary
/// (names, jargon — terms Parakeet reliably mishears).
public struct DictionaryEntry: Codable, Identifiable, Equatable {
    public var id = UUID()
    public var phrase: String
    public var replacement: String
    public var caseSensitive: Bool = false

    // Tolerant decoding: synthesized Codable ignores property defaults, so a
    // stored entry missing `id` or `caseSensitive` (hand-edited defaults, or a
    // future schema change) would otherwise fail decode — and because the
    // store decodes all-or-nothing, one bad entry would silently wipe the
    // whole dictionary. Decode optionals with defaults instead.
    public init(id: UUID = UUID(), phrase: String, replacement: String, caseSensitive: Bool = false) {
        self.id = id
        self.phrase = phrase
        self.replacement = replacement
        self.caseSensitive = caseSensitive
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id            = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        phrase        = try c.decode(String.self, forKey: .phrase)
        replacement   = try c.decode(String.self, forKey: .replacement)
        caseSensitive = try c.decodeIfPresent(Bool.self, forKey: .caseSensitive) ?? false
    }
}
