// LiveTranscriber.swift — streaming speech-to-text for one audio source (`record --live`),
// on the on-device SpeechTranscriber (macOS 26+). Finalized utterances are appended to the
// transcript (Transcript.swift); in-progress text is exposed as `partial` for display only.
//
// Audio threads never wait on recognition: callers pass an owned copy of each buffer
// (copyPCM), which is format-converted on a per-source serial queue and streamed into the
// analyzer. Times in the transcript are measured from `recordingStart`.
import AVFoundation
import Foundation
#if compiler(>=6.2)
import Speech
#endif

public struct LiveError: Error, CustomStringConvertible {
    public let description: String
    init(_ m: String) { description = m }
}

// copyPCM makes an owned copy of an audio buffer list so it can outlive the tap callback.
public func copyPCM(format: AVAudioFormat, from abl: UnsafePointer<AudioBufferList>, frames: AVAudioFrameCount) -> AVAudioPCMBuffer? {
    guard frames > 0, let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
    // Set the length first: a fresh buffer reports mDataByteSize 0 until frameLength is set.
    out.frameLength = frames
    let src = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: abl))
    let dst = UnsafeMutableAudioBufferListPointer(out.mutableAudioBufferList)
    for i in 0..<min(src.count, dst.count) {
        guard let s = src[i].mData, let d = dst[i].mData else { continue }
        let n = min(src[i].mDataByteSize, dst[i].mDataByteSize)
        memcpy(d, s, Int(n))
    }
    return out
}

public func copyPCM(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
    copyPCM(format: b.format, from: b.audioBufferList, frames: b.frameLength)
}

#if compiler(>=6.2)
@available(macOS 26, *)
public final class LiveTranscriber: @unchecked Sendable {
    public let source: TranscriptSource
    private let writer: TranscriptWriter
    private let onFinal: (TranscriptLine) -> Void
    private let log: @Sendable (String) -> Void
    private let transcriber: SpeechTranscriber
    private let analyzer: SpeechAnalyzer
    private let analyzerFormat: AVAudioFormat
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let queue: DispatchQueue
    private var converter: AVAudioConverter?  // touched only on `queue`
    private var resultsTask: Task<Void, Never>?

    private let lock = NSLock()
    private var _recordingStart = Date()
    private var audioOrigin: Date?            // wall-clock time of this source's first captured sample
    private var _partial = ""
    private var closed = false

    public var recordingStart: Date {
        get { lock.lock(); defer { lock.unlock() }; return _recordingStart }
        set { lock.lock(); _recordingStart = newValue; lock.unlock() }
    }

    public var partial: String { lock.lock(); defer { lock.unlock() }; return _partial }

    private init(source: TranscriptSource, writer: TranscriptWriter, log: @escaping @Sendable (String) -> Void,
                 onFinal: @escaping (TranscriptLine) -> Void,
                 transcriber: SpeechTranscriber, analyzer: SpeechAnalyzer, format: AVAudioFormat,
                 input: AsyncStream<AnalyzerInput>.Continuation) {
        self.source = source
        self.writer = writer
        self.onFinal = onFinal
        self.log = log
        self.transcriber = transcriber
        self.analyzer = analyzer
        self.analyzerFormat = format
        self.input = input
        self.queue = DispatchQueue(label: "dualtap.live.\(source.rawValue)")
    }

