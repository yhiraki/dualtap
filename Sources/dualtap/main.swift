// dualtap — record microphone and system audio together on macOS, no BlackHole.
//
// usage:
//   dualtap record [options] [output]   record until Ctrl+C, then combine
//   dualtap monitor                     live meter for an in-progress recording
//   dualtap summarize [transcript]      keep an org summary of a live transcript (claude -p)
//   dualtap transcript [transcript]     print a live transcript (for Claude Code questions)
//   dualtap claude [transcript]         Claude Code that receives the live transcript
//   dualtap devices                     list input devices
//   dualtap menubar                     menu bar recording indicator
//   dualtap --help | --version
import CoreAudio
import DualtapCore
import Foundation

func usage() {
    print("""
    dualtap \(version) — record mic + system audio together on macOS

    usage:
      dualtap record [options] [output]
      dualtap monitor
      dualtap summarize [options] [transcript.jsonl]
      dualtap transcript [--since DUR] [--tail N] [transcript.jsonl]
      dualtap claude [transcript.jsonl] [-- claude options]
      dualtap devices
      dualtap menubar

    record options:
      -o, --output PATH        output file (default ./dualtap-<timestamp>.<ext>)
      -f, --format wav|m4a     container (default wav)
      -t, --tracks MODE        combined | separate | both (default combined: L=mic R=sys)
      -r, --rate HZ            resample both sources to HZ (default 48000)
          --transcribe         preset for speech-to-text: 16k m4a, combined
          --mic-device NAME    pin mic by device name or UID (default: auto-probe)
          --no-mic             record system audio only
          --no-system          record microphone only
          --title NAME         label shown in monitor/menubar
      -x, --exec CMD           run CMD after saving ({} or $DUALTAP_OUTPUT = output path)
          --delay DUR          wait DUR before starting (e.g. 10s, 5m, 1h30m)
          --start-at TIME      wait until wall-clock TIME to start (HH:mm[:ss])
          --duration DUR       auto-stop DUR after recording starts (alias --for)
          --stop-at TIME       auto-stop at wall-clock TIME (HH:mm[:ss])
          --live               transcribe mic (self) and system audio (other) while recording;
                               finalized utterances → <output>.transcript.jsonl (macOS 26+)
          --live-locale ID     speech locale for --live (default ja_JP)
          --screen             with --live: shoot the meeting window every 3s, keep changed
                               frames in <output>.screens/ and add their OCR to the transcript
          --screen-app NAME    window to shoot: app name, bundle id or title (implies --screen)
          --screen-full        shoot the whole main display instead (implies --screen)
          --screen-every DUR   capture interval (default 3s)
          --no-summary         with --live: don't summarize (by default --live keeps
                               <output>.summary.org up to date with claude -p every 3m:
                               a rewritten summary plus a growing 経過 of each update's points)
          --summary-every DUR  summary update interval (default 3m)

    summarize: the same summary as `record --live` makes by itself, for a recording started
    with --no-summary or for a finished transcript.
    summarize options (without a path, follows the running `record --live` and stops with it):
      -o, --output PATH        org file (default <name>.summary.org next to the transcript)
          --every DUR          update interval (default 3m)
          --once               update once and exit
          --model NAME         model for claude -p (default sonnet; "default" = claude's own)
          --claude CMD         claude executable (default claude on PATH)
          --title NAME         meeting title in the summary

    claude: start Claude Code that gets the live transcript. Each message you send carries the
    utterances (and screen changes) finalized since your previous message. Without a path it
    follows the running `record --live`. --dry-run prints the command (JSON array) instead.

    transcript options (without a path, reads the running `record --live`):
          --since DUR          only the last DUR of the meeting (e.g. 10m)
          --tail N             only the last N lines
    """)
}

