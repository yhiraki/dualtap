import XCTest
@testable import DualtapCore

final class TranscriptTests: XCTestCase {
    private var tmpDir: URL!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dualtap-transcript-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    private let start = Date(timeIntervalSince1970: 1_796_000_000) // 2026-11-30T00:53:20Z
    private let utc = TimeZone(identifier: "UTC")!

    func testSpeakerFollowsSource() {
        XCTAssertEqual(TranscriptSource.mic.speaker, "self")
        XCTAssertEqual(TranscriptSource.sys.speaker, "other")
    }

    func testLineFieldsAndRounding() {
        let l = TranscriptLine(source: .sys, start: 12.34567, end: 15.0004, recordingStart: start,
                               text: "こんにちは", timeZone: utc)
        XCTAssertEqual(l.kind, "speech")
        XCTAssertEqual(l.speaker, "other")
        XCTAssertEqual(l.start, 12.346)
        XCTAssertEqual(l.end, 15.0)
        XCTAssertEqual(l.at, "2026-11-30T00:53:32Z")
    }

    func testEndNeverBeforeStart() {
        let l = TranscriptLine(source: .mic, start: 5, end: 4, recordingStart: start, text: "x", timeZone: utc)
        XCTAssertEqual(l.end, 5)
    }

    func testJSONLineIsStableAndSingleLine() throws {
        let l = TranscriptLine(source: .mic, start: 1.5, end: 2.25, recordingStart: start,
                               text: "資料は/docs に\n置きました", timeZone: utc)
        let s = try l.jsonLine()
        XCTAssertFalse(s.contains("\n"))
        XCTAssertEqual(s, #"{"at":"2026-11-30T00:53:21Z","end":2.25,"kind":"speech","source":"mic","speaker":"self","start":1.5,"text":"資料は/docs に\n置きました"}"#)
        let back = try JSONDecoder().decode(TranscriptLine.self, from: Data(s.utf8))
        XCTAssertEqual(back, l)
    }

    func testTranscriptPathNextToOutput() {
        XCTAssertEqual(transcriptPath(forOutput: "/inbox/rec.m4a"), "/inbox/rec.transcript.jsonl")
        XCTAssertEqual(transcriptPath(forOutput: "/a.b/rec"), "/a.b/rec.transcript.jsonl")
        XCTAssertEqual(transcriptPath(forOutput: "/tmp/dualtap-20260708_180513.wav"),
                       "/tmp/dualtap-20260708_180513.transcript.jsonl")
    }

    func testWriterAppendsAndKeepsExistingLines() throws {
        let p = tmpDir.appendingPathComponent("sub/t.transcript.jsonl").path
        let a = TranscriptLine(source: .mic, start: 0, end: 1, recordingStart: start, text: "一", timeZone: utc)
        let b = TranscriptLine(source: .sys, start: 1, end: 2, recordingStart: start, text: "二", timeZone: utc)
        do {
            let w = try TranscriptWriter(path: p)
            try w.append(a)
        }
        let w2 = try TranscriptWriter(path: p) // reopening appends rather than truncating
        try w2.append(b)
        let rows = try String(contentsOfFile: p, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(tailTranscript(path: p, max: 10), [a, b])
    }

    func testWriterConcurrentAppendsStayWholeLines() throws {
        let p = tmpDir.appendingPathComponent("c.jsonl").path
        let w = try TranscriptWriter(path: p)
        DispatchQueue.concurrentPerform(iterations: 200) { i in
            let src: TranscriptSource = i % 2 == 0 ? .mic : .sys
            let l = TranscriptLine(source: src, start: Double(i), end: Double(i) + 0.5,
                                   recordingStart: start, text: String(repeating: "あ", count: 50 + i), timeZone: utc)
            try? w.append(l)
        }
        let rows = try String(contentsOfFile: p, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(rows.count, 200)
        let dec = JSONDecoder()
        for r in rows { XCTAssertNoThrow(try dec.decode(TranscriptLine.self, from: Data(r.utf8))) }
    }

    func testTailReadsOnlyTheEnd() throws {
        let p = tmpDir.appendingPathComponent("long.jsonl").path
        let w = try TranscriptWriter(path: p)
        for i in 0..<500 {
            try w.append(TranscriptLine(source: .mic, start: Double(i), end: Double(i) + 1,
                                        recordingStart: start, text: "発言 \(i)", timeZone: utc))
        }
        let last = tailTranscript(path: p, max: 3, readBytes: 1024)
        XCTAssertEqual(last.map(\.text), ["発言 497", "発言 498", "発言 499"])
    }

    func testTailSkipsBrokenAndMissing() throws {
        XCTAssertEqual(tailTranscript(path: tmpDir.appendingPathComponent("none").path, max: 5), [])
        let p = tmpDir.appendingPathComponent("broken.jsonl").path
        let good = try TranscriptLine(source: .sys, start: 0, end: 1, recordingStart: start, text: "ok", timeZone: utc).jsonLine()
        try (good + "\n{\"kind\":\"screen\"}\n{\"at\":").write(toFile: p, atomically: true, encoding: .utf8)
        XCTAssertEqual(tailTranscript(path: p, max: 5).map(\.text), ["ok"])
    }
}
