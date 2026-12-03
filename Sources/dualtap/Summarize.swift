// Summarize.swift — `dualtap summarize`: keep an org summary of a live transcript up to date
// with `claude -p`, and `dualtap transcript`: print the transcript for humans and for
// Claude Code (questions during a meeting). The logic is in DualtapCore/Summary.swift.
import DualtapCore
import Foundation

struct SummarizeOptions {
    var transcript: String?          // nil = follow the current `record --live` via state.json
    var output: String?              // org path (default <base>.summary.org)
    var every: TimeInterval = 180
    var once = false
    var claude = "claude"
    var model: String? = "sonnet"
    var title: String?
}

func parseSummarize(_ args: [String]) -> SummarizeOptions {
    var o = SummarizeOptions()
    var i = 0
    func next(_ name: String) -> String {
        i += 1
        guard i < args.count else { logErr("missing value for \(name)"); exit(2) }
        return args[i]
    }
    while i < args.count {
        let a = args[i]
        switch a {
        case "-o", "--output": o.output = next(a)
        case "--every":
            guard let d = parseDuration(next(a)), d >= 10 else { logErr("bad --every (e.g. 3m; at least 10s)"); exit(2) }
            o.every = d
        case "--once": o.once = true
        case "--claude": o.claude = next(a)
        case "--model":
            let m = next(a)
            o.model = (m.isEmpty || m == "default") ? nil : m
        case "--title": o.title = next(a)
        default:
            if a.hasPrefix("-") { logErr("unknown option: \(a)"); exit(2) }
            o.transcript = a
        }
        i += 1
    }
    return o
}

// runClaude runs `<claude> -p …` once with the prompt on stdin and returns stdout.
// The child gets a cleaned environment (see childEnvironment) and is killed after `timeout`.
func runClaude(_ o: SummarizeOptions, prompt: String, workDir: String, timeout: TimeInterval = 300) throws -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    // A background one-shot: no session file, no user hooks (session notes, reminders, …),
    // and only the Read tool (to open files next to the transcript, e.g. screen images).
    var args = [o.claude, "-p", "--no-session-persistence", "--output-format", "text",
                "--settings", #"{"disableAllHooks":true}"#,
                "--allowedTools", "Read", "--add-dir", workDir]
    if let m = o.model { args += ["--model", m] }
    p.arguments = args
    p.currentDirectoryURL = URL(fileURLWithPath: workDir)
    p.environment = childEnvironment(ProcessInfo.processInfo.environment)
    let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
    p.standardInput = stdin
    p.standardOutput = stdout
    p.standardError = stderr

    var out = Data(), errOut = Data()
    let group = DispatchGroup()
    for (pipe, isOut) in [(stdout, true), (stderr, false)] {
        group.enter()
        DispatchQueue.global().async {
            let d = pipe.fileHandleForReading.readDataToEndOfFile()
            if isOut { out = d } else { errOut = d }
            group.leave()
        }
    }
    try p.run()
    let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
    try? stdin.fileHandleForWriting.write(contentsOf: Data(prompt.utf8))
    try? stdin.fileHandleForWriting.close()
    p.waitUntilExit()
    killer.cancel()
    group.wait()
    guard p.terminationReason == .exit, p.terminationStatus == 0 else {
        let msg = String(decoding: errOut, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        throw SummaryError("\(o.claude) exited \(p.terminationStatus)\(p.terminationReason == .uncaughtSignal ? " (killed after \(Int(timeout))s)" : ""): \(msg.prefix(300))")
    }
    return String(decoding: out, as: UTF8.self)
}

