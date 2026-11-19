import XCTest
@testable import Shhhcribble

/// Transcribes a fixed folder of clips and writes what came out, so a change
/// to the speech library can be compared before and after.
///
/// **A report, not an assertion**, like the prompt bench: it asserts only that
/// the clips were transcribed. Whether two reports differ, and whether a
/// difference matters, is read by a person (see `Testing/asr/README.md`).
///
/// Opt-in, because it loads the speech model. It runs only when the marker
/// file exists; the file's one line is the label for the report:
///
/// ```bash
/// bash Testing/asr/make-corpus.sh
/// echo "0.13.6" > /tmp/shhhcribble-asr-regression
/// xcodebuild -scheme Shhhcribble -configuration Debug -destination 'platform=macOS' \
///   test -only-testing:ShhhcribbleTests/AsrRegressionTests
/// rm /tmp/shhhcribble-asr-regression
/// ```
@MainActor
final class AsrRegressionTests: XCTestCase {

    private static let marker = "/tmp/shhhcribble-asr-regression"

    func testTranscribeCorpus() async throws {
        guard let label = try? String(contentsOfFile: Self.marker, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty else {
            throw XCTSkip("Opt-in: write a label into \(Self.marker) to run.")
        }
        // The repo root, from this file's own path.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let corpus = root.appendingPathComponent("Testing/asr/corpus")
        let clips = try FileManager.default.contentsOfDirectory(at: corpus, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "wav" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !clips.isEmpty else {
            throw XCTSkip("No clips. Run: bash Testing/asr/make-corpus.sh")
        }

        let engine = TranscriptionEngine()
        await engine.loadModel(variant: "parakeet-v3")
        XCTAssertTrue(engine.isReady, "model did not load: \(engine.statusText)")

        var lines: [String] = []
        for clip in clips {
            let started = Date()
            let result = try await engine.transcribeFile(url: clip)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            lines.append("\(clip.lastPathComponent)\t\(result.text)")
            print("[asr] \(clip.lastPathComponent) \(ms) ms: \(result.text)")
        }
        XCTAssertEqual(lines.count, clips.count)

        let out = root.appendingPathComponent("Testing/asr/transcripts-\(label).txt")
        try (lines.joined(separator: "\n") + "\n").write(to: out, atomically: true, encoding: .utf8)
    }
}
