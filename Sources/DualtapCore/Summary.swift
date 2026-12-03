// Summary.swift — rolling meeting summary (`dualtap summarize`) and transcript reading
// (`dualtap transcript`). Every few minutes the summarizer hands the previous summary plus
// only the utterances finalized since then to an LLM (`claude -p`) and rewrites an org file
// that Emacs shows with auto-revert. Everything here is pure or file-based so it can be
// tested without a model; the process runner lives in the executable.
import Foundation

// MARK: reading the transcript incrementally

// TranscriptEvent is one line of transcript.jsonl that the summarizer understands.
public enum TranscriptEvent: Equatable, Sendable {
    case speech(TranscriptLine)
    case screen(ScreenLine)

    public var start: Double {
        switch self { case .speech(let l): return l.start; case .screen(let l): return l.start }
    }
    public var end: Double {
        switch self { case .speech(let l): return l.end; case .screen(let l): return l.end }
    }
}

// decodeTranscriptEvent parses one JSON line; unknown kinds and broken lines give nil.
public func decodeTranscriptEvent(_ data: Data) -> TranscriptEvent? {
    struct Kind: Decodable { let kind: String }
    guard let k = try? JSONDecoder().decode(Kind.self, from: data) else { return nil }
    switch k.kind {
    case "speech": return (try? JSONDecoder().decode(TranscriptLine.self, from: data)).map(TranscriptEvent.speech)
    case "screen": return (try? JSONDecoder().decode(ScreenLine.self, from: data)).map(TranscriptEvent.screen)
    default: return nil
    }
}

// readTranscriptEvents reads the complete lines after byte `offset` and returns them with the
// offset just past the last complete line. A trailing line without "\n" (still being written)
// is left for the next read.
public func readTranscriptEvents(path: String, from offset: UInt64) -> (events: [TranscriptEvent], next: UInt64) {
    guard let h = FileHandle(forReadingAtPath: path) else { return ([], offset) }
    defer { try? h.close() }
    guard let size = try? h.seekToEnd(), size > offset else { return ([], offset) }
    guard (try? h.seek(toOffset: offset)) != nil, let data = try? h.readToEnd() else { return ([], offset) }
    guard let lastNL = data.lastIndex(of: UInt8(ascii: "\n")) else { return ([], offset) }
    let complete = data[data.startIndex...lastNL]
    let events = complete.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
        .compactMap { decodeTranscriptEvent(Data($0)) }
    return (events, offset + UInt64(complete.count))
}

// MARK: formatting

// formatClock formats seconds as mm:ss, or h:mm:ss from one hour on.
public func formatClock(_ t: Double) -> String {
    let s = Int(max(0, t))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                     : String(format: "%02d:%02d", s / 60, s % 60)
}

// formatEvent renders one event as a single human/LLM-readable line, e.g. "[03:12 相手] …".
public func formatEvent(_ e: TranscriptEvent) -> String {
    switch e {
    case .speech(let l):
        let who = l.source == .mic ? "自分" : "相手"
        return "[\(formatClock(l.start)) \(who)] \(l.text)"
    case .screen(let l):
        let ocr = l.text.replacingOccurrences(of: "\n", with: " / ")
        let cut = ocr.count > 300 ? String(ocr.prefix(300)) + "…" : ocr
        return "[\(formatClock(l.start)) 画面] (画像 \(l.image)) \(cut)"
    }
}

// selectRecent keeps the events that start within `seconds` of the latest event's end
// (the end of the transcript stands in for "now" while a meeting is running).
public func selectRecent(_ events: [TranscriptEvent], seconds: Double) -> [TranscriptEvent] {
    guard let last = events.map(\.end).max() else { return [] }
    return events.filter { $0.start >= last - seconds }
}

// MARK: prompt and org output

public let summarySections = ["要点", "決まったこと", "宿題", "未決の問い"]

