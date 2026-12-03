import XCTest
@testable import DualtapCore

final class ClaudeBridgeTests: XCTestCase {
    private var dir: URL!
    private let t0 = Date(timeIntervalSince1970: 1_796_000_000)

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("dualtap-bridge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func say(_ w: TranscriptWriter, _ src: TranscriptSource, _ s: Double, _ text: String) throws {
        try w.append(TranscriptLine(source: src, start: s, end: s + 2, recordingStart: t0, text: text))
    }

    func testEachPromptGetsOnlyWhatIsNewPerSession() throws {
        let t = dir.appendingPathComponent("m.transcript.jsonl").path
        let w = try TranscriptWriter(path: t)
        let hook = BridgeHook(store: BridgeStore(dir: dir.appendingPathComponent("cursors").path))
        try say(w, .mic, 5, "始めます")
        try say(w, .sys, 14, "目標は一月二十日です")

        let c1 = try XCTUnwrap(hook.context(session: "s1", transcript: t))
        XCTAssertTrue(c1.hasPrefix("[dualtap: 会議の文字起こし 00:05〜00:16 の新しい行]\n"))
        XCTAssertTrue(c1.contains("文字起こしのファイル: \(t)")) // first time: where the files are
        XCTAssertTrue(c1.contains("[00:05 自分] 始めます\n[00:14 相手] 目標は一月二十日です"))

        XCTAssertNil(try hook.context(session: "s1", transcript: t)) // nothing new → nothing added

        try say(w, .sys, 25, "一週間ずれるかもしれません")
        let c2 = try XCTUnwrap(hook.context(session: "s1", transcript: t))
        XCTAssertFalse(c2.contains("始めます"))
        XCTAssertFalse(c2.contains("文字起こしのファイル"))
        XCTAssertTrue(c2.hasSuffix("[00:25 相手] 一週間ずれるかもしれません"))

        // another Claude Code session has its own cursor and starts from the beginning
        let other = try XCTUnwrap(hook.context(session: "s2", transcript: t))
        XCTAssertTrue(other.contains("始めます") && other.contains("一週間"))
    }

    func testNewRecordingRestartsAndMissingIsQuiet() throws {
        let hook = BridgeHook(store: BridgeStore(dir: dir.appendingPathComponent("cursors").path))
        XCTAssertNil(try hook.context(session: "s", transcript: nil))
        XCTAssertNil(try hook.context(session: "s", transcript: dir.appendingPathComponent("none.jsonl").path))

        let a = dir.appendingPathComponent("a.transcript.jsonl").path
        let wa = try TranscriptWriter(path: a)
        try say(wa, .mic, 1, "一つ目の会議")
        _ = try hook.context(session: "s", transcript: a)
        let b = dir.appendingPathComponent("b.transcript.jsonl").path
        let wb = try TranscriptWriter(path: b)
        try say(wb, .sys, 1, "二つ目の会議")
        let c = try XCTUnwrap(hook.context(session: "s", transcript: b))
        XCTAssertTrue(c.contains("二つ目の会議") && c.contains("文字起こしのファイル: \(b)"))
    }

    func testEmptyTranscriptStillIntroducesFilesOnce() throws {
        let t = dir.appendingPathComponent("e.transcript.jsonl").path
        _ = try TranscriptWriter(path: t)
        let hook = BridgeHook(store: BridgeStore(dir: dir.path))
        let c = try XCTUnwrap(hook.context(session: "s", transcript: t))
        XCTAssertTrue(c.contains("（まだ発言は無い）"))
        XCTAssertNil(try hook.context(session: "s", transcript: t))
    }

    func testLongBacklogKeepsTheLatestLines() {
        let ev = (0..<1000).map { i in
            TranscriptEvent.speech(TranscriptLine(source: .sys, start: Double(i), end: Double(i) + 1,
                                                  recordingStart: t0, text: String(repeating: "あ", count: 50) + "\(i)"))
        }
        let c = try! XCTUnwrap(bridgeContext(transcript: "/m/x.transcript.jsonl", events: ev, first: false, maxChars: 5000))
        XCTAssertLessThan(c.count, 5600)
        XCTAssertTrue(c.contains("古い"))
        XCTAssertTrue(c.contains("dualtap transcript /m/x.transcript.jsonl"))
        XCTAssertTrue(c.hasSuffix("あ999"))
    }

    func testHookOutputShape() throws {
        let s = try hookOutput("[dualtap] a/b")
        XCTAssertEqual(s, #"{"hookSpecificOutput":{"additionalContext":"[dualtap] a/b","hookEventName":"UserPromptSubmit"}}"#)
    }

    func testSessionIdIsSanitizedForFileNames() throws {
        let store = BridgeStore(dir: dir.path)
        try store.save(BridgeCursor(transcript: "/x", offset: 3), session: "../../etc/passwd")
        XCTAssertEqual(store.load(session: "../../etc/passwd")?.offset, 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("etcpasswd.json").path))
    }
}
