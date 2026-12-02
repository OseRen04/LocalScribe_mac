import Foundation

/// `source` is a stable capture-track identifier, not a diarized speaker identity.
public struct TranscriptSegment: Codable, Equatable, Identifiable, Sendable {
    public var id: String {
        "\(source):\(startSeconds):\(endSeconds):\(text)"
    }
    public let startSeconds: Double
    public let endSeconds: Double
    public let text: String
    public let source: String

    public init(startSeconds: Double, endSeconds: Double, text: String, source: String) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.text = text
        self.source = source
    }

    public var sourceLabel: String {
        switch source {
        case "system": return "システム音声"
        case "microphone": return "マイク"
        default: return source
        }
    }

    public var startTimeLabel: String { TranscriptTimestamp.format(seconds: startSeconds) }
    public var endTimeLabel: String { TranscriptTimestamp.format(seconds: endSeconds) }
}

public enum TranscriptTimestamp {
    public static func format(seconds: Double, separator: String = ".") -> String {
        // A defensive bound keeps public formatting safe for non-finite/untrusted input.
        let bounded = seconds.isFinite ? max(0, min(seconds, Double(Int64.max / 4) / 1_000)) : 0
        let milliseconds = Int64((bounded * 1_000).rounded())
        let hours = milliseconds / 3_600_000
        let minutes = (milliseconds / 60_000) % 60
        let wholeSeconds = (milliseconds / 1_000) % 60
        return "\(pad(hours, 2)):\(pad(minutes, 2)):\(pad(wholeSeconds, 2))\(separator)\(pad(milliseconds % 1_000, 3))"
    }

    private static func pad(_ value: Int64, _ width: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }
}

public enum TranscriptError: LocalizedError, Equatable {
    case invalidTrackOffset
    case invalidSegment(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidTrackOffset:
            return "録音トラックの開始時刻が不正です。"
        case .invalidSegment(let index):
            return "文字起こし結果の時刻が不正です（区間 \(index + 1)）。whisper-cli の JSON 形式を確認してください。"
        }
    }
}

/// JSON schema: ggml-org/whisper.cpp, examples/cli/cli.cpp, output_json().
/// The `offsets` fields are milliseconds, even though the underlying C API uses 10 ms.
public enum WhisperJSONParser {
    public static func parse(_ data: Data, source: String, offsetSeconds: Double = 0) throws -> [TranscriptSegment] {
        guard offsetSeconds.isFinite, offsetSeconds >= 0,
              offsetSeconds <= Double(Int64.max / 8) / 1_000 else {
            throw TranscriptError.invalidTrackOffset
        }
        let document = try JSONDecoder().decode(WhisperDocument.self, from: data)
        return try document.transcription.enumerated().compactMap { index, segment in
            guard segment.offsets.from >= 0,
                  segment.offsets.to >= segment.offsets.from,
                  segment.offsets.to <= Int64.max / 8 else {
                throw TranscriptError.invalidSegment(index)
            }
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return TranscriptSegment(
                startSeconds: Double(segment.offsets.from) / 1_000 + offsetSeconds,
                endSeconds: Double(segment.offsets.to) / 1_000 + offsetSeconds,
                text: text,
                source: source
            )
        }
    }

    private struct WhisperDocument: Decodable {
        let transcription: [WhisperSegment]
    }

    private struct WhisperSegment: Decodable {
        let offsets: Offsets
        let text: String
    }

    private struct Offsets: Decodable {
        let from: Int64
        let to: Int64
    }
}

public enum TranscriptRenderer {
    /// Keeps overlapping tracks; it never invents speaker identities or discards overlap.
    public static func merged(_ tracks: [[TranscriptSegment]]) -> [TranscriptSegment] {
        tracks.flatMap { $0 }.enumerated().sorted { lhs, rhs in
            if lhs.element.startSeconds != rhs.element.startSeconds {
                return lhs.element.startSeconds < rhs.element.startSeconds
            }
            if lhs.element.endSeconds != rhs.element.endSeconds {
                return lhs.element.endSeconds < rhs.element.endSeconds
            }
            // Stable tie breaking preserves input order for exact overlaps.
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    public static func plainText(_ segments: [TranscriptSegment]) -> String {
        guard !segments.isEmpty else { return "音声認識できた発話はありませんでした。\n" }
        return segments.map {
            "[\($0.startTimeLabel) – \($0.endTimeLabel)] \($0.sourceLabel)\n\($0.text)"
        }.joined(separator: "\n\n") + "\n"
    }

    public static func srt(_ segments: [TranscriptSegment]) -> String {
        segments.enumerated().map { index, segment in
            let start = TranscriptTimestamp.format(seconds: segment.startSeconds, separator: ",")
            // SRT requires a nonzero display interval even for a zero-duration token.
            let end = TranscriptTimestamp.format(seconds: max(segment.endSeconds, segment.startSeconds + 0.001), separator: ",")
            // Empty lines have structural meaning in SRT. Normalize only the subtitle body.
            let body = segment.text.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            return "\(index + 1)\n\(start) --> \(end)\n[\(segment.sourceLabel)] \(body)\n"
        }.joined(separator: "\n")
    }

    public static func json(_ segments: [TranscriptSegment]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(TranscriptDocument(segments: segments))
    }

    public struct TranscriptDocument: Codable, Equatable, Sendable {
        public let schemaVersion: Int
        public let timestampUnit: String
        public let segments: [TranscriptSegment]

        public init(segments: [TranscriptSegment]) {
            self.schemaVersion = 1
            self.timestampUnit = "seconds"
            self.segments = segments
        }
    }
}