// progressSection is the extra heading the model writes after the summary: what the new
// utterances added. It is cut out of the summary and appended to the org file's 経過 log,
// so the file keeps a timeline of when things were said and decided.
public let progressSection = "この間の要点"

// buildSummaryPrompt asks for an updated org body from the previous summary and new utterances.
public func buildSummaryPrompt(title: String, previous: String?, newEvents: [TranscriptEvent],
                               images: [String] = []) -> String {
    var p = """
    あなたは会議の書記です。進行中の会議「\(title)」の要約を更新してください。

    入力の説明:
    - 「前回の要約」は、これまでの発言をまとめた org-mode の本文です（初回は無し）。
    - 「新しい発言」は、前回の要約の後に確定した文字起こしです。[経過時間 話者] の形で、「自分」は録音している本人、「相手」はほかの参加者です（相手どうしは区別されていません）。
    - [経過時間 画面] の行は、会議中に画面が変わったときの記録で、画像のファイルと、画面から読み取った文字（誤りを含む）です。
    - 文字起こしは音声認識なので、誤認識を含みます。文脈から明らかな誤りだけを直し、確信が無い語はそのまま残してください。

    出力のきまり:
    - org-mode の本文だけを出力する。前置き、後書き、コードブロックの囲みは書かない。
    - 見出しは次の 4 つを、この順に、レベル 2（** ）で必ず書く: \(summarySections.map { "** " + $0 }.joined(separator: "、"))
    - 各見出しの中は「- 」で始まる箇条書きにする。該当が無ければ「- なし」と書く。
    - 宿題には、分かれば担当（自分／相手）と期限を書く。TODO キーワードは使わない。
    - 前回の要約の内容は、新しい発言で変わった所だけを直し、ほかは残す。発言に無いことは書かない。
    - 最後に、レベル 2 の見出し「** \(progressSection)」を足し、新しい発言（と画面）だけから、この間に出た話題、決まったこと、宿題を 1〜5 個の箇条書きで書く。根拠の発言の経過時間を「（12:34）」の形で添える。前回の要約に既にあることは繰り返さない。目立った内容が無ければ「- 目立った進展なし」と書く。

    """
    p += "# 前回の要約\n"
    p += (previous?.isEmpty == false ? previous! : "（無し）") + "\n\n"
    p += "# 新しい発言\n"
    p += newEvents.map(formatEvent).joined(separator: "\n") + "\n"
    if !images.isEmpty {
        p += "\n# 画面の画像\n"
        p += "前回の要約の後に変わった会議の画面です。Read ツールで画像を開き、資料の内容（図、表、グラフを含む）を発言と合わせて要約に反映してください。画面にしか無い内容は「（画面）」と書き添えてください。\n"
        p += images.map { "- " + $0 }.joined(separator: "\n") + "\n"
    }
    return p
}

// normalizeSummaryBody strips code fences and surrounding blank lines and makes sure the
// shallowest heading is level 2, so the body nests under the file's level-1 heading.
public func normalizeSummaryBody(_ raw: String) -> String {
    var lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    lines.removeAll { $0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
    while let f = lines.first, f.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeFirst() }
    while let l = lines.last, l.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
    func level(_ s: String) -> Int? {
        let stars = s.prefix { $0 == "*" }.count
        return stars > 0 && s.dropFirst(stars).first == " " ? stars : nil
    }
    if let minLevel = lines.compactMap(level).min(), minLevel != 2 {
        let shift = 2 - minLevel
        lines = lines.map { l in
            guard let lv = level(l) else { return l }
            return String(repeating: "*", count: max(1, lv + shift)) + l.dropFirst(lv)
        }
    }
    return lines.joined(separator: "\n")
}

