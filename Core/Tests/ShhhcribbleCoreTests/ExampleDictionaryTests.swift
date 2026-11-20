import XCTest
@testable import ShhhcribbleCore

/// The seeded example words carry the same ids on every device, so two
/// devices that each seeded them do not end up with every example twice.
@MainActor
final class ExampleDictionaryTests: XCTestCase {

    func testOldRandomIDsAreReplacedWithTheFixedOnes() {
        let store = TranscriptStore(path: ":memory:")
        for example in TranscriptStore.exampleDictionary {
            store.addDictionaryEntry(DictionaryEntry(phrase: example.phrase, replacement: example.replacement))
        }
        store.addDictionaryEntry(DictionaryEntry(phrase: "gonna", replacement: "going to"))
        store.adoptFixedExampleIDs()
        XCTAssertEqual(Array(store.dictionaryEntries.prefix(3).map(\.id)), TranscriptStore.exampleDictionary.map(\.id))
        XCTAssertEqual(store.dictionaryEntries.count, 4)
        XCTAssertEqual(store.dictionaryEntries.last?.phrase, "gonna")
    }

    func testAnExactCopyNextToTheFixedRowIsDropped() {
        let store = TranscriptStore(path: ":memory:")
        let example = TranscriptStore.exampleDictionary[1]
        store.addDictionaryEntry(DictionaryEntry(id: example.id, phrase: example.phrase, replacement: example.replacement))
        store.addDictionaryEntry(DictionaryEntry(phrase: example.phrase, replacement: example.replacement))
        store.adoptFixedExampleIDs()
        XCTAssertEqual(store.dictionaryEntries.map(\.id), [example.id])
    }

    func testAnEditedExampleIsLeftAlone() {
        let store = TranscriptStore(path: ":memory:")
        let example = TranscriptStore.exampleDictionary[0]
        let mine = DictionaryEntry(phrase: example.phrase + ", scrible", replacement: example.replacement)
        store.addDictionaryEntry(mine)
        store.adoptFixedExampleIDs()
        XCTAssertEqual(store.dictionaryEntries.map(\.id), [mine.id])
    }

    func testRunningTwiceChangesNothing() {
        let store = TranscriptStore(path: ":memory:")
        for example in TranscriptStore.exampleDictionary {
            store.addDictionaryEntry(DictionaryEntry(phrase: example.phrase, replacement: example.replacement))
        }
        store.adoptFixedExampleIDs()
        let once = store.dictionaryEntries
        store.adoptFixedExampleIDs()
        XCTAssertEqual(store.dictionaryEntries, once)
    }
}
