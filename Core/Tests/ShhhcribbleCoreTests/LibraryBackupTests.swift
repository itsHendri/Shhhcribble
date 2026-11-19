import XCTest
@testable import ShhhcribbleCore
import SQLite3

/// Backup, export and import of the whole library. Every test works in its own
/// temp folder with its own UserDefaults suite, so nothing here can touch the
/// real library or the real backup folder.
@MainActor
final class LibraryBackupTests: XCTestCase {

    private var folder: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("shhhcribble-backup-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        suiteName = "LibraryBackupTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeStore() -> TranscriptStore { TranscriptStore(path: ":memory:") }

    /// A small library with something in every table.
    private func populated() -> TranscriptStore {
        let store = makeStore()
        store.addDictation(text: "First dictation.", rawText: "first dictation")
        store.addDictation(text: "Second dictation.", rawText: "second dictation")
        store.addNote(Note(text: "A note worth keeping"))
        store.addDictionaryEntry(DictionaryEntry(phrase: "shribble", replacement: "Shhhcribble", caseSensitive: false))
        store.addStyle(Style(name: "Terse", prompt: "Keep it short.", activationApps: []))
        return store
    }

    private func file(_ name: String) -> URL { folder.appendingPathComponent(name) }

    // MARK: - Naming and rotation (pure)

    func testFileNameSortsByTime() {
        let zone = TimeZone(identifier: "Europe/Lisbon")!
        let early = BackupFiles.fileName(for: Date(timeIntervalSince1970: 1_800_000_000), timeZone: zone)
        let late = BackupFiles.fileName(for: Date(timeIntervalSince1970: 1_800_086_400), timeZone: zone)
        XCTAssertLessThan(early, late)
        XCTAssertTrue(BackupFiles.isBackup(early))
        XCTAssertTrue(early.hasPrefix("Shhhcribble-Library-"))
        XCTAssertTrue(early.hasSuffix(".sqlite"))
    }

    func testOnlyOurOwnFilesCountAsBackups() {
        XCTAssertTrue(BackupFiles.isBackup("Shhhcribble-Library-2026-11-19-130455.sqlite"))
        XCTAssertFalse(BackupFiles.isBackup("Shhhcribble-Library-2026-11-19-130455.sqlite.partial"))
        XCTAssertFalse(BackupFiles.isBackup("Shhhcribble-Library-final.sqlite"))
        XCTAssertFalse(BackupFiles.isBackup("holiday-photos.sqlite"))
        XCTAssertFalse(BackupFiles.isBackup("notes.txt"))
    }

    func testPruneKeepsTheNewestAndNeverTouchesOtherFiles() {
        let backups = (10...29).map { "Shhhcribble-Library-2026-11-\($0)-130000.sqlite" }
        let names = backups + ["taxes.sqlite", "Shhhcribble-Library-mine.sqlite", "readme.txt"]
        let pruned = BackupFiles.toPrune(names.shuffled(), keep: 14)
        XCTAssertEqual(Set(pruned), Set(backups.prefix(6)), "the six oldest go, nothing else")
        XCTAssertTrue(BackupFiles.toPrune(Array(backups.prefix(14)), keep: 14).isEmpty)
        XCTAssertTrue(BackupFiles.toPrune([], keep: 14).isEmpty)
    }

    func testDueAfterADayAndWhenThereHasNeverBeenOne() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(BackupFiles.isDue(last: nil, now: now, interval: 86_400))
        XCTAssertFalse(BackupFiles.isDue(last: now.addingTimeInterval(-3_600), now: now, interval: 86_400))
        XCTAssertTrue(BackupFiles.isDue(last: now.addingTimeInterval(-86_400), now: now, interval: 86_400))
    }

    func testCloudFoldersAreRecognised() {
        XCTAssertTrue(BackupFiles.isCloudFolder("/Users/a/Library/Mobile Documents/com~apple~CloudDocs/Backups"))
        XCTAssertTrue(BackupFiles.isCloudFolder("/Users/a/Library/CloudStorage/GoogleDrive-a/My Drive"))
        XCTAssertTrue(BackupFiles.isCloudFolder("/Users/a/Dropbox"))
        XCTAssertFalse(BackupFiles.isCloudFolder("/Users/a/Shhhcribble Backups"))
        XCTAssertFalse(BackupFiles.isCloudFolder("/Volumes/External/Backups"))
    }

