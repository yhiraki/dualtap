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
    var live = false             // transcribe while recording → <output>.transcript.jsonl
    var liveLocale = "ja_JP"     // SpeechTranscriber locale for --live
    var screen = false           // with --live: keep changed meeting-screen frames + OCR
    var screenApp: String?       // window to shoot (app name / bundle id / title); nil = auto
    var screenFull = false       // shoot the whole main display instead of a window
    var screenEvery: TimeInterval = 3
    var summary = true           // with --live: keep <output>.summary.org growing (claude -p)
    var summaryEvery: TimeInterval = 180
}

// Flag is a lock-guarded stop flag set from a signal handler and polled by the meter loop.
final class Flag {
    private let lock = NSLock()
    private var v = false
    func set() { lock.lock(); v = true; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return v }
}

private var signalSources: [DispatchSourceSignal] = []

// installSignalStop traps SIGINT/SIGTERM on a background queue so the flag flips
// even while the main thread is blocked drawing the meter.
func installSignalStop() -> Flag {
    let flag = Flag()
    let q = DispatchQueue(label: "dualtap.signal")
    for s in [SIGINT, SIGTERM] {
        signal(s, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: s, queue: q)
        src.setEventHandler { flag.set() }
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

    let flag = installSignalStop()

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
    let ext = o.container.rawValue
    let output = resolveOutputPath(userOutput: o.output, timestamp: ts, ext: ext,
                                   cwd: FileManager.default.currentDirectoryPath)
    let tty = isatty(1) != 0

    // --live: load the speech models before any audio flows so no speech is missed.
    var live: LiveSession?
    if o.live {
        var sources: [TranscriptSource] = []
        if !o.noMic { sources.append(.mic) }
        if !o.noSystem { sources.append(.sys) }
        do {
            live = try LiveSession.start(sources: sources, path: transcriptPath(forOutput: output),
                                         locale: Locale(identifier: o.liveLocale)) { line in
                // The tty meter shows the transcript itself; otherwise stream it to stderr.
                if !tty { logErr("[\(line.speaker) \(formatClock(line.start))] \(line.text)") }
            }
        } catch {
            logErr("cannot start live transcription: \(error)")
            exit(1)
        }
        logErr("live: transcript → \(live!.path)")
    }

    let dir = Paths.stagingDir + "/" + ts
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

    // Transcript times are seconds from recStart, which is also state.json's started_at.
    let recStart = Date()
    live?.begin(at: recStart)

    var sys: SysTap?
    var mic: MicTap?
    do {
        if !o.noSystem {
            let s = SysTap(outWav: dir + "/sys.wav")
            s.onBuffer = live?.sink(.sys)
            try s.start()
            sys = s
        }
        if !o.noMic {
            let m = MicTap(outWav: dir + "/mic.wav", device: o.micDevice)
            m.onBuffer = live?.sink(.mic)
            try m.start()
            mic = m
        }
    } catch {
        logErr("failed to start: \(error)")
        sys?.stop(); mic?.stop()
        live?.finish(timeout: 5)
        try? FileManager.default.removeItem(atPath: dir)
        exit(1)
    }

    var screen: ScreenTap?
    if o.screen, let l = live {
        let st = ScreenTap(transcriptPath: l.path, writer: l.writer, recordingStart: recStart,
                           every: o.screenEvery, prefer: o.screenApp, fullScreen: o.screenFull)
        do { try st.start(); screen = st } catch { logErr("screen: cannot start: \(error)") }
    }

    // --live also summarizes by default: the org summary is rewritten and its 経過 grows
    // every few minutes, without a separate `dualtap summarize`.
    var summary: SummaryLoop?
    if o.summary, let l = live {
        var so = SummarizeOptions()
        so.every = o.summaryEvery
        if findExecutable(so.claude) == nil {
            logErr("summary: `claude` not found on PATH; recording without a summary (--no-summary hides this)")
        } else {
            let title = o.title == "recording" ? (l.path as NSString).lastPathComponent
                .replacingOccurrences(of: ".transcript.jsonl", with: "") : o.title
            let s = SummaryLoop(transcript: l.path, title: title, options: so)
            s.start()
            summary = s
            logErr("summary: every \(Int(o.summaryEvery))s → \(s.updater.orgPath)")
        }
    }

    var deadline: Date?
    if let dur = o.duration { deadline = recStart.addingTimeInterval(dur) }
    if let sa = o.stopAt { deadline = deadline.map { min($0, sa) } ?? sa }

    saveState(RecState(title: o.title, dir: dir, startedAt: recStart, stopAt: deadline, transcript: live?.path,
                       summary: summary?.updater.orgPath))

    // reached is true when the user interrupts or the auto-stop deadline passes.
    let reached: () -> Bool = { flag.get() || (deadline.map { Date() >= $0 } ?? false) }

    if tty {
        let hdr = deadline == nil ? "record   (Ctrl+C to stop and save)"
                                  : "record   (Ctrl+C to stop; auto-stops at deadline)"
        runMeter(header: hdr, frameRec: { loadState() }, shouldStop: reached,
                 partials: live.map { l in { l.partials() } })
        print("\u{1b}[?25h")
    } else {
        logErr("recording... send SIGINT/SIGTERM to stop")
        while !reached() { Thread.sleep(forTimeInterval: 0.2) }
    }

    mic?.stop()
    sys?.stop()
    screen?.stop()
    if let l = live {
        // Finalize before clearing state.json: `summarize` takes the cleared state as the
        // signal that the transcript is complete.
        l.finish()
        logErr("live: transcript saved → \(l.path)")
    }
    saveState(nil)
    if let s = summary {
        s.finish() // the whole transcript is written now
        logErr("summary: saved → \(s.updater.orgPath)")
    }

    let hasMic = !o.noMic && FileManager.default.fileExists(atPath: dir + "/mic.wav")
    let hasSys = !o.noSystem && FileManager.default.fileExists(atPath: dir + "/sys.wav")
    waitSettle(dir: dir, hasMic: hasMic, hasSys: hasSys)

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
            FileHandle.standardError.write(line.data(using: .utf8)!)
        }
        Thread.sleep(forTimeInterval: 0.2)
    }
    if tty { FileHandle.standardError.write("\r\u{1b}[K".data(using: .utf8)!) }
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