// splitProgress cuts the 「この間の要点」 subtree out of a normalized body. It returns the
// rolling summary without it and the section's lines (headings dropped), or nil if absent.
public func splitProgress(_ body: String) -> (summary: String, progress: String?) {
    let lines = body.components(separatedBy: "\n")
    func level(_ s: String) -> Int? {
        let stars = s.prefix { $0 == "*" }.count
        return stars > 0 && s.dropFirst(stars).first == " " ? stars : nil
    }
    guard let i = lines.firstIndex(where: {
        level($0) == 2 && $0.dropFirst(3).trimmingCharacters(in: .whitespaces).hasPrefix(progressSection)
    }) else { return (body, nil) }
    var j = i + 1
    while j < lines.count, !(level(lines[j]).map { $0 <= 2 } ?? false) { j += 1 }
    var rest = Array(lines[..<i]) + Array(lines[j...])
    while let l = rest.last, l.trimmingCharacters(in: .whitespaces).isEmpty { rest.removeLast() }
    let points = lines[(i + 1)..<j].filter { level($0) == nil && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    return (rest.joined(separator: "\n"), points.isEmpty ? nil : points.joined(separator: "\n"))
}

// SummaryLogEntry is one update's 「この間の要点」, kept in order under 経過.
public struct SummaryLogEntry: Codable, Equatable, Sendable {
    public var from: Double     // meeting time (s) the update's new utterances start at
    public var through: Double  // meeting time (s) they reach
    public var updated: Date    // wall-clock time of the update
    public var points: String   // org list lines
    public init(from: Double, through: Double, updated: Date, points: String) {
        self.from = from; self.through = through; self.updated = updated; self.points = points
    }
}

// renderSummaryOrg is the whole org file: header, one level-1 heading, the summary body.
public func renderSummaryOrg(title: String, transcriptPath: String, updated: Date, through: Double,
                             body: String, log: [SummaryLogEntry] = [], timeZone: TimeZone = .current) -> String {
    let d = DateFormatter()
    d.locale = Locale(identifier: "en_US_POSIX")
    d.timeZone = timeZone
    d.dateFormat = "yyyy-MM-dd"
    let t = DateFormatter()
    t.locale = d.locale
    t.timeZone = timeZone
    t.dateFormat = "HH:mm:ss"
    var org = """
    #+title: 会議の要約: \(title)
    #+date: \(d.string(from: updated))
    # dualtap が数分ごとに書く。「要約」は毎回書き直し、「経過」は更新ごとの要点を下に足していく。
    # 手で直しても次の更新で上書きされる。
    # 文字起こし: \(transcriptPath)

    * 要約（\(t.string(from: updated)) 更新、経過 \(formatClock(through)) までの発言）
    \(body)

    """
    if !log.isEmpty {
        org += "\n* 経過\n"
        for e in log {
            org += "** \(formatClock(e.from))〜\(formatClock(e.through))（\(t.string(from: e.updated)) 更新）\n"
            org += e.points + "\n"
        }
    }
    return org
}

// summaryPaths places the org summary and its state next to the transcript.
public func summaryPaths(forTranscript transcript: String) -> (org: String, state: String) {
    let suffix = ".transcript.jsonl"
    let base = transcript.hasSuffix(suffix) ? String(transcript.dropLast(suffix.count))
                                            : (transcript as NSString).deletingPathExtension
    return (base + ".summary.org", base + ".summary.state.json")
}

// MARK: one update step

// SummaryState is persisted between updates so a restarted summarizer resumes where it left off.
public struct SummaryState: Codable, Equatable, Sendable {
    public var offset: UInt64 = 0      // bytes of transcript.jsonl already summarized
    public var through: Double = 0     // end (seconds) of the last summarized event
    public var body: String = ""       // last summary body (org, headings at level 2)
    public var log: [SummaryLogEntry] = [] // 経過: one entry per update, oldest first
    public init() {}

    enum CodingKeys: String, CodingKey { case offset, through, body, log }
    public init(from decoder: Decoder) throws { // state files from before 経過 have no log
        let c = try decoder.container(keyedBy: CodingKeys.self)
        offset = try c.decodeIfPresent(UInt64.self, forKey: .offset) ?? 0
        through = try c.decodeIfPresent(Double.self, forKey: .through) ?? 0
        body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
        log = try c.decodeIfPresent([SummaryLogEntry].self, forKey: .log) ?? []
    }
}

public enum SummaryOutcome: Equatable, Sendable {
    case noNewUtterances
    case updated(events: Int)
}

// SummaryUpdater performs one update: read new events, ask the model, write org + state.
// `ask` receives the prompt and returns the model's raw answer.
public struct SummaryUpdater {
    public let transcriptPath: String
    public let orgPath: String
    public let statePath: String
    public let title: String
    public var maxImagesPerUpdate = 8 // changed screens sent per update (cost bound)

    public init(transcriptPath: String, orgPath: String? = nil, title: String) {
        let p = summaryPaths(forTranscript: transcriptPath)
        self.transcriptPath = transcriptPath
        self.orgPath = orgPath ?? p.org
        self.statePath = p.state
        self.title = title
    }

    public func loadState() -> SummaryState {
        guard let d = FileManager.default.contents(atPath: statePath),
              let s = try? JSONDecoder().decode(SummaryState.self, from: d) else { return SummaryState() }
        return s
    }

    public func update(now: Date = Date(), ask: (String) throws -> String) throws -> SummaryOutcome {
        var state = loadState()
        let (events, next) = readTranscriptEvents(path: transcriptPath, from: state.offset)
        guard !events.isEmpty else {
            if next != state.offset { state.offset = next; try save(state) } // skipped unknown lines
            return .noNewUtterances
        }
        let dir = (transcriptPath as NSString).deletingLastPathComponent
        let images = pickEvenly(events.compactMap { e -> String? in
            guard case .screen(let l) = e, !l.image.isEmpty else { return nil }
            let abs = l.image.hasPrefix("/") ? l.image : (dir as NSString).appendingPathComponent(l.image)
            return FileManager.default.fileExists(atPath: abs) ? abs : nil
        }, max: maxImagesPerUpdate)
        let prompt = buildSummaryPrompt(title: title, previous: state.body, newEvents: events, images: images)
        let (body, points) = splitProgress(normalizeSummaryBody(try ask(prompt)))
        guard !body.isEmpty else { throw SummaryError("the model returned an empty summary") }
        let from = state.offset == 0 ? (events.map(\.start).min() ?? 0) : state.through
        state.offset = next
        state.through = max(state.through, events.map(\.end).max() ?? 0)
        state.body = body
        if let points {
            state.log.append(SummaryLogEntry(from: from, through: state.through, updated: now, points: points))
        }
        let org = renderSummaryOrg(title: title, transcriptPath: transcriptPath, updated: now,
                                   through: state.through, body: body, log: state.log)
        try writeAtomically(org, to: orgPath)
        try save(state)
        return .updated(events: events.count)
    }

    private func save(_ s: SummaryState) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try writeAtomically(String(decoding: try enc.encode(s), as: UTF8.self), to: statePath)
    }
}

public struct SummaryError: Error, CustomStringConvertible {
    public let description: String
    public init(_ m: String) { description = m }
}

// writeAtomically replaces the file in one rename so Emacs never reverts to half a file.
func writeAtomically(_ s: String, to path: String) throws {
    let url = URL(fileURLWithPath: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(s.utf8).write(to: url, options: .atomic)
}

// MARK: child process environment

// childEnvironment drops variables that would make a spawned `claude -p` think it is part
// of the calling agent session (Claude Code, herdr/relay orchestration), so the summarizer
// runs as a plain, independent one-shot request.
public func childEnvironment(_ env: [String: String]) -> [String: String] {
    let dropPrefixes = ["CLAUDE_CODE_", "RELAY_", "HERDR_"]
    let dropExact: Set<String> = ["CLAUDECODE", "CLAUDE_PID", "CLAUDE_EFFORT"]
    return env.filter { k, _ in !dropExact.contains(k) && !dropPrefixes.contains { k.hasPrefix($0) } }
}