    // make loads the speech model (downloading it on first use) and starts the analyzer.
    public static func make(source: TranscriptSource, locale: Locale, writer: TranscriptWriter,
                            log: @escaping @Sendable (String) -> Void = { _ in },
                            onFinal: @escaping (TranscriptLine) -> Void) async throws -> LiveTranscriber {
        guard let loc = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw LiveError("live: SpeechTranscriber does not support \(locale.identifier)")
        }
        let t = SpeechTranscriber(locale: loc, transcriptionOptions: [],
                                  reportingOptions: [.volatileResults], attributeOptions: [.audioTimeRange])
        if let req = try await AssetInventory.assetInstallationRequest(supporting: [t]) {
            log("live: downloading the speech model for \(loc.identifier) (first run only)…")
            try await req.downloadAndInstall()
        }
        guard let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [t]) else {
            throw LiveError("live: no audio format available for SpeechTranscriber")
        }
        let analyzer = SpeechAnalyzer(modules: [t])
        let (stream, cont) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let lt = LiveTranscriber(source: source, writer: writer, log: log, onFinal: onFinal,
                                 transcriber: t, analyzer: analyzer, format: fmt, input: cont)
        lt.resultsTask = Task { await lt.collect() }
        try await analyzer.start(inputSequence: stream)
        log("live: \(source.rawValue) → SpeechTranscriber \(loc.identifier) (\(Int(fmt.sampleRate))Hz)")
        return lt
    }

    // feed takes an owned buffer from a tap (see copyPCM); conversion and recognition run
    // off the audio thread, so it never blocks the caller.
    public func feed(_ buf: AVAudioPCMBuffer) {
        let arrived = Date()
        lock.lock()
        if closed { lock.unlock(); return }
        if audioOrigin == nil {
            // The first buffer ends now; its first sample was captured frameLength/rate earlier.
            let dur = Double(buf.frameLength) / max(buf.format.sampleRate, 1)
            audioOrigin = arrived.addingTimeInterval(-dur)
        }
        lock.unlock()
        queue.async { [self] in
            guard let out = convert(buf) else { return }
            input.yield(AnalyzerInput(buffer: out))
        }
    }

    private func convert(_ buf: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if buf.format == analyzerFormat { return buf }
        if converter == nil || converter!.inputFormat != buf.format {
            converter = AVAudioConverter(from: buf.format, to: analyzerFormat)
            converter?.downmix = true // stereo system audio → mono
            if converter == nil { log("live: \(source.rawValue): cannot convert \(buf.format) → \(analyzerFormat)") }
        }
        guard let conv = converter else { return nil }
        let ratio = analyzerFormat.sampleRate / buf.format.sampleRate
        let cap = AVAudioFrameCount((Double(buf.frameLength) * ratio).rounded(.up)) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: analyzerFormat, frameCapacity: cap) else { return nil }
        var fed = false
        var err: NSError?
        let st = conv.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buf
        }
        if st == .error {
            log("live: \(source.rawValue): conversion failed: \(err.map { "\($0)" } ?? "?")")
            return nil
        }
        return out.frameLength > 0 ? out : nil
    }

    private func collect() async {
        do {
            for try await r in transcriber.results {
                let text = String(r.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if !r.isFinal {
                    lock.withLock { _partial = text }
                    continue
                }
                let (start, origin): (Date, Double) = lock.withLock {
                    _partial = ""
                    let st = _recordingStart
                    return (st, audioOrigin.map { max(0, $0.timeIntervalSince(st)) } ?? 0)
                }
                if text.isEmpty { continue }
                let s = r.range.start.seconds, e = r.range.end.seconds
                let line = TranscriptLine(source: source,
                                          start: origin + (s.isFinite ? s : 0),
                                          end: origin + (e.isFinite ? e : (s.isFinite ? s : 0)),
                                          recordingStart: start, text: text)
                do { try writer.append(line) } catch { log("live: write failed: \(error)") }
                onFinal(line)
            }
        } catch {
            log("live: \(source.rawValue): transcription stopped: \(error)")
        }
    }

    public func finish() async {
        let already: Bool = lock.withLock {
            defer { closed = true }
            return closed
        }
        if already { return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async { c.resume() } // drain conversions already queued
        }
        input.finish()
        do { try await analyzer.finalizeAndFinishThroughEndOfInput() }
        catch { log("live: \(source.rawValue): finalize failed: \(error)") }
        await resultsTask?.value
    }
}
#endif