func parseRecord(_ args: [String]) -> RecordOptions {
    var o = RecordOptions()
    var formatSet = false, rateSet = false, tracksSet = false
    var delaySecs: TimeInterval?
    var startAtStr: String?
    var stopAtStr: String?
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
        case "-f", "--format":
            guard let c = Container(rawValue: next(a)) else { logErr("bad --format (wav|m4a)"); exit(2) }
            o.container = c; formatSet = true
        case "-t", "--tracks":
            guard let t = Tracks(rawValue: next(a)) else { logErr("bad --tracks (combined|separate|both)"); exit(2) }
            o.tracks = t; tracksSet = true
        case "-r", "--rate":
            guard let r = Int(next(a)), r > 0 else { logErr("bad --rate"); exit(2) }
            o.rate = r; rateSet = true
        case "--transcribe":
            if !formatSet { o.container = .m4a }
            if !rateSet { o.rate = 16000 }
            if !tracksSet { o.tracks = .combined }
        case "--mic-device": o.micDevice = next(a)
        case "--no-mic": o.noMic = true
        case "--no-system": o.noSystem = true
        case "--title": o.title = next(a)
        case "-x", "--exec": o.exec = next(a)
        case "--delay":
            guard let d = parseDuration(next(a)) else { logErr("bad --delay (e.g. 10s, 5m, 1h30m)"); exit(2) }
            delaySecs = d
        case "--start-at": startAtStr = next(a)
        case "--duration", "--for":
            guard let d = parseDuration(next(a)) else { logErr("bad --duration (e.g. 30s, 45m, 1h)"); exit(2) }
            o.duration = d
        case "--stop-at": stopAtStr = next(a)
        case "--live": o.live = true
        case "--live-locale": o.liveLocale = next(a); o.live = true
        case "--screen": o.screen = true; o.live = true
        case "--screen-app": o.screenApp = next(a); o.screen = true; o.live = true
        case "--screen-full": o.screenFull = true; o.screen = true; o.live = true
        case "--screen-every":
            guard let d = parseDuration(next(a)), d >= 1 else { logErr("bad --screen-every (e.g. 3s)"); exit(2) }
            o.screenEvery = d; o.screen = true; o.live = true
        case "--no-summary": o.summary = false
        case "--summary-every":
            guard let d = parseDuration(next(a)), d >= 10 else { logErr("bad --summary-every (e.g. 3m; at least 10s)"); exit(2) }
            o.summaryEvery = d
        default:
            if a.hasPrefix("-") { logErr("unknown option: \(a)"); exit(2) }
            o.output = a // trailing positional output
        }
        i += 1
    }

    if delaySecs != nil && startAtStr != nil {
        logErr("--delay and --start-at are mutually exclusive"); exit(2)
    }
    let now = Date()
    if let d = delaySecs { o.startAt = now.addingTimeInterval(d) }
    if let s = startAtStr {
        guard let d = parseClockTime(s, now: now, calendar: .current) else { logErr("bad --start-at (HH:mm or HH:mm:ss)"); exit(2) }
        o.startAt = d
    }
    if let s = stopAtStr {
        guard let d = parseClockTime(s, now: now, calendar: .current) else { logErr("bad --stop-at (HH:mm or HH:mm:ss)"); exit(2) }
        o.stopAt = d
    }
    return o
}

func cmdDevices() {
    for d in inputDevices() {
        let virt = (d.transport == kAudioDeviceTransportTypeVirtual || d.transport == kAudioDeviceTransportTypeAggregate) ? " (virtual)" : ""
        print("\(d.name)  [uid=\(d.uid)]  \(inputChannelCount(d.id))ch\(virt)")
    }
}

let argv = Array(CommandLine.arguments.dropFirst())
switch argv.first {
case "record": cmdRecord(parseRecord(Array(argv.dropFirst())))
case "monitor": cmdMonitor()
case "summarize": cmdSummarize(parseSummarize(Array(argv.dropFirst())))
case "transcript": cmdTranscript(Array(argv.dropFirst()))
case "claude": cmdClaude(Array(argv.dropFirst()))
case "claude-hook": cmdClaudeHook(Array(argv.dropFirst()))
case "devices": cmdDevices()
case "menubar": cmdMenubar()
case "--version", "-v": print(version)
case "--help", "-h", "help", nil: usage()
default:
    logErr("unknown command: \(argv.first ?? "")")
    usage()
    exit(2)
}