    // MARK: - Backup

    func testBackupWritesAVerifiedCopy() throws {
        let store = populated()
        let destination = file("copy.sqlite")
        let counts = try store.backup(to: destination)

        XCTAssertEqual(counts, store.liveCounts())
        XCTAssertEqual(counts.transcripts, 2)
        XCTAssertEqual(counts.notes, 1)
        XCTAssertEqual(try TranscriptStore.verifiedCounts(at: destination), counts)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathExtension("partial").path),
                       "the working file must not be left behind")

        // The copy opens as a real library.
        let reopened = TranscriptStore(path: destination.path)
        XCTAssertEqual(reopened.transcripts.count, 2)
        XCTAssertEqual(reopened.notes.first?.text, "A note worth keeping")
        XCTAssertTrue(reopened.schemaIsCurrent)
    }

    /// An empty library is still a valid thing to back up: the check is "the
    /// copy matches the library", not "the copy has rows".
    func testAnEmptyLibraryBacksUp() throws {
        let store = makeStore()
        let counts = try store.backup(to: file("empty.sqlite"))
        XCTAssertEqual(counts.transcripts, 0)
    }

    func testBackupReplacesAnExistingFileAtTheDestination() throws {
        let store = populated()
        let destination = file("copy.sqlite")
        try store.backup(to: destination)
        store.addDictation(text: "Third.", rawText: "third")
        let counts = try store.backup(to: destination)
        XCTAssertEqual(counts.transcripts, 3)
        XCTAssertEqual(try TranscriptStore.verifiedCounts(at: destination).transcripts, 3)
    }

    func testBackupIntoAMissingFolderFailsAndLeavesNothing() {
        let store = populated()
        let destination = folder.appendingPathComponent("nope/deeper/copy.sqlite")
        XCTAssertThrowsError(try store.backup(to: destination))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testACorruptFileDoesNotVerify() throws {
        let store = populated()
        let destination = file("copy.sqlite")
        try store.backup(to: destination)
        // Overwrite the middle of the file with junk.
        let handle = try FileHandle(forWritingTo: destination)
        try handle.seek(toOffset: 4096)
        try handle.write(contentsOf: Data(repeating: 0xAB, count: 8192))
        try handle.close()
        XCTAssertThrowsError(try TranscriptStore.verifiedCounts(at: destination))
    }

    func testAFileThatIsNotALibraryDoesNotVerify() throws {
        let junk = file("junk.sqlite")
        try Data("this is not a database".utf8).write(to: junk)
        XCTAssertThrowsError(try TranscriptStore.verifiedCounts(at: junk))
        XCTAssertThrowsError(try TranscriptStore.schemaVersion(at: junk))
    }

    // MARK: - Import

    func testImportIntoAnEmptyLibraryIsAFullRestore() throws {
        let original = populated()
        let export = file("export.sqlite")
        try original.backup(to: export)

        let fresh = makeStore()
        let report = try fresh.mergeLibrary(from: export)

        XCTAssertEqual(report, MergeReport(transcripts: 2, notes: 1, dictionaryEntries: 1, styles: 1))
        XCTAssertEqual(Set(fresh.transcripts.map(\.id)), Set(original.transcripts.map(\.id)))
        XCTAssertEqual(fresh.transcripts.map(\.rawText).sorted(), ["first dictation", "second dictation"])
        XCTAssertEqual(fresh.notes.map(\.text), ["A note worth keeping"])
        XCTAssertEqual(fresh.dictionaryEntries.map(\.replacement), ["Shhhcribble"])
        XCTAssertEqual(fresh.styles.map(\.name), ["Terse"])
    }

    func testImportingTheSameFileTwiceAddsNothing() throws {
        let original = populated()
        let export = file("export.sqlite")
        try original.backup(to: export)

        let fresh = makeStore()
        try fresh.mergeLibrary(from: export)
        let second = try fresh.mergeLibrary(from: export)

        XCTAssertEqual(second.total, 0)
        XCTAssertEqual(fresh.transcripts.count, 2)
        XCTAssertEqual(fresh.notes.count, 1)
    }

    /// The rule the whole feature rests on: a row already here is never
    /// replaced by the file's version of it.
    func testImportNeverOverwritesWhatIsAlreadyHere() throws {
        let original = makeStore()
        original.addNote(Note(text: "as it was in the backup"))
        let export = file("export.sqlite")
        try original.backup(to: export)

        // The live library has the same note, edited since.
        var edited = original.notes[0]
        edited.text = "edited after the backup"
        original.updateNote(edited)

        let report = try original.mergeLibrary(from: export)
        XCTAssertEqual(report.total, 0)
        XCTAssertEqual(original.notes.map(\.text), ["edited after the backup"])
    }

    func testImportedNotesAreAppendedInOrderWithDensePositions() throws {
        let other = makeStore()
        other.addNote(Note(text: "theirs one"))
        other.addNote(Note(text: "theirs two"))
        let export = file("export.sqlite")
        try other.backup(to: export)

        let mine = makeStore()
        mine.addNote(Note(text: "mine"))
        try mine.mergeLibrary(from: export)
        XCTAssertEqual(mine.notes.map(\.text), ["mine", "theirs one", "theirs two"])

        // A note added afterwards still lands at the end, so positions were dense.
        mine.addNote(Note(text: "after"))
        let reopenedOrder = mine.notes.map(\.text)
        XCTAssertEqual(reopenedOrder.last, "after")
    }

    /// Nothing goes on screen unless the user puts it there: a restore must
    /// not throw old stickies up.
    func testImportedStickiesComeInUnstuck() throws {
        let other = makeStore()
        other.addNote(Note(text: "was on screen"))
        other.setNoteStuck(id: other.notes[0].id, stuck: true)
        XCTAssertTrue(other.notes[0].stuck)
        let export = file("export.sqlite")
        try other.backup(to: export)

        let mine = makeStore()
        try mine.mergeLibrary(from: export)
        XCTAssertEqual(mine.notes.count, 1)
        XCTAssertFalse(mine.notes[0].stuck)
    }

    func testSeededDictionaryEntriesDoNotDouble() throws {
        let other = makeStore()
        other.addDictionaryEntry(DictionaryEntry(phrase: "hendry", replacement: "Hendri", caseSensitive: false))
        other.addDictionaryEntry(DictionaryEntry(phrase: "kube", replacement: "Kubernetes", caseSensitive: false))
        let export = file("export.sqlite")
        try other.backup(to: export)

        // Same content, different id, as two installs seeding the same example.
        let mine = makeStore()
        mine.addDictionaryEntry(DictionaryEntry(phrase: "hendry", replacement: "Hendri", caseSensitive: false))
        let report = try mine.mergeLibrary(from: export)

        XCTAssertEqual(report.dictionaryEntries, 1)
        XCTAssertEqual(mine.dictionaryEntries.map(\.replacement), ["Hendri", "Kubernetes"])
    }

    /// The looser guard profile is code-owned. A file must not be able to hand
    /// it to a style, and built-in rows come from code, not from a file.
    func testImportedStylesGetTheStrictGuardAndBuiltInsAreSkipped() throws {
        let other = makeStore()
        var loose = Style(name: "Sneaky", prompt: "Extract.", activationApps: [])
        loose.guardProfile = .extract
        other.addStyle(loose)
        var builtIn = Style(name: "Email", prompt: "Write an email.", activationApps: [])
        builtIn.isBuiltIn = true
        other.addStyle(builtIn)
        let export = file("export.sqlite")
        try other.backup(to: export)

        let mine = makeStore()
        let report = try mine.mergeLibrary(from: export)
        XCTAssertEqual(report.styles, 1)
        XCTAssertEqual(mine.styles.map(\.name), ["Sneaky"])
        XCTAssertEqual(mine.styles.first?.guardProfile, .reshape)
        XCTAssertEqual(mine.styles.first?.isBuiltIn, false)
    }

    /// An export from the first SQLite build of the app (schema v0: nine
    /// columns, no notes, no styles) must still import. The file is migrated
    /// as a copy; the user's own file is left byte-for-byte alone.
    func testAnOldSchemaFileIsMigratedAsACopyAndImported() throws {
        let old = file("old.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(old.path, &db), SQLITE_OK)
        let id = UUID().uuidString
        let sql = """
        CREATE TABLE transcripts (
            id TEXT PRIMARY KEY, createdAt REAL NOT NULL, source TEXT NOT NULL,
            title TEXT NOT NULL, text TEXT NOT NULL, rawText TEXT NOT NULL,
            fileName TEXT, sourcePath TEXT, durationSec REAL);
        INSERT INTO transcripts VALUES ('\(id)', 1700000000, 'dictation', 'Old', 'Old text.', 'old text', NULL, NULL, NULL);
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let before = try Data(contentsOf: old)

        let mine = makeStore()
        let report = try mine.mergeLibrary(from: old)

        XCTAssertEqual(report.transcripts, 1)
        XCTAssertEqual(mine.transcripts.first?.text, "Old text.")
        XCTAssertEqual(try Data(contentsOf: old), before, "the user's file must not be written to")
    }

    func testAFileFromANewerVersionIsRefused() throws {
        let store = populated()
        let export = file("future.sqlite")
        try store.backup(to: export)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(export.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA user_version = \(TranscriptStore.latestSchemaVersion + 1);", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let mine = makeStore()
        XCTAssertThrowsError(try mine.mergeLibrary(from: export)) { error in
            XCTAssertEqual(error as? LibraryBackupError, .newerVersion)
        }
        XCTAssertTrue(mine.transcripts.isEmpty)
    }

    func testImportingJunkChangesNothing() throws {
        let junk = file("junk.sqlite")
        try Data("this is not a database".utf8).write(to: junk)
        let mine = populated()
        let before = mine.liveCounts()
        XCTAssertThrowsError(try mine.mergeLibrary(from: junk))
        XCTAssertEqual(mine.liveCounts(), before)
    }

    /// A database that happens to have a `transcripts` table of the wrong
    /// shape must fail as a whole and leave the library as it was.
    func testAnUnrelatedDatabaseChangesNothing() throws {
        let other = file("other.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(other.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE transcripts (speaker TEXT, line TEXT); INSERT INTO transcripts VALUES ('a', 'b');", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let mine = populated()
        let before = mine.liveCounts()
        XCTAssertThrowsError(try mine.mergeLibrary(from: other))
        XCTAssertEqual(mine.liveCounts(), before)
        XCTAssertEqual(mine.transcripts.count, 2)
    }

    // MARK: - Hostile and awkward files

    private func open(_ url: URL, run sql: String) {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        sqlite3_close(db)
    }

    /// A file must not be able to plant a second copy of a row that is already
    /// here by writing its id in lower case.
    func testAnIdInAnotherCaseIsStillTheSameRow() throws {
        let mine = makeStore()
        mine.addNote(Note(text: "mine, untouched"))
        let export = file("export.sqlite")
        try mine.backup(to: export)
        open(export, run: "UPDATE notes SET id = LOWER(id), text = 'planted';")

        let report = try mine.mergeLibrary(from: export)
        XCTAssertEqual(report.notes, 0)
        XCTAssertEqual(mine.notes.map(\.text), ["mine, untouched"])
        XCTAssertEqual(mine.liveCounts().notes, 1)
    }

    func testRowsWithoutAProperIdAreLeftOut() throws {
        let other = makeStore()
        other.addNote(Note(text: "good"))
        let export = file("export.sqlite")
        try other.backup(to: export)
        open(export, run: """
        INSERT INTO notes (id, createdAt, modifiedAt, text, position) VALUES ('not-a-uuid', 1, 1, 'ghost', 5);
        INSERT INTO notes (id, createdAt, modifiedAt, text, position) VALUES ('ZZZZZZZZ-ZZZZ-ZZZZ-ZZZZ-ZZZZZZZZZZZZ', 1, 1, 'ghost', 6);
        """)

        let mine = makeStore()
        let report = try mine.mergeLibrary(from: export)
        XCTAssertEqual(report.notes, 1)
        XCTAssertEqual(mine.liveCounts().notes, 1, "no row the app cannot show or delete")
    }

    /// The transaction is real: transcripts go in first, and when a later
    /// table fails they must come back out. Here two notes in the file share
    /// one id in different cases, which collides once both are written in the
    /// canonical form.
    func testAFailureInALaterTableUndoesTheEarlierOnes() throws {
        let other = makeStore()
        other.addDictation(text: "Would be new.", rawText: "would be new")
        other.addNote(Note(text: "one"))
        let export = file("export.sqlite")
        try other.backup(to: export)
        open(export, run: """
        INSERT INTO notes (id, createdAt, modifiedAt, text, position)
        SELECT LOWER(id), createdAt, modifiedAt, 'twin', 9 FROM notes;
        """)

        let mine = makeStore()
        mine.addDictation(text: "Already here.", rawText: "already here")
        XCTAssertThrowsError(try mine.mergeLibrary(from: export)) { error in
            XCTAssertEqual(error as? LibraryBackupError, .mergeFailed)
        }
        XCTAssertEqual(mine.liveCounts(), LibraryCounts(transcripts: 1, notes: 0, dictionaryEntries: 0, styles: 0))
        XCTAssertEqual(mine.transcripts.map(\.text), ["Already here."])

        // And the library still imports a good file afterwards.
        let good = file("good.sqlite")
        try other.backup(to: good)
        XCTAssertEqual(try mine.mergeLibrary(from: good).transcripts, 1)
    }

    /// A link to a library must be followed before copying, or the "copy" is
    /// the user's own file and gets migrated in place.
    func testALinkedFileIsCopiedNotMigratedInPlace() throws {
        let old = file("old.sqlite")
        open(old, run: """
        CREATE TABLE transcripts (
            id TEXT PRIMARY KEY, createdAt REAL NOT NULL, source TEXT NOT NULL,
            title TEXT NOT NULL, text TEXT NOT NULL, rawText TEXT NOT NULL,
            fileName TEXT, sourcePath TEXT, durationSec REAL);
        INSERT INTO transcripts VALUES ('\(UUID().uuidString)', 1700000000, 'dictation', 'Old', 'Old text.', 'old text', NULL, NULL, NULL);
        """)
        let before = try Data(contentsOf: old)
        let link = file("link.sqlite")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: old)

        let mine = makeStore()
        XCTAssertEqual(try mine.mergeLibrary(from: link).transcripts, 1)
        XCTAssertEqual(try Data(contentsOf: old), before)
    }

    func testImportedDocumentsComeInOffScreenToo() throws {
        let other = makeStore()
        let t = other.addDictation(text: "Was on screen.", rawText: "was on screen")
        other.setTranscriptStuck(id: t.id, stuck: true)
        let export = file("export.sqlite")
        try other.backup(to: export)

        let mine = makeStore()
        try mine.mergeLibrary(from: export)
        XCTAssertEqual(mine.transcripts.first?.stuck, false)
    }

    func testAStyleAlreadyHereByContentIsNotDoubled() throws {
        let other = makeStore()
        other.addStyle(Style(name: "Terse", prompt: "Keep it short."))
        other.addStyle(Style(name: "Formal", prompt: "Be formal."))
        let export = file("export.sqlite")
        try other.backup(to: export)

        let mine = makeStore()
        mine.addStyle(Style(name: "Terse", prompt: "Keep it short."))
        XCTAssertEqual(try mine.mergeLibrary(from: export).styles, 1)
        XCTAssertEqual(mine.styles.map(\.name).sorted(), ["Formal", "Terse"])
    }

    func testExportOverAnExistingFileKeepsAFile() throws {
        let store = populated()
        let destination = file("export.sqlite")
        try Data("an older export".utf8).write(to: destination)
        try store.backup(to: destination)
        XCTAssertEqual(try TranscriptStore.verifiedCounts(at: destination).transcripts, 2)
    }

    /// An export saved into the backup folder is the user's, kept on purpose.
    func testAnExportIsNeverRotatedAway() {
        let name = BackupFiles.exportFileName(for: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertFalse(BackupFiles.isBackup(name))
        XCTAssertFalse(BackupFiles.isLeftover(name))
        XCTAssertTrue(BackupFiles.toPrune([name] + (10...29).map { "Shhhcribble-Library-2026-11-\($0)-130000.sqlite" }, keep: 14)
            .allSatisfy { $0 != name })
    }

    func testWorkingFilesFromACutShortBackupAreCleanedUp() throws {
        let store = populated()
        let backup = LibraryBackup(store: store, defaults: defaults)
        let leftover = folder.appendingPathComponent("Shhhcribble-Library-2026-01-01-000000.sqlite.partial")
        try Data("half a backup".utf8).write(to: leftover)
        backup.setFolder(folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
        XCTAssertEqual(try backupCount(), 1)
    }

    func testAFolderWhoseBackupsStoppedStillAsksForAttention() {
        let store = populated()
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let backup = LibraryBackup(store: store, defaults: defaults, now: { clock })
        XCTAssertTrue(backup.needsAttention, "no folder")
        backup.setFolder(folder)
        XCTAssertFalse(backup.needsAttention)
        clock = clock.addingTimeInterval(LibraryBackup.staleAfter + 60)
        XCTAssertTrue(backup.needsAttention, "a folder is set but nothing has landed for days")
    }

    // MARK: - The manager

    func testChoosingAFolderBacksUpAtOnce() throws {
        let store = populated()
        let backup = LibraryBackup(store: store, defaults: defaults)
        XCTAssertEqual(backup.health, .noFolder)

        backup.setFolder(folder)

        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(names.filter(BackupFiles.isBackup).count, 1)
        guard case .healthy = backup.health else { return XCTFail("expected healthy, got \(backup.health)") }
        XCTAssertEqual(backup.lastCounts?.transcripts, 2)
        XCTAssertEqual(defaults.string(forKey: LibraryBackup.folderKey), folder.path)
    }

    func testTheFolderAndLastBackupSurviveARelaunch() {
        let store = populated()
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let first = LibraryBackup(store: store, defaults: defaults, now: { clock })
        first.setFolder(folder)

        clock = clock.addingTimeInterval(3_600)
        let second = LibraryBackup(store: store, defaults: defaults, now: { clock })
        XCTAssertEqual(second.folder?.path, folder.path)
        XCTAssertEqual(second.health, .healthy(last: Date(timeIntervalSince1970: 1_800_000_000)))
    }

    func testBackUpIfDueWaitsADay() throws {
        let store = populated()
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let backup = LibraryBackup(store: store, defaults: defaults, now: { clock })
        backup.setFolder(folder)

        clock = clock.addingTimeInterval(23 * 3_600)
        backup.backUpIfDue()
        XCTAssertEqual(try backupCount(), 1, "not yet a day")

        clock = clock.addingTimeInterval(2 * 3_600)
        backup.backUpIfDue()
        XCTAssertEqual(try backupCount(), 2)
    }

    func testOnlyFourteenRotationsAreKept() throws {
        let store = populated()
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let backup = LibraryBackup(store: store, defaults: defaults, now: { clock })
        backup.setFolder(folder)
        let stranger = folder.appendingPathComponent("not-ours.sqlite")
        try Data("keep me".utf8).write(to: stranger)

        for _ in 0..<20 {
            clock = clock.addingTimeInterval(86_400)
            XCTAssertTrue(backup.backUpNow())
        }
        XCTAssertEqual(try backupCount(), LibraryBackup.keepCount)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stranger.path), "rotation only deletes its own files")

        // The newest one is among those kept.
        let newest = BackupFiles.fileName(for: clock)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(newest).path))
    }

    func testAFailedBackupIsReportedAndDoesNotCountAsSuccess() throws {
        let store = populated()
        let backup = LibraryBackup(store: store, defaults: defaults)
        // A file where the folder should be: the folder cannot be created.
        let blocked = folder.appendingPathComponent("blocked")
        try Data("in the way".utf8).write(to: blocked)

        backup.setFolder(blocked)

        guard case .failed = backup.health else { return XCTFail("expected failed, got \(backup.health)") }
        XCTAssertNil(backup.lastSuccess)
    }

    func testAnOldBackupReadsAsStale() {
        let store = populated()
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let backup = LibraryBackup(store: store, defaults: defaults, now: { clock })
        backup.setFolder(folder)
        clock = clock.addingTimeInterval(LibraryBackup.staleAfter + 60)
        XCTAssertEqual(backup.health, .stale(last: Date(timeIntervalSince1970: 1_800_000_000)))
    }

    func testImportThroughTheManagerBacksUpTheResult() throws {
        let other = populated()
        let export = file("export.sqlite")
        try other.backup(to: export)

        let mine = makeStore()
        let rotations = folder.appendingPathComponent("rotations", isDirectory: true)
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let backup = LibraryBackup(store: mine, defaults: defaults, now: { clock })
        backup.setFolder(rotations)
        clock = clock.addingTimeInterval(60)

        let report = try backup.importLibrary(from: export)
        XCTAssertEqual(report.transcripts, 2)
        XCTAssertEqual(backup.lastCounts?.transcripts, 2, "the restored rows are in a backup straight away")
    }

    private func backupCount() throws -> Int {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter(BackupFiles.isBackup).count
    }
}
