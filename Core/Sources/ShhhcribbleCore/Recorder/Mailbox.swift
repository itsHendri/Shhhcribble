import Foundation
import CryptoKit

/// One recording waiting in the mailbox.
public struct MailboxItem: Equatable, Sendable {
    /// The id the recorder gave the recording. It becomes the note's id.
    public var id: String
    public var size: Int?
    /// Lower-case hex SHA-256 of the file, when the mailbox supplies one.
    public var sha256: String?
    /// When the recorder says it was recorded.
    public var recordedAt: Date?
    /// False when the recorder's clock had never been set, in which case
    /// `recordedAt` cannot be trusted and the upload time is used instead.
    public var clockWasSet: Bool
    public var uploadedAt: Date?
    public var device: String?

    public init(id: String, size: Int? = nil, sha256: String? = nil, recordedAt: Date? = nil,
                clockWasSet: Bool = true, uploadedAt: Date? = nil, device: String? = nil) {
        self.id = id
        self.size = size
        self.sha256 = sha256
        self.recordedAt = recordedAt
        self.clockWasSet = clockWasSet
        self.uploadedAt = uploadedAt
        self.device = device
    }
}

/// The user's own mailbox, as a receiver sees it: list, fetch, delete.
/// A protocol so the receive flow is tested against a fake.
public protocol Mailbox: Sendable {
    func list() async throws -> [MailboxItem]
    func download(_ item: MailboxItem, to destination: URL) async throws
    /// Must be safe to repeat: deleting something already gone is a success.
    func delete(id: String) async throws
}

public enum MailboxError: LocalizedError, Equatable {
    case notConfigured
    case unauthorized
    case server(Int)
    case badResponse

    public var errorDescription: String? {
        switch self {
        case .notConfigured: return "No mailbox address is set."
        case .unauthorized:  return "The mailbox did not accept the token."
        case .server(let code): return "The mailbox answered with an error (\(code))."
        case .badResponse:   return "The mailbox sent something this app could not read."
        }
    }
}

/// Talks to the mailbox over HTTPS.
///
/// **A stand-in until the recorder session writes the real contract**
/// (2026-11-19). The routes below are this app's guess at it, shaped by the
/// eleven requests in `mac-track-a-needs-from-mailbox.md`; when the contract
/// exists, this type is the only thing that changes.
///
///     GET    {base}/api/health                 200 when the mailbox is up
///     GET    {base}/api/recordings             {"recordings": [ {id, size, sha256, recordedAt, receivedAt, durationMs, markers, device, firmware} ]}
///     GET    {base}/api/recordings/{id}        the audio, as the recorder wrote it
///     DELETE {base}/api/recordings/{id}        200 or 204; 404 also counts as done
///
/// The token goes in an `Authorization: Bearer` header and nowhere else: never
/// in a URL, never in a log.
public struct MailboxClient: Mailbox {
    public let baseURL: URL
    private let token: String
    private let session: URLSession

    public init(baseURL: URL, token: String, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.token = token
        self.session = session
    }

    public func health() async throws {
        _ = try await send("GET", "api/health")
    }

    public func list() async throws -> [MailboxItem] {
        let data = try await send("GET", "api/recordings")
        return try Self.decodeList(data)
    }

    public func download(_ item: MailboxItem, to destination: URL) async throws {
        let request = try self.request("GET", "api/recordings/\(Self.escaped(item.id))")
        let (temp, response) = try await session.download(for: request)
        try Self.check(response)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temp, to: destination)
    }

    public func delete(id: String) async throws {
        do {
            _ = try await send("DELETE", "api/recordings/\(Self.escaped(id))")
        } catch MailboxError.server(404) {
            // Already gone: another receiver got there first. That is success.
        }
    }

    // MARK: Plumbing

    private func request(_ method: String, _ path: String) throws -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        return request
    }

    private func send(_ method: String, _ path: String) async throws -> Data {
        let (data, response) = try await session.data(for: try request(method, path))
        try Self.check(response)
        return data
    }

    static func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw MailboxError.badResponse }
        switch http.statusCode {
        case 200..<300: return
        case 401, 403: throw MailboxError.unauthorized
        default: throw MailboxError.server(http.statusCode)
        }
    }

    static func escaped(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_"))) ?? id
    }

    /// Reads the list tolerantly: dates as ISO 8601 text or as seconds, and
    /// any field but the id may be missing. What the mailbox sends is data
    /// from outside; an entry without a usable id is skipped, never guessed.
    static func decodeList(_ data: Data) throws -> [MailboxItem] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { throw MailboxError.badResponse }
        let entries: [Any]
        if let object = root as? [String: Any], let list = object["recordings"] as? [Any] { entries = list }
        else if let list = root as? [Any] { entries = list }
        else { throw MailboxError.badResponse }

        func date(_ value: Any?) -> Date? {
            if let seconds = value as? Double { return Date(timeIntervalSince1970: seconds) }
            if let text = value as? String {
                if let seconds = Double(text) { return Date(timeIntervalSince1970: seconds) }
                // The mailbox writes milliseconds ("…:33.000Z"), which the
                // default ISO 8601 reader refuses; try with them, then without.
                let withFraction = ISO8601DateFormatter()
                withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                return withFraction.date(from: text) ?? ISO8601DateFormatter().date(from: text)
            }
            return nil
        }
        return entries.compactMap { entry in
            guard let object = entry as? [String: Any],
                  let id = object["id"] as? String, !id.isEmpty, id.count <= 64 else { return nil }
            return MailboxItem(id: id,
                               size: object["size"] as? Int,
                               sha256: (object["sha256"] as? String)?.lowercased(),
                               recordedAt: date(object["recordedAt"]),
                               clockWasSet: object["clockSet"] as? Bool ?? true,
                               // The live contract calls it receivedAt.
                               uploadedAt: date(object["receivedAt"]) ?? date(object["uploadedAt"]),
                               device: object["device"] as? String)
        }
    }
}

