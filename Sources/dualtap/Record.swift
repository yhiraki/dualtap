// Record.swift — run mic and system capture together, stop on signal, then combine.
import Foundation
import DualtapCore

struct RecordOptions {
    var title = "recording"
    var output: String?
    var container: Container = .wav
    var tracks: Tracks = .combined
    var rate: Int?
    var micDevice: String?
    var noMic = false
    var noSystem = false
    var exec: String?
    var startAt: Date?           // wait until this moment before recording (nil = start now)
    var duration: TimeInterval?  // auto-stop this long after recording starts
    var stopAt: Date?            // auto-stop at this wall-clock moment
    var force = false            // record even if another recording is running
}

// Flag is a lock-guarded stop flag set from a signal handler and polled by the meter loop.
// It also remembers whether the stop came from SIGHUP (the terminal went away), so the
// caller can stop drawing to a terminal that no longer exists.
final class Flag {
    private let lock = NSLock()
    private var v = false
    private var hup = false
    func set(_ sig: Int32 = SIGINT) {
        lock.lock(); v = true; if sig == SIGHUP { hup = true }; lock.unlock()
    }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return v }
    func hungUp() -> Bool { lock.lock(); defer { lock.unlock() }; return hup }
}

private var signalSources: [DispatchSourceSignal] = []

// installSignalStop traps the given signals (SIGINT/SIGTERM by default) on a background
// queue so the flag flips even while the main thread is blocked drawing the meter.
// record also passes SIGHUP so closing the terminal stops and saves the recording.
func installSignalStop(_ signals: [Int32] = [SIGINT, SIGTERM]) -> Flag {
    let flag = Flag()
    let q = DispatchQueue(label: "dualtap.signal")
    for s in signals {
        signal(s, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: s, queue: q)
        src.setEventHandler { flag.set(s) }
        src.resume()
        signalSources.append(src)
    }
    return flag
}

func cmdRecord(_ o: RecordOptions) {
    if o.noMic && o.noSystem {
        logErr("nothing to record: --no-mic and --no-system are both set")
        exit(2)
    }

    ignoreSIGPIPE()
    let flag = installSignalStop([SIGINT, SIGTERM, SIGHUP])

    // Refuse to start (or to begin waiting for --start-at/--delay) while another
    // recording is running; it would overwrite state.json and vanish from the menu bar.
    if !o.force, let other = runningRecording(noteStale: true) {
        refuseSecondRecording(other)
    }

    if let startAt = o.startAt {
        waitToStart(until: startAt, flag: flag)
        if flag.get() {
            logErr("cancelled before recording started")
            return
        }
    }

    let ts: String = {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd_HHmmss"
        return f.string(from: Date())
    }()
    guard let dir = makeStagingDir(ts: ts) else {
        logErr("failed to create a staging directory under \(Paths.stagingDir)")
        exit(1)
    }

    var sys: SysTap?
    var mic: MicTap?
    do {
        if !o.noSystem {
            let s = SysTap(outWav: dir + "/sys.wav")
            try s.start()
            sys = s
        }
        if !o.noMic {
            let m = MicTap(outWav: dir + "/mic.wav", device: o.micDevice)
            try m.start()
            mic = m
        }
    } catch {
        logErr("failed to start: \(error)")
        sys?.stop(); mic?.stop()
        try? FileManager.default.removeItem(atPath: dir)
        exit(1)
    }

    let recStart = Date()
    var deadline: Date?
    if let dur = o.duration { deadline = recStart.addingTimeInterval(dur) }
    if let sa = o.stopAt { deadline = deadline.map { min($0, sa) } ?? sa }

    // Check again right before claiming state.json: another recording may have started
    // while we were waiting for --start-at/--delay or starting the taps. The check and
    // the write happen under a lock so two records can't both pass the check.
    let other: RecState? = withStateLock {
        if !o.force, let other = runningRecording(noteStale: false) { return other }
        saveState(RecState(title: o.title, dir: dir, startedAt: recStart, stopAt: deadline,
                           pid: getpid(), pidStartTime: selfStartTime()))
        return nil
    }
    if let other = other {
        mic?.stop(); sys?.stop()
        try? FileManager.default.removeItem(atPath: dir) // our own dir: names are unique
        refuseSecondRecording(other)
    }

    // reached is true when the user interrupts or the auto-stop deadline passes.
    let reached: () -> Bool = { flag.get() || (deadline.map { Date() >= $0 } ?? false) }

    if isatty(1) != 0 {
        let hdr = deadline == nil ? "record   (Ctrl+C to stop and save)"
                                  : "record   (Ctrl+C to stop; auto-stops at deadline)"
        runMeter(header: hdr, frameRec: { loadState() }, shouldStop: reached)
        if !flag.hungUp() { writeOut(1, "\u{1b}[?25h\n") }
    } else {
        logErr("recording... send SIGINT/SIGTERM/SIGHUP to stop")
        while !reached() { Thread.sleep(forTimeInterval: 0.2) }
    }

    if flag.hungUp() { logErr("terminal hung up (SIGHUP): stopping and saving") }
    mic?.stop()
    sys?.stop()
    clearStateIfOwned()

    let hasMic = !o.noMic && FileManager.default.fileExists(atPath: dir + "/mic.wav")
    let hasSys = !o.noSystem && FileManager.default.fileExists(atPath: dir + "/sys.wav")
    waitSettle(dir: dir, hasMic: hasMic, hasSys: hasSys)

    let ext = o.container.rawValue
    let output = resolveOutputPath(userOutput: o.output, timestamp: ts, ext: ext,
                                   cwd: FileManager.default.currentDirectoryPath)
    let rate = o.rate ?? 48000
    let opts = CombineOptions(output: output, container: o.container, tracks: o.tracks,
                              rate: rate, hasMic: hasMic, hasSys: hasSys)
    do {
        try combine(dir: dir, opts: opts)
    } catch {
        logErr("combine failed: \(error)")
        logErr("raw tracks kept in \(dir)")
        exit(1)
    }
    try? FileManager.default.removeItem(atPath: dir)
    logErr("done → \(output)")

    if let cmd = o.exec {
        runExec(cmd, output: output)
    }
}

