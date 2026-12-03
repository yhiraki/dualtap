// Live.swift — `record --live`: one LiveTranscriber (DualtapCore) per source, mic = "self",
// system audio = "other", both appending to <output>.transcript.jsonl. In-progress text is
// only shown on the terminal.
import AVFoundation
import DualtapCore
import Foundation

// LiveSession owns one transcriber per source and the shared transcript writer.
// Its API is synchronous so cmdRecord's plain control flow stays as it is.
final class LiveSession {
    let path: String
    private let writer: TranscriptWriter
    private var engines: [TranscriptSource: AnyObject] = [:]

    private init(path: String, writer: TranscriptWriter) {
        self.path = path
        self.writer = writer
    }

    // start loads the speech model for each source (downloading it on first use) and
    // returns once the analyzers are ready to take audio.
    static func start(sources: [TranscriptSource], path: String, locale: Locale,
                      onFinal: @escaping (TranscriptLine) -> Void) throws -> LiveSession {
        #if compiler(>=6.2)
        guard #available(macOS 26, *) else {
            throw DTError.msg("--live needs macOS 26 or later (SpeechTranscriber)")
        }
        let existed = FileManager.default.fileExists(atPath: path)
        let writer = try TranscriptWriter(path: path)
        let s = LiveSession(path: path, writer: writer)
        do {
            for src in sources {
                let t = try runBlocking {
                    try await LiveTranscriber.make(source: src, locale: locale, writer: writer,
                                                   log: { logErr($0) }, onFinal: onFinal)
                }
                s.engines[src] = t
            }
        } catch {
            if !existed { try? FileManager.default.removeItem(atPath: path) } // don't leave an empty transcript
            throw error
        }
        return s
        #else
        throw DTError.msg("--live is not available in this build (built with a pre-macOS 26 SDK)")
        #endif
    }

    // begin fixes t=0 for transcript times; call it right before the taps start.
    func begin(at recordingStart: Date) {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            for e in engines.values { (e as? LiveTranscriber)?.recordingStart = recordingStart }
        }
        #endif
    }

    // sink returns the closure a tap calls with an owned copy of each buffer.
    func sink(_ src: TranscriptSource) -> ((AVAudioPCMBuffer) -> Void)? {
        #if compiler(>=6.2)
        if #available(macOS 26, *), let e = engines[src] as? LiveTranscriber {
            return { [weak e] b in e?.feed(b) }
        }
        #endif
        return nil
    }

    // partials is the current in-progress text per source, for the terminal.
    func partials() -> [(TranscriptSource, String)] {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            return TranscriptSource.allCases.compactMap { src in
                guard let e = engines[src] as? LiveTranscriber else { return nil }
                return (src, e.partial)
            }
        }
        #endif
        return []
    }

    // finish flushes buffered audio and waits (bounded) for the last finalized utterances.
    func finish(timeout: TimeInterval = 20) {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            let all = engines.values.compactMap { $0 as? LiveTranscriber }
            let sem = DispatchSemaphore(value: 0)
            Task {
                await withTaskGroup(of: Void.self) { g in
                    for e in all { g.addTask { await e.finish() } }
                }
                sem.signal()
            }
            if sem.wait(timeout: .now() + timeout) == .timedOut {
                logErr("live: timed out waiting for the last utterances; transcript may miss the final seconds")
            }
        }
        #endif
    }
}

// runBlocking runs async work from synchronous code (the main thread is not an actor here).
private func runBlocking<T>(_ op: @escaping @Sendable () async throws -> T) throws -> T {
    let sem = DispatchSemaphore(value: 0)
    let box = ResultBox<T>()
    Task {
        do { box.r = .success(try await op()) } catch { box.r = .failure(error) }
        sem.signal()
    }
    sem.wait()
    return try box.r!.get()
}

private final class ResultBox<T>: @unchecked Sendable { var r: Result<T, Error>? }