/// Makes a recorder's WAV readable after a power cut.
///
/// The recorder writes 16 kHz, 16-bit, mono WAV and fills in the two size
/// fields of the header when a recording ends. If power goes first, the audio
/// is all there but the header says zero, and nothing will open the file. The
/// sizes can be worked out from the file's own length.
public enum WAVRepair {

    public static let sampleRate: UInt32 = 16_000

    public enum Outcome: Equatable { case untouched, repaired, headerAdded }

    /// Repair the file in place if it needs it.
    @discardableResult
    public static func repairIfNeeded(at url: URL) throws -> Outcome {
        var data = try Data(contentsOf: url)
        guard data.count >= 12, data.prefix(4) == Data("RIFF".utf8), data[8..<12] == Data("WAVE".utf8) else {
            // No header at all: the bytes are raw samples. Put one in front.
            try (header(dataSize: UInt32(clamping: data.count)) + data).write(to: url, options: .atomic)
            return .headerAdded
        }
        // Walk the chunks to the one called "data".
        var offset = 12
        var dataSizeOffset: Int?
        while offset + 8 <= data.count {
            let name = data[offset..<offset + 4]
            let size = Int(readUInt32(data, offset + 4))
            if name == Data("data".utf8) { dataSizeOffset = offset + 4; break }
            offset += 8 + size + (size % 2)
        }
        guard let dataSizeOffset else { return .untouched }
        let trueData = UInt32(clamping: data.count - (dataSizeOffset + 4))
        let trueRiff = UInt32(clamping: data.count - 8)
        if readUInt32(data, dataSizeOffset) == trueData && readUInt32(data, 4) == trueRiff { return .untouched }
        writeUInt32(&data, 4, trueRiff)
        writeUInt32(&data, dataSizeOffset, trueData)
        try data.write(to: url, options: .atomic)
        return .repaired
    }

    static func header(dataSize: UInt32) -> Data {
        var h = Data()
        func append(_ text: String) { h.append(Data(text.utf8)) }
        func append32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { h.append(contentsOf: $0) } }
        func append16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { h.append(contentsOf: $0) } }
        append("RIFF"); append32(36 &+ dataSize); append("WAVE")
        append("fmt "); append32(16); append16(1); append16(1)
        append32(sampleRate); append32(sampleRate * 2); append16(2); append16(16)
        append("data"); append32(dataSize)
        return h
    }

    private static func readUInt32(_ data: Data, _ offset: Int) -> UInt32 {
        let b = data.startIndex + offset
        return UInt32(data[b]) | UInt32(data[b + 1]) << 8 | UInt32(data[b + 2]) << 16 | UInt32(data[b + 3]) << 24
    }

    private static func writeUInt32(_ data: inout Data, _ offset: Int, _ value: UInt32) {
        let b = data.startIndex + offset
        data[b] = UInt8(value & 0xFF); data[b + 1] = UInt8((value >> 8) & 0xFF)
        data[b + 2] = UInt8((value >> 16) & 0xFF); data[b + 3] = UInt8((value >> 24) & 0xFF)
    }
}

extension Data {
    /// Lower-case hex SHA-256, the form the mailbox reports.
    var sha256Hex: String {
        SHA256.hash(data: self).map { String(format: "%02x", $0) }.joined()
    }
}
