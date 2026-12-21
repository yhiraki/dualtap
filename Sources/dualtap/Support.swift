// Support.swift — shared paths, logging, recording state (state.json), afconvert.
import DualtapCore
import Foundation

enum Paths {
    static let home = NSHomeDirectory()
    static let stateDir = home + "/Library/Caches/dualtap"
    static let stagingDir = stateDir + "/staging"
    static let stateFile = stateDir + "/state.json"
    static let afconvert = "/usr/bin/afconvert"
}

enum DTError: Error, CustomStringConvertible {
    case afconvert([String], String)
    case msg(String)
    var description: String {
        switch self {
        case .afconvert(let a, let o): return "afconvert \(a.joined(separator: " ")): \(o)"
        case .msg(let m): return m
        }
    }
}

// writeOut writes to a file descriptor and ignores failures. Once the terminal is gone
// (SIGHUP, a closed pane) writes to stdout/stderr fail with EIO/EPIPE; FileHandle.write
// would raise an Objective-C exception there and crash before the recording is saved.
func writeOut(_ fd: Int32, _ s: String) {
    let bytes = Array(s.utf8)
    var off = 0
    while off < bytes.count {
        let n = bytes.withUnsafeBytes { buf in write(fd, buf.baseAddress! + off, buf.count - off) }
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { return }
        off += n
    }
}

func logErr(_ s: String) {
    writeOut(2, "dualtap: " + s + "\n")
}

// ignoreSIGPIPE makes writes to a closed pipe/terminal fail with EPIPE instead of
// killing the process. A no-op handler (not SIG_IGN) is used so that child processes
// started by --exec get the default SIGPIPE behaviour back on exec.
func ignoreSIGPIPE() {
    signal(SIGPIPE) { _ in }
}

func loadState() -> RecState? {
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: Paths.stateFile)) else { return nil }
    return decodeRecState(d)
}

func saveState(_ s: RecState?) {
    try? FileManager.default.createDirectory(atPath: Paths.stateDir, withIntermediateDirectories: true)
    let url = URL(fileURLWithPath: Paths.stateFile)
    guard let s = s else {
        try? FileManager.default.removeItem(at: url)
        return
    }
    if let d = encodeRecState(s) { try? d.write(to: url, options: .atomic) }
}

// clearStateIfOwned removes state.json only if it still describes this process, so an
// earlier recording finishing does not erase the state of one started later with --force.
func clearStateIfOwned() {
    guard let s = loadState(), s.pid == getpid() else { return }
    saveState(nil)
}

// levelsFresh is true if either .level file in dir was updated within `within` seconds.
func levelsFresh(_ dir: String, within: TimeInterval = 3) -> Bool {
    let fm = FileManager.default
    for f in ["mic.wav.level", "sys.wav.level"] {
        if let attr = try? fm.attributesOfItem(atPath: dir + "/" + f),
           let m = attr[.modificationDate] as? Date,
           Date().timeIntervalSince(m) < within {
            return true
        }
    }
    return false
}

// probeProcess asks the kernel about pid: whether it exists (kill(pid, 0)), and its
// start time and short command name (sysctl KERN_PROC_PID).
func probeProcess(_ pid: Int32) -> ProcessProbe {
    let r = kill(pid, 0)
    let exists = pidExists(killResult: r, errno: r == 0 ? 0 : errno)
    guard exists else { return ProcessProbe(exists: false) }
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else {
        return ProcessProbe(exists: true)
    }
    let tv = info.kp_proc.p_starttime
    let start = Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000
    let name = withUnsafeBytes(of: info.kp_proc.p_comm) { raw -> String in
        let bytes = raw.prefix(while: { $0 != 0 })
        return String(decoding: bytes, as: UTF8.self)
    }
    return ProcessProbe(exists: true, startTime: start, name: name.isEmpty ? nil : name)
}

// selfStartTime is this process's kernel start time, saved in state.json.
func selfStartTime() -> Double? {
    probeProcess(getpid()).startTime
}

// stateVerdict judges whether the recording described by s is still alive.
func stateVerdict(_ s: RecState) -> OwnerVerdict {
    recordingOwnerVerdict(state: s, probe: s.pid.map(probeProcess), levelFresh: levelsFresh(s.dir))
}

// runAfconvert runs the system afconvert synchronously; non-zero exit throws with its output.
func runAfconvert(_ args: [String]) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: Paths.afconvert)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try p.run()
    let out = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    if p.terminationStatus != 0 {
        throw DTError.afconvert(args, String(data: out, encoding: .utf8) ?? "")
    }
}
