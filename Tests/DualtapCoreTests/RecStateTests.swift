import XCTest
@testable import DualtapCore

final class RecStateTests: XCTestCase {
    private let started = Date(timeIntervalSince1970: 1_800_000_000)

    private func state(pid: Int32? = 4242, startTime: Double? = 1_799_999_990.25) -> RecState {
        RecState(title: "t", dir: "/tmp/x", startedAt: started, pid: pid, pidStartTime: startTime)
    }

    // MARK: decoding

    func testDecodeLegacyStateWithoutPid() {
        let json = """
        {"title":"meeting","dir":"/tmp/a","started_at":"2026-07-09T01:02:03Z","stop_at":"2026-07-09T02:00:00Z"}
        """
        let s = decodeRecState(Data(json.utf8))
        XCTAssertNotNil(s)
        XCTAssertEqual(s?.title, "meeting")
        XCTAssertEqual(s?.dir, "/tmp/a")
        XCTAssertNotNil(s?.stopAt)
        XCTAssertNil(s?.pid)
        XCTAssertNil(s?.pidStartTime)
    }

    func testDecodeNewStateWithPid() {
        let json = """
        {"title":"m","dir":"/tmp/b","started_at":"2026-07-09T01:02:03Z","pid":123,"pid_start_time":1799999990.25}
        """
        let s = decodeRecState(Data(json.utf8))
        XCTAssertEqual(s?.pid, 123)
        XCTAssertEqual(s?.pidStartTime, 1_799_999_990.25)
        XCTAssertNil(s?.stopAt)
    }

    func testEncodeDecodeRoundTrip() throws {
        let s = RecState(title: "x", dir: "/tmp/c", startedAt: started,
                         stopAt: started.addingTimeInterval(60), pid: 99, pidStartTime: 1_799_999_000.123456)
        let d = try XCTUnwrap(encodeRecState(s))
        XCTAssertEqual(decodeRecState(d), s)
        let text = String(decoding: d, as: UTF8.self)
        XCTAssertTrue(text.contains("\"pid_start_time\""))
        XCTAssertTrue(text.contains("\"started_at\""))
    }

    func testDecodeGarbage() {
        XCTAssertNil(decodeRecState(Data("not json".utf8)))
    }

    // MARK: kill(pid, 0)

    func testPidExists() {
        XCTAssertTrue(pidExists(killResult: 0, errno: 0))
        XCTAssertTrue(pidExists(killResult: -1, errno: EPERM))   // alive, owned by someone else
        XCTAssertFalse(pidExists(killResult: -1, errno: ESRCH))
    }

    // MARK: verdict

    func testAliveWithMatchingStartTime() {
        let p = ProcessProbe(exists: true, startTime: 1_799_999_990.25, name: "dualtap")
        XCTAssertEqual(recordingOwnerVerdict(state: state(), probe: p, levelFresh: false), .running)
    }

    func testDeadProcess() {
        let p = ProcessProbe(exists: false)
        XCTAssertEqual(recordingOwnerVerdict(state: state(), probe: p, levelFresh: true), .dead)
    }

    func testPidReusedDetectedByStartTime() {
        // Same pid, but a process that started later — even if it is also named dualtap.
        let p = ProcessProbe(exists: true, startTime: 1_800_000_500, name: "dualtap")
        XCTAssertEqual(recordingOwnerVerdict(state: state(), probe: p, levelFresh: false), .reused)
    }

    func testEPERMProcessWithoutDetailsCountsAsRunning() {
        // kill returned EPERM and sysctl gave nothing: assume alive rather than risk a duplicate.
        let p = ProcessProbe(exists: pidExists(killResult: -1, errno: EPERM))
        XCTAssertEqual(recordingOwnerVerdict(state: state(), probe: p, levelFresh: false), .running)
    }

    func testFallbackToNameWhenStartTimeUnknown() {
        let noStart = state(startTime: nil)
        XCTAssertEqual(recordingOwnerVerdict(state: noStart,
                                             probe: ProcessProbe(exists: true, startTime: 1, name: "dualtap"),
                                             levelFresh: false), .running)
        XCTAssertEqual(recordingOwnerVerdict(state: noStart,
                                             probe: ProcessProbe(exists: true, startTime: 1, name: "Safari"),
                                             levelFresh: false), .reused)
        XCTAssertEqual(recordingOwnerVerdict(state: state(),
                                             probe: ProcessProbe(exists: true, startTime: nil, name: "zsh"),
                                             levelFresh: false), .reused)
    }

    func testLegacyStateWithoutPidUsesLevelFreshness() {
        let legacy = state(pid: nil, startTime: nil)
        XCTAssertEqual(recordingOwnerVerdict(state: legacy, probe: nil, levelFresh: true), .running)
        XCTAssertEqual(recordingOwnerVerdict(state: legacy, probe: nil, levelFresh: false), .dead)
    }
}