// runningRecording returns the state of another recording that is still alive, or nil.
// A stale state.json (its process is gone, or the pid now belongs to something else)
// is ignored and will be overwritten; with noteStale a one-line note says so.
private func runningRecording(noteStale: Bool) -> RecState? {
    guard let s = loadState(), s.pid != getpid() else { return nil }
    switch stateVerdict(s) {
    case .running:
        return s
    case .dead, .reused:
        if noteStale {
            let who = s.pid.map { "pid \($0)" } ?? "an older dualtap"
            logErr("note: ignoring stale state.json (\(who) is no longer recording; leftover tracks may remain in \(s.dir))")
        }
        return nil
    }
}

private func refuseSecondRecording(_ s: RecState) -> Never {
    let f = DateFormatter(); f.dateFormat = "HH:mm"
    let who = s.pid.map { "pid \($0), " } ?? ""
    logErr("another recording is running (\(who)started \(f.string(from: s.startedAt)), dir \(s.dir)). Stop it first, or pass --force")
    exit(1)
}

// runExec runs a post-processing command after the recording is saved. The command
// is passed to /bin/sh -c; "{}" is replaced with the output path and the same path
// is exported as $DUALTAP_OUTPUT. A non-zero exit is reported but not fatal.
private func runExec(_ cmd: String, output: String) {
    let script = cmd.replacingOccurrences(of: "{}", with: shellQuote(output))
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", script]
    var env = ProcessInfo.processInfo.environment
    env["DUALTAP_OUTPUT"] = output
    p.environment = env
    do {
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            logErr("exec exited \(p.terminationStatus): \(cmd)")
        }
    } catch {
        logErr("exec failed to start: \(error)")
    }
}

// shellQuote wraps a string in single quotes safe for /bin/sh.
private func shellQuote(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

// waitToStart blocks until `until` is reached or the stop flag is set (Ctrl+C to cancel),
// showing a countdown on stderr so it doesn't collide with the stdout meter.
private func waitToStart(until: Date, flag: Flag) {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
    let tty = isatty(2) != 0
    while !flag.get() {
        let remain = until.timeIntervalSinceNow
        if remain <= 0 { break }
        if tty {
            let r = Int(remain.rounded(.up))
            let line = String(format: "\rdualtap: waiting to start — %02d:%02d until %@ (Ctrl+C to cancel)\u{1b}[K",
                              r / 60, r % 60, f.string(from: until) as NSString)
            writeOut(2, line)
        }
        Thread.sleep(forTimeInterval: 0.2)
    }
    if tty && !flag.hungUp() { writeOut(2, "\r\u{1b}[K") }
}

// waitSettle waits until the WAV files stop growing so the stopped taps can finalize.
private func waitSettle(dir: String, hasMic: Bool, hasSys: Bool) {
    let fm = FileManager.default
    for _ in 0..<60 {
        Thread.sleep(forTimeInterval: 1)
        func settled(_ p: String) -> Bool {
            guard let a = try? fm.attributesOfItem(atPath: p), let m = a[.modificationDate] as? Date else { return false }
            return Date().timeIntervalSince(m) > 2
        }
        let micOk = !hasMic || settled(dir + "/mic.wav")
        let sysOk = !hasSys || settled(dir + "/sys.wav")
        if micOk && sysOk { return }
    }
}
