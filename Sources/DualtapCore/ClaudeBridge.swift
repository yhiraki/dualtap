// ClaudeBridge.swift — feed a live transcript into an interactive Claude Code session
// (`dualtap claude`). Claude Code is started with a UserPromptSubmit hook (`dualtap
// claude-hook`); every time the user sends a message, the hook adds the utterances (and
// screen changes) finalized since that session's previous message as extra context. Nothing
// is sent while the user is silent, so an idle session costs nothing, and the session stays
// the normal Claude Code UI with its tools.
import Foundation

// BridgeCursor remembers, per Claude Code session, how far into which transcript it has read.
public struct BridgeCursor: Codable, Equatable, Sendable {
    public var transcript: String
    public var offset: UInt64
    public init(transcript: String, offset: UInt64) { self.transcript = transcript; self.offset = offset }
}

public struct BridgeStore: Sendable {
    public let dir: String
    public init(dir: String) { self.dir = dir }

    private func path(_ session: String) -> String {
        let safe = session.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return (dir as NSString).appendingPathComponent((safe.isEmpty ? "default" : safe) + ".json")
    }

    public func load(session: String) -> BridgeCursor? {
        guard let d = FileManager.default.contents(atPath: path(session)) else { return nil }
        return try? JSONDecoder().decode(BridgeCursor.self, from: d)
    }

    public func save(_ c: BridgeCursor, session: String) throws {
        try writeAtomically(String(decoding: try JSONEncoder().encode(c), as: UTF8.self), to: path(session))
    }
}

// bridgeContext returns the text to add before the user's message, or nil when nothing new.
// The first injection for a transcript also says where the files are. When more than
// `maxChars` is new (joining late in a long meeting), only the latest lines are included and
// the reply is told how to read the rest.
public func bridgeContext(transcript: String, events: [TranscriptEvent], first: Bool,
                          maxChars: Int = 40_000) -> String? {
    guard !events.isEmpty || first else { return nil }
    var lines = events.map(formatEvent)
    var omitted = 0
    var size = lines.reduce(0) { $0 + $1.count + 1 }
    while size > maxChars && lines.count > 1 {
        size -= lines.removeFirst().count + 1
        omitted += 1
    }
    var out = "[dualtap: 会議の文字起こし"
    if let f = events.first, let l = events.last {
        out += " \(formatClock(f.start))〜\(formatClock(l.end)) の新しい行"
    }
    out += "]\n"
    if first {
        let dir = (transcript as NSString).deletingLastPathComponent
        let org = summaryPaths(forTranscript: transcript).org
        out += "文字起こしのファイル: \(transcript)\n"
        out += "要約（dualtap summarize を動かしているとき）: \(org)\n"
        out += "画面の画像のパスは \(dir) からの相対パス。\n"
    }
    if omitted > 0 {
        out += "（長いので古い \(omitted) 行を省いた。全文は `dualtap transcript \(transcript)` で読める）\n"
    }
    if events.isEmpty { out += "（まだ発言は無い）\n" }
    out += lines.joined(separator: "\n")
    return out
}

// BridgeHook is one run of the UserPromptSubmit hook.
public struct BridgeHook {
    public let store: BridgeStore
    public init(store: BridgeStore) { self.store = store }

    // context reads what is new in `transcript` for `session` and advances the cursor.
    // A different transcript than last time (a new recording) starts from its beginning.
    public func context(session: String, transcript: String?) throws -> String? {
        guard let t = transcript, FileManager.default.fileExists(atPath: t) else { return nil }
        let prev = store.load(session: session)
        let start = prev?.transcript == t ? prev!.offset : 0
        let (events, next) = readTranscriptEvents(path: t, from: start)
        let first = prev?.transcript != t
        guard let text = bridgeContext(transcript: t, events: events, first: first) else { return nil }
        try store.save(BridgeCursor(transcript: t, offset: next), session: session)
        return text
    }
}

// hookOutput wraps context in the JSON a UserPromptSubmit hook prints on stdout.
public func hookOutput(_ context: String) throws -> String {
    let obj = ["hookSpecificOutput": ["hookEventName": "UserPromptSubmit", "additionalContext": context]]
    let enc = JSONEncoder()
    enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return String(decoding: try enc.encode(obj), as: UTF8.self)
}

// bridgeSystemPrompt is appended to Claude Code's system prompt by `dualtap claude`.
public let bridgeSystemPrompt = """
あなたは進行中の会議に同席し、ユーザー（録音している本人）を手伝う。ユーザーがメッセージを送るたびに、前回の後に確定した会議の文字起こしが「[dualtap: 会議の文字起こし …]」として文脈に足される。
- 話者の「自分」はユーザー、「相手」はほかの参加者（相手どうしは区別できない）。名前は本文から明らかなときだけ使う。
- 文字起こしは音声認識なので誤認識を含む。文脈から明らかな誤りだけを直し、答えが不確かな語に左右されるときはそう言う。
- 根拠にした行の時刻を「（12:34 相手）」のように添える。
- [mm:ss 画面] の行は共有画面が変わった記録。数字や図を問われたら、画像を Read で開いて確かめる。
- 会議中なので、答えは短く、結論から。
- 文字起こしのファイルと要約のファイルは書き換えない。
"""
