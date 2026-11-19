import Foundation
import os

/// Naming, rotation and timing for library backups. Pure, so the rules that
/// decide what gets deleted are tested without touching a disk.
public enum BackupFiles {
    public static let prefix = "Shhhcribble-Library-"
    public static let fileExtension = "sqlite"

    /// `Shhhcribble-Library-2026-11-19-130455.sqlite`. Year-first and
    /// zero-padded on purpose: **the name sorts by time**, so rotation never
    /// has to trust a file's modification date (which a cloud folder or a
    /// restore from another disk rewrites).
    public static func fileName(for date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "\(prefix)\(formatter.string(from: date)).\(fileExtension)"
    }

    /// The default name for an export. **Deliberately not a backup name**: an
    /// export saved into the backup folder is something the user made on
    /// purpose and means to keep, and rotation must never count it as one of
    /// its fourteen and delete it.
    public static func exportFileName(for date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return "Shhhcribble-Export-\(formatter.string(from: date)).\(fileExtension)"
    }

    /// Working files a backup that was cut short (a force quit, a crash) left
    /// behind. They carry our prefix, so they are ours to clean up.
    public static func isLeftover(_ name: String) -> Bool {
        name.hasPrefix(prefix) && (name.hasSuffix(".partial") || name.hasSuffix(".partial-journal"))
    }

    /// Only files this app named. A folder the user picked may hold anything,
    /// and rotation must never delete a file it did not write.
    public static func isBackup(_ name: String) -> Bool {
        guard name.hasPrefix(prefix), name.hasSuffix(".\(fileExtension)") else { return false }
        let stamp = name.dropFirst(prefix.count).dropLast(fileExtension.count + 1)
        let allowed = Set("0123456789-")
        return stamp.count == 17 && stamp.allSatisfy { allowed.contains($0) }
    }

    /// The backups to delete so that `keep` remain: the oldest ones, by name.
    public static func toPrune(_ names: [String], keep: Int) -> [String] {
        let backups = names.filter(isBackup).sorted(by: >)
        guard backups.count > keep else { return [] }
        return Array(backups.dropFirst(max(keep, 0)))
    }

    public static func isDue(last: Date?, now: Date, interval: TimeInterval) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= interval
    }

    /// True when the folder syncs somewhere else, which means the text in the
    /// backup leaves this Mac. The Backup page says so in words.
    public static func isCloudFolder(_ path: String) -> Bool {
        let markers = ["/Library/Mobile Documents/", "/Library/CloudStorage/",
                       "/Dropbox/", "/Google Drive/", "/OneDrive/"]
        let withSlash = path.hasSuffix("/") ? path : path + "/"
        return markers.contains { withSlash.contains($0) }
    }
}

/// Keeps a verified copy of the library in a folder the user chose, once a day,
/// and carries export and import.
///
/// Exists because the library was lost once (2026-08-31, a wiped Mac, about
/// 1,100 dictations and every note) and the only backup since has been a
/// LaunchAgent script outside the app that only Hendri has. The copy and its
/// checks live on the store (`TranscriptStore.backup(to:)`); this type owns
/// *when*, *where* and *how many*.
@MainActor
public final class LibraryBackup: ObservableObject {

    public enum Health: Equatable {
        /// No folder chosen. The library has no backup.
        case noFolder
        case healthy(last: Date)
        /// A folder is set but the newest backup is older than `staleAfter`.
        case stale(last: Date?)
        case failed(message: String)
    }

    public static let keepCount = 14
    public static let interval: TimeInterval = 24 * 60 * 60
    public static let staleAfter: TimeInterval = 3 * 24 * 60 * 60
    public static let folderKey = "backupFolderPath"
    public static let lastSuccessKey = "backupLastSuccessAt"

    @Published public private(set) var folder: URL?
    @Published public private(set) var lastSuccess: Date?
    @Published public private(set) var lastError: String?
    @Published public private(set) var lastCounts: LibraryCounts?

