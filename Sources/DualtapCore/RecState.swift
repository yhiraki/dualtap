// RecState.swift — the shared recording state (state.json) and the pure logic that
// decides whether the recording it describes is still alive.
import Foundation

// RecState is the shared recording state: record writes it, monitor/menubar read it.
// pid and pidStartTime were added later; they are optional so an older state.json
// (written before they existed) still decodes.
public struct RecState: Codable, Equatable {
    public var title: String
    public var dir: String
    public var startedAt: Date
    public var stopAt: Date?
    public var pid: Int32?
    // Start time of the recording process (seconds since 1970, from the kernel's
    // p_starttime) so a later process that reuses the same pid can be told apart.
    public var pidStartTime: Double?

    public init(title: String, dir: String, startedAt: Date, stopAt: Date? = nil,
                pid: Int32? = nil, pidStartTime: Double? = nil) {
        self.title = title
        self.dir = dir
        self.startedAt = startedAt
        self.stopAt = stopAt
        self.pid = pid
        self.pidStartTime = pidStartTime
    }

    enum CodingKeys: String, CodingKey {
        case title, dir, pid
        case startedAt = "started_at"
        case stopAt = "stop_at"
        case pidStartTime = "pid_start_time"
    }
}

public func decodeRecState(_ data: Data) -> RecState? {
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    return try? dec.decode(RecState.self, from: data)
}

public func encodeRecState(_ s: RecState) -> Data? {
    let enc = JSONEncoder()
    enc.dateEncodingStrategy = .iso8601
    enc.outputFormatting = .prettyPrinted
    return try? enc.encode(s)
}

// pidExists interprets the result of kill(pid, 0): success or EPERM (the process
// exists but belongs to someone else) means alive; anything else (ESRCH) means gone.
public func pidExists(killResult: Int32, errno err: Int32) -> Bool {
    killResult == 0 || err == EPERM
}

// ProcessProbe is what the OS reports about a pid right now.
public struct ProcessProbe: Equatable {
    public var exists: Bool
    public var startTime: Double?  // kernel start time, nil if it couldn't be read
    public var name: String?       // short command name (p_comm), nil if unknown

    public init(exists: Bool, startTime: Double? = nil, name: String? = nil) {
        self.exists = exists
        self.startTime = startTime
        self.name = name
    }
}

public enum OwnerVerdict: Equatable {
    case running  // the recording described by state.json is still going
    case dead     // its process is gone: the state is stale
    case reused   // the pid now belongs to an unrelated process: the state is stale
}

// recordingOwnerVerdict decides whether the recording described by `state` is alive.
// - No pid (state.json from an older dualtap): fall back to whether its .level files
//   are still being updated (`levelFresh`), the same signal the menu bar uses.
// - pid gone → dead.
// - Recorded start time and probed start time both known → equal means running,
//   different means the pid was reused.
// - Otherwise compare the command name with `expectedName`; an unknown name is
//   treated as running so we err on the side of refusing a second recording.
public func recordingOwnerVerdict(state: RecState, probe: ProcessProbe?, levelFresh: Bool,
                                  expectedName: String = "dualtap") -> OwnerVerdict {
    guard state.pid != nil, let probe = probe else {
        return levelFresh ? .running : .dead
    }
    if !probe.exists { return .dead }
    if let want = state.pidStartTime, let got = probe.startTime {
        return abs(want - got) < 0.5 ? .running : .reused
    }
    if let name = probe.name {
        return name == expectedName ? .running : .reused
    }
    return .running
}
