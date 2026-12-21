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
// It is spawned in its own process group: Foundation's Process would put it in our
// (foreground) group with default signal handling, so closing the terminal during
// combine would SIGHUP afconvert, fail the combine and leave the staging dir behind.
func runAfconvert(_ args: [String]) throws {
    let (status, out) = try spawnCapture(Paths.afconvert, args)
    if status != 0 {
        throw DTError.afconvert(args, out)
    }
}

// spawnCapture runs path with args via posix_spawn in a new process group, captures
// stdout+stderr together, and returns (exit status, output). Terminal-generated
// SIGHUP/SIGINT go to the foreground group only, so they don't reach the child.
func spawnCapture(_ path: String, _ args: [String]) throws -> (Int32, String) {
    var fds: [Int32] = [0, 0]
    guard pipe(&fds) == 0 else { throw DTError.msg("pipe: \(String(cString: strerror(errno)))") }
    let (rd, wr) = (fds[0], fds[1])

    var fa: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&fa)
    defer { posix_spawn_file_actions_destroy(&fa) }
    posix_spawn_file_actions_adddup2(&fa, wr, 1)
    posix_spawn_file_actions_adddup2(&fa, wr, 2)
    posix_spawn_file_actions_addclose(&fa, rd)
    posix_spawn_file_actions_addclose(&fa, wr)

    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    defer { posix_spawnattr_destroy(&attr) }
    posix_spawnattr_setpgroup(&attr, 0) // 0 = new group led by the child
    // Restore default signal handling in the child (we ignore INT/TERM/HUP ourselves).
    var defs = sigset_t()
    sigfillset(&defs)
    posix_spawnattr_setsigdefault(&attr, &defs)
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF))

    let argv: [UnsafeMutablePointer<CChar>?] = ([path] + args).map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }

    var pid: pid_t = 0
    let rc = posix_spawn(&pid, path, &fa, &attr, argv, environ)
    close(wr)
    guard rc == 0 else {
        close(rd)
        throw DTError.msg("spawn \(path): \(String(cString: strerror(rc)))")
    }

    var out = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = buf.withUnsafeMutableBytes { read(rd, $0.baseAddress, $0.count) }
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { break }
        out.append(contentsOf: buf[0..<n])
    }
    close(rd)

    var st: Int32 = 0
    while waitpid(pid, &st, 0) < 0 && errno == EINTR {}
    // WIFEXITED / WEXITSTATUS (macros not imported into Swift)
    let status: Int32 = (st & 0x7f) == 0 ? (st >> 8) & 0xff : 128 + (st & 0x7f)
    return (status, String(decoding: out, as: UTF8.self))
}

// withStateLock runs body while holding an exclusive flock on a lock file next to
// state.json, so "is another recording running?" and "write state.json" happen as
// one step across concurrent record processes. Held only briefly.
func withStateLock<T>(_ body: () -> T) -> T {
    try? FileManager.default.createDirectory(atPath: Paths.stateDir, withIntermediateDirectories: true)
    let fd = open(Paths.stateDir + "/state.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
    if fd >= 0 {
        while flock(fd, LOCK_EX) < 0 && errno == EINTR {}
    }
    defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
    return body()
}

// makeStagingDir creates a fresh staging directory for timestamp ts. mkdir fails with
// EEXIST if another recording started in the same second already took the name, in
// which case the next suffixed name is tried.
func makeStagingDir(ts: String) -> String? {
    try? FileManager.default.createDirectory(atPath: Paths.stagingDir, withIntermediateDirectories: true)
    for attempt in 0..<100 {
        let dir = Paths.stagingDir + "/" + stagingDirName(timestamp: ts, attempt: attempt)
        if mkdir(dir, 0o755) == 0 { return dir }
        if errno != EEXIST { return nil }
    }
    return nil
}
