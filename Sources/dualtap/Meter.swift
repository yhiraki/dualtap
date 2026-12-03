// Meter.swift — terminal live meter. It watches each <wav>.level file (updated every
// 0.2s with the current RMS) rather than process liveness, so silence shows up.
import DualtapCore
import Foundation

// readLevel reads <wav>.level and returns (RMS, age, valid).
private func readLevel(_ path: String) -> (Double, TimeInterval, Bool) {
    let fm = FileManager.default
    guard let attr = try? fm.attributesOfItem(atPath: path),
          let m = attr[.modificationDate] as? Date,
          let s = try? String(contentsOfFile: path, encoding: .utf8),
          let v = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) else {
        return (0, 0, false)
    }
    return (v, Date().timeIntervalSince(m), true)
}

// bar maps an RMS value to a dBFS (-60..0) bar string.
private func bar(_ rms: Double, _ width: Int) -> String {
    var norm = 0.0
    if rms > 0 { norm = (20 * log10(rms) + 60) / 60 }
    norm = min(max(norm, 0), 1)
    let f = Int(norm * Double(width))
    return String(repeating: "█", count: f) + String(repeating: "·", count: width - f)
}

private func levelLine(_ label: String, _ levelPath: String) -> String {
    let (rms, age, ok) = readLevel(levelPath)
    var tag = ""
    if !ok { tag = "  ⚠ no source" }
    else if age > 2 { tag = "  ⚠ stale (silent/stopped?)" }
    let db = rms > 0 ? 20 * log10(rms) : -99.0
    return String(format: "  %-4@ [%@] %5.0f dB%@", label as NSString, bar(rms, 30) as NSString, db, tag as NSString)
}

// terminalColumns is the tty width (80 when unknown).
private func terminalColumns() -> Int {
    var w = winsize()
    if ioctl(STDOUT_FILENO, TIOCGWINSZ, &w) == 0, w.ws_col > 0 { return Int(w.ws_col) }
    return 80
}

// fit cuts s to at most `cols` terminal columns (wide CJK characters count as 2),
// keeping the end so the latest words of a long utterance stay visible.
private func fit(_ s: String, _ cols: Int) -> String {
    let flat = s.replacingOccurrences(of: "\n", with: " ")
    var out: [Character] = []
    var used = 0
    for ch in flat.reversed() {
        let w = ch.unicodeScalars.first.map { $0.value < 0x1100 ? 1 : 2 } ?? 1
        if used + w > cols - 1 { out.append("…"); break }
        out.append(ch); used += w
    }
    return String(out.reversed())
}

private func speakerLabel(_ src: TranscriptSource) -> String { src == .mic ? "self " : "other" }

// transcriptLines renders the latest finalized utterances and the in-progress text.
private func transcriptLines(_ path: String, partials: [(TranscriptSource, String)]) -> String {
    let cols = max(terminalColumns() - 18, 20)
    var b = "\n  ── live transcript ──\n"
    for l in tailTranscript(path: path, max: 8) {
        b += "  \(formatClock(l.start)) \(speakerLabel(l.source)) " + fit(l.text, cols) + "\n"
    }
    for (src, text) in partials where !text.isEmpty {
        b += "  \u{1b}[2m  …   \(speakerLabel(src)) " + fit(text, cols) + "\u{1b}[0m\n"
    }
    return b
}

// meterFrame renders one frame; a nil rec shows the idle screen.
func meterFrame(_ rec: RecState?, header: String, partials: [(TranscriptSource, String)] = []) -> String {
    var b = "\u{1b}[H\u{1b}[2J"
    b += "● dualtap  " + header + "\n"
    b += "────────────────────────────────────────────────────\n"
    if let rec = rec {
        let el = Int(Date().timeIntervalSince(rec.startedAt))
        b += String(format: "🔴 recording: %@\n", rec.title as NSString)
        var line = String(format: "   elapsed %02d:%02d", el / 60, el % 60)
        if let stop = rec.stopAt {
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            line += "   stop@ " + f.string(from: stop)
        }
        b += line + "\n\n"
        b += levelLine("mic", rec.dir + "/mic.wav.level") + "\n"
        b += levelLine("sys", rec.dir + "/sys.wav.level") + "\n"
        if let t = rec.transcript { b += transcriptLines(t, partials: partials) }
    } else {
        b += "⚪ not recording\n"
    }
    return b
}

// runMeter draws the meter until shouldStop returns true.
func runMeter(header: String, frameRec: @escaping () -> RecState?, shouldStop: @escaping () -> Bool,
              partials: (() -> [(TranscriptSource, String)])? = nil) {
    print("\u{1b}[?25l", terminator: "") // hide cursor
    while !shouldStop() {
        let frame = meterFrame(frameRec(), header: header, partials: partials?() ?? [])
        FileHandle.standardOutput.write(frame.data(using: .utf8)!)
        Thread.sleep(forTimeInterval: 0.15)
    }
    print("\u{1b}[?25h", terminator: "") // show cursor
}

// cmdMonitor watches state.json and renders until interrupted.
func cmdMonitor() {
    let flag = installSignalStop()
    runMeter(header: "monitor   (Ctrl+C to quit)", frameRec: { loadState() }, shouldStop: { flag.get() })
    print("\u{1b}[?25h")
}
