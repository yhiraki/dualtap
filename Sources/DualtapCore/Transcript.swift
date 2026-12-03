// Transcript.swift — the live transcript file (`record --live`): one JSON object per
// finalized utterance, appended as the meeting goes. Downstream tools (a summarizer,
// Claude Code) tail this file while the recording is still running.
import Foundation

// TranscriptSource is the capture path an utterance came from. The mic is the local
// speaker ("self"); system audio is everyone else in the call ("other"). Remote
// speakers are not told apart from each other.
public enum TranscriptSource: String, Codable, CaseIterable, Sendable {
    case mic
    case sys

    public var speaker: String { self == .mic ? "self" : "other" }
}

// TranscriptLine is one finalized utterance.
// - start/end: seconds from the moment recording started (recState.startedAt).
// - at: wall-clock time of `start`, ISO 8601 with the local offset, for humans and joins.
public struct TranscriptLine: Codable, Equatable, Sendable {
    public var kind: String
    public var source: TranscriptSource
    public var speaker: String
    public var start: Double
    public var end: Double
    public var at: String
    public var text: String

    public init(source: TranscriptSource, start: Double, end: Double, recordingStart: Date,
                text: String, timeZone: TimeZone = .current) {
        kind = "speech"
        self.source = source
        speaker = source.speaker
        self.start = roundMillis(start)
        self.end = roundMillis(max(end, start))
        let f = ISO8601DateFormatter()
        f.timeZone = timeZone
        f.formatOptions = [.withInternetDateTime]
        at = f.string(from: recordingStart.addingTimeInterval(start))
        self.text = text
    }

    // jsonLine encodes the line as compact JSON with stable key order and no trailing newline.
    public func jsonLine() throws -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let d = try enc.encode(self)
        return String(decoding: d, as: UTF8.self)
    }
}

private func roundMillis(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }

// transcriptPath places the transcript next to the recording: "<output minus ext>.transcript.jsonl".
public func transcriptPath(forOutput output: String) -> String {
    let ns = output as NSString
    let base = ns.pathExtension.isEmpty ? output : ns.deletingPathExtension
    return base + ".transcript.jsonl"
}

// TranscriptWriter appends lines to the transcript file. It is safe to call from several
// transcribers at once; each line is written with a single write so readers that tail the
// file never see half a line from two writers interleaved.
public final class TranscriptWriter: @unchecked Sendable {
    public let path: String
    private let handle: FileHandle
    private let lock = NSLock()

    public init(path: String) throws {
        self.path = path
        let fm = FileManager.default
        let dir = (path as NSString).deletingLastPathComponent
        if !dir.isEmpty { try fm.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        if !fm.fileExists(atPath: path) {
            guard fm.createFile(atPath: path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path])
            }
        }
        handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.seekToEnd()
    }

    deinit { try? handle.close() }

    public func append(_ line: TranscriptLine) throws { try appendRaw(line.jsonLine()) }

    // appendRaw writes one already-encoded JSON object (no newline) as a line.
    public func appendRaw(_ json: String) throws {
        let data = Data((json + "\n").utf8)
        lock.lock(); defer { lock.unlock() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }
}

// tailTranscript returns up to `max` of the last utterances in the file, oldest first.
// It reads only the end of the file so it stays cheap for the live meter on long meetings;
// lines that do not decode (a partial last line, other kinds) are skipped.
public func tailTranscript(path: String, max: Int, readBytes: Int = 16 * 1024) -> [TranscriptLine] {
    guard max > 0, let h = FileHandle(forReadingAtPath: path) else { return [] }
    defer { try? h.close() }
    guard let size = try? h.seekToEnd() else { return [] }
    let from = size > UInt64(readBytes) ? size - UInt64(readBytes) : 0
    do { try h.seek(toOffset: from) } catch { return [] }
    guard let data = try? h.readToEnd() else { return [] }
    var rows = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
    if from > 0, !rows.isEmpty { rows.removeFirst() } // first row may be cut mid-line
    let dec = JSONDecoder()
    let lines = rows.compactMap { try? dec.decode(TranscriptLine.self, from: Data($0)) }
    return Array(lines.suffix(max))
}