func cmdSummarize(_ o: SummarizeOptions) {
    let flag = installSignalStop()
    let follow = o.transcript == nil

    // Resolve the transcript: explicit path, or wait for a `record --live` to publish one.
    var path = o.transcript.map { ($0 as NSString).expandingTildeInPath }
    var title = o.title
    if follow {
        var announced = false
        while path == nil && !flag.get() {
            if let st = loadState(), let t = st.transcript {
                path = t
                if title == nil { title = st.title }
            } else {
                if !announced { logErr("summarize: waiting for `dualtap record --live` to start…"); announced = true }
                Thread.sleep(forTimeInterval: 1)
            }
        }
        guard path != nil else { return }
    }
    let transcript = path!
    if title == nil || title == "recording" {
        let base = (transcript as NSString).lastPathComponent
        title = base.hasSuffix(".transcript.jsonl") ? String(base.dropLast(".transcript.jsonl".count)) : base
    }
    if follow, let org = loadState()?.summary {
        logErr("summarize: `record` is already summarizing this meeting → \(org)")
        logErr("summarize: start record with --no-summary to run summarize separately")
        return
    }
    let updater = SummaryUpdater(transcriptPath: transcript, orgPath: o.output.map { ($0 as NSString).expandingTildeInPath },
                                 title: title!)
    logErr("summarize: \(transcript) → \(updater.orgPath) (every \(Int(o.every))s)")
    let tick = summaryTick(updater, o)

    if o.once { tick(); return }

    var nextAt = Date().addingTimeInterval(o.every)
    while true {
        if flag.get() { tick(); break }
        if follow && loadState()?.transcript != transcript {
            // Recording stopped; `record` clears state.json only after the last utterances
            // are written, so this final update sees the whole meeting.
            tick()
            logErr("summarize: recording ended")
            break
        }
        if Date() >= nextAt {
            tick()
            nextAt = Date().addingTimeInterval(o.every)
        }
        Thread.sleep(forTimeInterval: 0.5)
    }
    logErr("summarize: done → \(updater.orgPath)")
}

// summaryTick returns one update step that logs instead of throwing (a failed update is
// retried with the same lines next time).
func summaryTick(_ updater: SummaryUpdater, _ o: SummarizeOptions) -> () -> Void {
    let workDir = (updater.transcriptPath as NSString).deletingLastPathComponent
    return {
        do {
            switch try updater.update(ask: { try runClaude(o, prompt: $0, workDir: workDir) }) {
            case .noNewUtterances: break
            case .updated(let n): logErr("summarize: updated with \(n) new line(s) → \(updater.orgPath)")
            }
        } catch {
            logErr("summarize: update failed (will retry): \(error)")
        }
    }
}

// SummaryLoop runs the summarizer inside `record --live` on its own thread, so the summary
// grows during the meeting without a second terminal. finish() makes the last update after
// the transcript is complete and waits for it.
final class SummaryLoop {
    let updater: SummaryUpdater
    private let options: SummarizeOptions
    private let stopFlag = Flag()
    private let done = DispatchSemaphore(value: 0)

    init(transcript: String, title: String, options: SummarizeOptions) {
        updater = SummaryUpdater(transcriptPath: transcript, title: title)
        self.options = options
    }

    func start() {
        let tick = summaryTick(updater, options)
        let every = options.every, stop = stopFlag, done = done
        let t = Thread {
            var nextAt = Date().addingTimeInterval(every)
            while !stop.get() {
                if Date() >= nextAt {
                    tick()
                    nextAt = Date().addingTimeInterval(every)
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
            done.signal()
        }
        t.name = "dualtap.summary"
        t.start()
    }

    // finish stops the timer (waiting for an update in flight) and runs the final update.
    func finish() {
        stopFlag.set()
        done.wait()
        logErr("summarize: final update…")
        summaryTick(updater, options)()
    }
}

// cmdTranscript prints the transcript as "[mm:ss 自分|相手] text" lines.
func cmdTranscript(_ args: [String]) {
    var path: String?
    var since: Double?
    var tail: Int?
    var i = 0
    while i < args.count {
        let a = args[i]
        func next() -> String {
            i += 1
            guard i < args.count else { logErr("missing value for \(a)"); exit(2) }
            return args[i]
        }
        switch a {
        case "--since":
            guard let d = parseDuration(next()) else { logErr("bad --since (e.g. 10m)"); exit(2) }
            since = d
        case "--tail":
            guard let n = Int(next()), n > 0 else { logErr("bad --tail"); exit(2) }
            tail = n
        default:
            if a.hasPrefix("-") { logErr("unknown option: \(a)"); exit(2) }
            path = (a as NSString).expandingTildeInPath
        }
        i += 1
    }
    if path == nil {
        guard let t = loadState()?.transcript else {
            logErr("no `record --live` is running; pass a transcript path (…/<name>.transcript.jsonl)")
            exit(1)
        }
        path = t
    }
    guard FileManager.default.fileExists(atPath: path!) else { logErr("not found: \(path!)"); exit(1) }
    var events = readTranscriptEvents(path: path!, from: 0).events
    if let s = since { events = selectRecent(events, seconds: s) }
    if let n = tail { events = Array(events.suffix(n)) }
    print("# transcript: \(path!)")
    for e in events { print(formatEvent(e)) }
}
