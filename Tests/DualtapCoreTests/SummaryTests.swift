import XCTest
@testable import DualtapCore

final class SummaryTests: XCTestCase {
    private var dir: URL!
    private let t0 = Date(timeIntervalSince1970: 1_796_000_000)
    private let utc = TimeZone(identifier: "UTC")!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("dualtap-summary-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func line(_ src: TranscriptSource, _ s: Double, _ text: String) -> TranscriptLine {
        TranscriptLine(source: src, start: s, end: s + 2, recordingStart: t0, text: text, timeZone: utc)
    }

    private func append(_ path: String, _ lines: [TranscriptLine]) throws {
        let w = try TranscriptWriter(path: path)
        for l in lines { try w.append(l) }
    }

    func testReadIncrementallyAndLeavePartialLine() throws {
        let p = dir.appendingPathComponent("m.transcript.jsonl").path
        try append(p, [line(.mic, 0, "一"), line(.sys, 3, "二")])
        let (e1, o1) = readTranscriptEvents(path: p, from: 0)
        XCTAssertEqual(e1.count, 2)
        // a line still being written (no newline yet) must not be consumed
        let h = try FileHandle(forWritingTo: URL(fileURLWithPath: p))
        try h.seekToEnd(); try h.write(contentsOf: Data(#"{"kind":"speech","so"#.utf8)); try h.close()
        let (e2, o2) = readTranscriptEvents(path: p, from: o1)
        XCTAssertEqual(e2, [])
        XCTAssertEqual(o2, o1)
    }

    func testUnknownKindsAreSkipped() {
        XCTAssertNil(decodeTranscriptEvent(Data(#"{"kind":"future","x":1}"#.utf8)))
        XCTAssertNil(decodeTranscriptEvent(Data("not json".utf8)))
    }

    func testFormatAndClock() {
        XCTAssertEqual(formatClock(75.9), "01:15")
        XCTAssertEqual(formatClock(3725), "1:02:05")
        XCTAssertEqual(formatEvent(.speech(line(.mic, 61, "はい"))), "[01:01 自分] はい")
        XCTAssertEqual(formatEvent(.speech(line(.sys, 5, "どうも"))), "[00:05 相手] どうも")
    }

    func testSelectRecent() {
        let ev = [0.0, 100, 290, 300].map { TranscriptEvent.speech(line(.sys, $0, "x")) }
        XCTAssertEqual(selectRecent(ev, seconds: 60).map(\.start), [290, 300])
        XCTAssertEqual(selectRecent([], seconds: 60), [])
    }

    func testPromptCarriesPreviousAndOnlyNew() {
        let p = buildSummaryPrompt(title: "定例", previous: "** 要点\n- 前回の内容",
                                   newEvents: [.speech(line(.sys, 10, "リリースは来月です"))])
        XCTAssertTrue(p.contains("「定例」"))
        XCTAssertTrue(p.contains("- 前回の内容"))
        XCTAssertTrue(p.contains("[00:10 相手] リリースは来月です"))
        for s in summarySections { XCTAssertTrue(p.contains("** " + s)) }
        XCTAssertTrue(buildSummaryPrompt(title: "x", previous: nil, newEvents: []).contains("（無し）"))
    }

    func testNormalizeBody() {
        XCTAssertEqual(normalizeSummaryBody("```org\n* 要点\n- a\n** 詳細\n```\n"), "** 要点\n- a\n*** 詳細")
        XCTAssertEqual(normalizeSummaryBody("\n** 要点\n- a\n\n"), "** 要点\n- a")
        XCTAssertEqual(normalizeSummaryBody("*** 要点\n- *強調* は見出しではない"), "** 要点\n- *強調* は見出しではない")
    }

    func testRenderOrg() {
        let org = renderSummaryOrg(title: "定例", transcriptPath: "/m/a.transcript.jsonl",
                                   updated: t0, through: 125, body: "** 要点\n- a", timeZone: utc)
        XCTAssertTrue(org.hasPrefix("#+title: 会議の要約: 定例\n#+date: 2026-11-30\n"))
        XCTAssertTrue(org.contains("* 要約（00:53:20 更新、経過 02:05 までの発言）\n** 要点\n- a\n"))
    }

    func testSummaryPaths() {
        XCTAssertEqual(summaryPaths(forTranscript: "/m/a.transcript.jsonl").org, "/m/a.summary.org")
        XCTAssertEqual(summaryPaths(forTranscript: "/m/a.transcript.jsonl").state, "/m/a.summary.state.json")
        XCTAssertEqual(summaryPaths(forTranscript: "/m/x.jsonl").org, "/m/x.summary.org")
    }

    func testUpdaterPassesOnlyNewUtterancesAndKeepsState() throws {
        let p = dir.appendingPathComponent("m.transcript.jsonl").path
        let u = SummaryUpdater(transcriptPath: p, title: "定例")
        var prompts: [String] = []
        let ask: (String) throws -> String = { prompt in
            prompts.append(prompt)
            return "```\n* 要点\n- 更新 \(prompts.count)\n```"
        }

        XCTAssertEqual(try u.update(now: t0, ask: ask), .noNewUtterances) // no file yet
        try append(p, [line(.mic, 0, "始めます"), line(.sys, 5, "お願いします")])
        XCTAssertEqual(try u.update(now: t0, ask: ask), .updated(events: 2))
        XCTAssertEqual(try u.update(now: t0, ask: ask), .noNewUtterances) // nothing new → model not called
        XCTAssertEqual(prompts.count, 1)

        try append(p, [line(.sys, 60, "次の議題です")])
        // a fresh updater (restarted process) resumes from the saved state
        let u2 = SummaryUpdater(transcriptPath: p, title: "定例")
        XCTAssertEqual(try u2.update(now: t0, ask: ask), .updated(events: 1))
        XCTAssertEqual(prompts.count, 2)
        XCTAssertFalse(prompts[1].contains("始めます"))
        XCTAssertTrue(prompts[1].contains("[01:00 相手] 次の議題です"))
        XCTAssertTrue(prompts[1].contains("- 更新 1")) // previous summary carried over

        let org = try String(contentsOfFile: u.orgPath, encoding: .utf8)
        XCTAssertTrue(org.contains("経過 01:02 までの発言"))
        XCTAssertTrue(org.contains("** 要点\n- 更新 2"))
        XCTAssertEqual(u2.loadState().through, 62)
    }

    func testUpdaterKeepsStateWhenModelFails() throws {
        let p = dir.appendingPathComponent("f.transcript.jsonl").path
        try append(p, [line(.mic, 0, "a")])
        let u = SummaryUpdater(transcriptPath: p, title: "x")
        struct Boom: Error {}
        XCTAssertThrowsError(try u.update(ask: { _ in throw Boom() }))
        XCTAssertThrowsError(try u.update(ask: { _ in "  \n```\n```" })) // empty answer
        XCTAssertEqual(u.loadState(), SummaryState())
        XCTAssertFalse(FileManager.default.fileExists(atPath: u.orgPath))
        XCTAssertEqual(try u.update(ask: { _ in "** 要点\n- a" }), .updated(events: 1)) // retried next time
    }

    func testSplitProgressCutsTheSectionOut() {
        let body = "** 要点\n- a\n** 決まったこと\n- なし\n** この間の要点\n- 予算が決まった（01:10）\n\n- 宿題が出た（02:00）\n** 宿題\n- b"
        let (sum, pts) = splitProgress(body)
        XCTAssertEqual(sum, "** 要点\n- a\n** 決まったこと\n- なし\n** 宿題\n- b")
        XCTAssertEqual(pts, "- 予算が決まった（01:10）\n- 宿題が出た（02:00）")
        XCTAssertEqual(splitProgress("** 要点\n- a").progress, nil)
        XCTAssertTrue(buildSummaryPrompt(title: "t", previous: nil, newEvents: []).contains("** この間の要点"))
    }

    func testProgressAccumulatesUnderKeihaInOrder() throws {
        let p = dir.appendingPathComponent("m.transcript.jsonl").path
        try append(p, [line(.mic, 5, "始めます"), line(.sys, 70, "予算は三百万で確定です")])
        let u = SummaryUpdater(transcriptPath: p, title: "定例")
        var prompts: [String] = []
        func answer(_ pts: String) -> (String) throws -> String {
            { prompts.append($0); return "** 要点\n- 予算\n** 決まったこと\n- 三百万\n** 宿題\n- なし\n** 未決の問い\n- なし\n** この間の要点\n" + pts }
        }
        XCTAssertEqual(try u.update(now: t0, ask: answer("- 予算が三百万に決まった（01:10）")), .updated(events: 2))
        try append(p, [line(.mic, 200, "資料は金曜に送ります")])
        XCTAssertEqual(try u.update(now: t0.addingTimeInterval(180), ask: answer("- 自分が資料を金曜に送る（03:20）")),
                       .updated(events: 1))

        XCTAssertFalse(prompts[1].contains("この間の要点\n- 予算")) // the log is not fed back as the summary
        let org = try String(contentsOfFile: u.orgPath, encoding: .utf8)
        let summaryPart = org.components(separatedBy: "* 経過\n")[0]
        XCTAssertFalse(summaryPart.contains("この間の要点"))
        let log = org.components(separatedBy: "* 経過\n")[1]
        let first = try XCTUnwrap(log.range(of: "** 00:05〜01:12"))
        let second = try XCTUnwrap(log.range(of: "** 01:12〜03:22"))
        XCTAssertLessThan(first.lowerBound, second.lowerBound) // oldest first, newest at the bottom
        XCTAssertTrue(log.contains("- 予算が三百万に決まった（01:10）") && log.hasSuffix("- 自分が資料を金曜に送る（03:20）\n"))
        XCTAssertEqual(u.loadState().log.count, 2)

        // a restarted summarizer keeps the log
        try append(p, [line(.sys, 300, "以上です")])
        _ = try SummaryUpdater(transcriptPath: p, title: "定例").update(now: t0, ask: answer("- 閉会（05:00）"))
        XCTAssertEqual(u.loadState().log.map(\.through), [72, 202, 302])
    }

    func testOldStateWithoutLogStillLoads() throws {
        let p = dir.appendingPathComponent("o.transcript.jsonl").path
        let u = SummaryUpdater(transcriptPath: p, title: "x")
        try #"{"body":"** 要点\n- a","offset":10,"through":4}"#.write(toFile: u.statePath, atomically: true, encoding: .utf8)
        let st = u.loadState()
        XCTAssertEqual(st.offset, 10)
        XCTAssertEqual(st.log, [])
    }

    func testChildEnvironmentDropsAgentSessionVariables() {
        let env = ["PATH": "/bin", "HOME": "/h", "RELAY_AGENT": "a/b", "RELAY_DB": "x", "HERDR_ENV": "1",
                   "CLAUDECODE": "1", "CLAUDE_CODE_SESSION_ID": "s", "CLAUDE_PID": "1", "ANTHROPIC_API_KEY": "k"]
        XCTAssertEqual(childEnvironment(env), ["PATH": "/bin", "HOME": "/h", "ANTHROPIC_API_KEY": "k"])
    }
}
