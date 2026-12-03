import AVFoundation
import XCTest
@testable import DualtapCore
#if compiler(>=6.2)
import Speech
#endif

final class LiveTranscriberTests: XCTestCase {
    // The system-audio tap delivers 48 kHz interleaved stereo float32.
    private let tapFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                          channels: 2, interleaved: true)!

    func testCopyPCMInterleavedIsIndependentCopy() throws {
        let src = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: tapFormat, frameCapacity: 4))
        src.frameLength = 4
        let p = UnsafeMutableAudioBufferListPointer(src.mutableAudioBufferList)[0].mData!
            .assumingMemoryBound(to: Float.self)
        for i in 0..<8 { p[i] = Float(i) / 10 }
        let c = try XCTUnwrap(copyPCM(src))
        p[0] = 9 // mutating the source after the copy must not leak into it
        XCTAssertEqual(c.frameLength, 4)
        let q = UnsafeMutableAudioBufferListPointer(c.mutableAudioBufferList)[0].mData!
            .assumingMemoryBound(to: Float.self)
        XCTAssertEqual((0..<8).map { q[$0] }, (0..<8).map { Float($0) / 10 })
    }

    func testCopyPCMNonInterleaved() throws {
        let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 2, interleaved: false)!
        let src = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 3))
        src.frameLength = 3
        for c in 0..<2 { for i in 0..<3 { src.floatChannelData![c][i] = Float(c * 10 + i) } }
        let c = try XCTUnwrap(copyPCM(src))
        XCTAssertEqual((0..<3).map { c.floatChannelData![1][$0] }, [10, 11, 12])
        XCTAssertEqual((0..<3).map { c.floatChannelData![0][$0] }, [0, 1, 2])
    }

    func testCopyPCMEmptyIsNil() throws {
        let src = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: tapFormat, frameCapacity: 16))
        XCTAssertNil(copyPCM(src))
    }

    // End-to-end: Japanese speech synthesized with `say`, cut into 10 ms tap-format buffers
    // and fed like the system tap does, must come out as a transcript close to the script.
    func testStreamsJapaneseSpeechIntoTranscript() async throws {
        #if compiler(>=6.2)
        guard #available(macOS 26, *) else { throw XCTSkip("SpeechTranscriber needs macOS 26") }
        guard let loc = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ja_JP")) else {
            throw XCTSkip("ja_JP is not supported by SpeechTranscriber here")
        }
        let probe = SpeechTranscriber(locale: loc, transcriptionOptions: [],
                                      reportingOptions: [.volatileResults], attributeOptions: [.audioTimeRange])
        // The test runner often reports `.supported` even when the shared model is already on
        // disk (assets are reserved per app); make() then reuses it or downloads it once.
        let status = await AssetInventory.status(forModules: [probe])
        guard status == .installed || status == .supported else {
            throw XCTSkip("ja_JP speech model unavailable (status \(status))")
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dualtap-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = "本日の定例会議を始めます。まず先週の課題の進捗を確認します。次に来月のリリース日程について相談します。"
        let aiff = dir.appendingPathComponent("say.aiff")
        try synthesize(script, to: aiff)

        let path = dir.appendingPathComponent("t.transcript.jsonl").path
        let writer = try TranscriptWriter(path: path)
        let lt = try await LiveTranscriber.make(source: .sys, locale: Locale(identifier: "ja_JP"),
                                                writer: writer, onFinal: { _ in })
        lt.recordingStart = Date()
        let duration = try feedAsTap(aiff, into: lt)
        await lt.finish()

        let lines = tailTranscript(path: path, max: 100)
        XCTAssertFalse(lines.isEmpty, "no finalized utterance was written")
        for l in lines {
            XCTAssertEqual(l.source, .sys)
            XCTAssertEqual(l.speaker, "other")
            XCTAssertGreaterThanOrEqual(l.start, 0)
            XCTAssertLessThanOrEqual(l.start, l.end)
            XCTAssertLessThan(l.end, duration + 5)
        }
        XCTAssertEqual(lines.map(\.start), lines.map(\.start).sorted())
        let got = lines.map(\.text).joined()
        let sim = similarity(normalize(got), normalize(script))
        XCTAssertGreaterThan(sim, 0.8, "transcript too far from the script: \(got)")
        #else
        throw XCTSkip("built without the macOS 26 SDK")
        #endif
    }

    // MARK: helpers

    private func synthesize(_ text: String, to url: URL) throws {
        let say = URL(fileURLWithPath: "/usr/bin/say")
        guard FileManager.default.isExecutableFile(atPath: say.path) else { throw XCTSkip("no /usr/bin/say") }
        let p = Process()
        p.executableURL = say
        p.arguments = ["-v", "Kyoko", "-o", url.path, text]
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw XCTSkip("say -v Kyoko failed (voice missing?)") }
    }

    #if compiler(>=6.2)
    // feedAsTap converts the file to the tap format and feeds it in 480-frame (10 ms) copies,
    // the way SysTap's IOProc hands buffers over. Returns the audio duration in seconds.
    @available(macOS 26, *)
    private func feedAsTap(_ url: URL, into lt: LiveTranscriber) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        let all = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                 frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: all)
        let conv = try XCTUnwrap(AVAudioConverter(from: file.processingFormat, to: tapFormat))
        let cap = AVAudioFrameCount(Double(all.frameLength) * tapFormat.sampleRate / file.processingFormat.sampleRate) + 1024
        let tap = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: tapFormat, frameCapacity: cap))
        var done = false
        var err: NSError?
        conv.convert(to: tap, error: &err) { _, st in
            if done { st.pointee = .endOfStream; return nil }
            done = true; st.pointee = .haveData; return all
        }
        XCTAssertNil(err)
        let bpf = Int(tapFormat.streamDescription.pointee.mBytesPerFrame)
        let base = UnsafeMutableAudioBufferListPointer(tap.mutableAudioBufferList)[0].mData!
        var off: AVAudioFrameCount = 0
        while off < tap.frameLength {
            let n = min(480, tap.frameLength - off)
            var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 2, mDataByteSize: UInt32(Int(n) * bpf), mData: base + Int(off) * bpf))
            let c = try XCTUnwrap(copyPCM(format: tapFormat, from: &abl, frames: n))
            lt.feed(c)
            off += n
        }
        return Double(tap.frameLength) / tapFormat.sampleRate
    }
    #endif

    private func normalize(_ s: String) -> [Character] {
        Array(s.filter { !"。、．，,. 　「」".contains($0) })
    }

    // similarity is the longest-common-subsequence length over the longer length.
    private func similarity(_ a: [Character], _ b: [Character]) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var prev = [Int](repeating: 0, count: b.count + 1)
        for x in a {
            var cur = [Int](repeating: 0, count: b.count + 1)
            for (j, y) in b.enumerated() { cur[j + 1] = x == y ? prev[j] + 1 : max(prev[j + 1], cur[j]) }
            prev = cur
        }
        return Double(prev[b.count]) / Double(max(a.count, b.count))
    }
}