    private let store: TranscriptStore
    private let defaults: UserDefaults
    private let now: () -> Date
    private var timer: Timer?
    private let log = Logger(subsystem: "com.shhhcribble.app", category: "backup")

    public init(store: TranscriptStore, defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.store = store
        self.defaults = defaults
        self.now = now
        if let path = defaults.string(forKey: Self.folderKey), !path.isEmpty {
            folder = URL(fileURLWithPath: path, isDirectory: true)
        }
        let stamp = defaults.double(forKey: Self.lastSuccessKey)
        if stamp > 0 { lastSuccess = Date(timeIntervalSince1970: stamp) }
    }

    public var health: Health {
        guard folder != nil else { return .noFolder }
        if let lastError { return .failed(message: lastError) }
        guard let lastSuccess else { return .stale(last: nil) }
        return now().timeIntervalSince(lastSuccess) > Self.staleAfter
            ? .stale(last: lastSuccess)
            : .healthy(last: lastSuccess)
    }

    /// True when the user should be told outside Settings: there is no backup
    /// folder, or there is one and backups have stopped landing in it (the
    /// drive was unplugged a month ago). A folder that is set is not the same
    /// as a library that is backed up.
    public var needsAttention: Bool {
        if case .healthy = health { return false }
        return true
    }

    public var folderIsInTheCloud: Bool {
        folder.map { BackupFiles.isCloudFolder($0.path) } ?? false
    }

    /// Choose (or clear) the backup folder. Choosing one backs up at once, so
    /// the page never shows a folder with nothing in it.
    public func setFolder(_ url: URL?) {
        folder = url
        lastError = nil
        if let url {
            defaults.set(url.path, forKey: Self.folderKey)
            backUpNow()
        } else {
            defaults.removeObject(forKey: Self.folderKey)
        }
    }

    /// Back up at launch if a day has passed, then look again every hour. A
    /// timer that sleeps with the Mac fires late on wake, which is all this
    /// needs: the check is "has a day passed", not "is it exactly 13:00".
    public func start() {
        backUpIfDue()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.backUpIfDue() }
        }
    }

    public func backUpIfDue() {
        guard folder != nil,
              BackupFiles.isDue(last: lastSuccess, now: now(), interval: Self.interval) else { return }
        backUpNow()
    }

    /// Write one verified backup into the folder and prune old ones. Returns
    /// true when a new verified file is in place.
    @discardableResult
    public func backUpNow() -> Bool {
        guard let folder else { return false }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let stamp = now()
            let destination = folder.appendingPathComponent(BackupFiles.fileName(for: stamp))
            let counts = try store.backup(to: destination)
            lastCounts = counts
            lastSuccess = stamp
            lastError = nil
            defaults.set(stamp.timeIntervalSince1970, forKey: Self.lastSuccessKey)
            log.notice("Backup written: \(counts.transcripts) transcripts, \(counts.notes) notes.")
        } catch {
            lastError = error.localizedDescription
            log.error("Backup failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        prune(in: folder)
        return true
    }

    /// Delete the oldest rotations beyond `keepCount`. **A failed prune never
    /// fails a backup**: the verified file is already in place, and turning a
    /// good backup into an error is how the LaunchAgent script once reported
    /// failure on every run while still producing files.
    private func prune(in folder: URL) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else {
            log.error("Could not list the backup folder to prune it.")
            return
        }
        for name in BackupFiles.toPrune(names, keep: Self.keepCount) + names.filter(BackupFiles.isLeftover) {
            do {
                try fm.removeItem(at: folder.appendingPathComponent(name))
            } catch {
                log.error("Could not prune \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Export is the same verified file, written where the user says.
    @discardableResult
    public func export(to destination: URL) throws -> LibraryCounts {
        try store.backup(to: destination)
    }

    /// Merge a library file in. A backup is taken straight after, so the
    /// newly restored rows are covered without waiting for tomorrow.
    @discardableResult
    public func importLibrary(from source: URL) throws -> MergeReport {
        let report = try store.mergeLibrary(from: source)
        if report.total > 0 { backUpNow() }
        return report
    }
}
