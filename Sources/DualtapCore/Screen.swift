// Screen.swift — meeting-screen capture support (`record --live --screen`): which window to
// shoot, a difference hash (dHash) to keep only frames where the screen changed, on-device
// OCR with Vision, and the `kind: screen` transcript line. Capturing itself (ScreenCaptureKit)
// lives in the executable; everything here works on CGImages and is testable.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

// MARK: transcript line

// ScreenLine records one kept (changed) screen frame.
// - image: path of the JPEG relative to the transcript's directory.
// - text: OCR of the frame (may be empty).
public struct ScreenLine: Codable, Equatable, Sendable {
    public var kind: String
    public var start: Double
    public var end: Double
    public var at: String
    public var image: String
    public var app: String
    public var text: String

    public init(start: Double, recordingStart: Date, image: String, app: String, text: String,
                timeZone: TimeZone = .current) {
        kind = "screen"
        self.start = (start * 1000).rounded() / 1000
        end = self.start
        let f = ISO8601DateFormatter()
        f.timeZone = timeZone
        f.formatOptions = [.withInternetDateTime]
        at = f.string(from: recordingStart.addingTimeInterval(start))
        self.image = image
        self.app = app
        self.text = text
    }

    public func jsonLine() throws -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try enc.encode(self), as: UTF8.self)
    }
}

extension TranscriptWriter {
    public func append(_ line: ScreenLine) throws { try appendRaw(line.jsonLine()) }
}

// screensDir is where frames of one recording go: "<name>.screens" next to the transcript,
// so several meetings can share a folder.
public func screensDir(forTranscript transcript: String) -> String {
    let suffix = ".transcript.jsonl"
    let base = transcript.hasSuffix(suffix) ? String(transcript.dropLast(suffix.count))
                                            : (transcript as NSString).deletingPathExtension
    return base + ".screens"
}

// screenFileName names a frame by elapsed time, e.g. 754.2s → "00-12-34.jpg".
public func screenFileName(elapsed: Double) -> String {
    let s = Int(max(0, elapsed))
    return String(format: "%02d-%02d-%02d.jpg", s / 3600, s / 60 % 60, s % 60)
}

// MARK: choosing the window

public struct WindowInfo: Equatable, Sendable {
    public var bundleID: String
    public var appName: String
    public var title: String
    public var width: Double
    public var height: Double
    public init(bundleID: String, appName: String, title: String, width: Double, height: Double) {
        self.bundleID = bundleID; self.appName = appName; self.title = title
        self.width = width; self.height = height
    }
}

let meetingAppBundles: Set<String> = [
    "us.zoom.xos", "com.microsoft.teams2", "com.microsoft.teams",
    "Cisco-Systems.Spark", "com.webex.meetingmanager", "com.cisco.webexmeetingsapp",
]
let browserBundles: Set<String> = [
    "com.google.Chrome", "com.apple.Safari", "company.thebrowser.Browser",
    "com.microsoft.edgemac", "org.mozilla.firefox", "com.brave.Browser",
]
// Browser tabs count as a meeting only when the title says so.
let meetingTitleWords = ["Meet", "Zoom", "Teams", "Webex", "ミーティング", "会議"]
let callTitleWords = ["Meeting", "ミーティング", "会議", "通話", "Call", "Meet - "]

// pickMeetingWindow returns the index of the window to shoot.
// - prefer (from --screen-app): match app name, bundle id or title (case-insensitive substring).
// - otherwise: a known meeting app, or a browser whose title names a meeting service.
// Among matches, the one whose title looks like a call wins, then the largest. Tiny windows
// (toolbars, floating controls) are ignored.
public func pickMeetingWindow(_ windows: [WindowInfo], prefer: String? = nil) -> Int? {
    // A window in a call: "Zoom Meeting", "会議 | Microsoft Teams", "Meet - abc-defg-hij".
    func isCallTitle(_ t: String) -> Bool { callTitleWords.contains { t.localizedCaseInsensitiveContains($0) } }
    func namesService(_ t: String) -> Bool { meetingTitleWords.contains { t.localizedCaseInsensitiveContains($0) } }
    let candidates = windows.indices.filter { i in
        let w = windows[i]
        guard w.width >= 320, w.height >= 240 else { return false }
        if let p = prefer, !p.isEmpty {
            return w.appName.localizedCaseInsensitiveContains(p) || w.bundleID.localizedCaseInsensitiveContains(p)
                || w.title.localizedCaseInsensitiveContains(p)
        }
        if meetingAppBundles.contains(w.bundleID) { return true }
        return browserBundles.contains(w.bundleID) && namesService(w.title)
    }
    return candidates.max { a, b in
        let (wa, wb) = (windows[a], windows[b])
        let (ca, cb) = (isCallTitle(wa.title), isCallTitle(wb.title))
        if ca != cb { return !ca }
        return wa.width * wa.height < wb.width * wb.height
    }
}

// MARK: change detection

// DiffHash is a difference hash (dHash): the image shrunk to (side+1)×side gray pixels, one
// bit per pixel that is brighter than its right neighbour. It ignores scale, compression and
// small noise (a cursor, a clock) but changes when the slide or shared document changes.
// The usual 9×8 (64-bit) hash is too coarse for slides that share a white template and differ
// only in their text, so the default grid is 32×32 (1024 bits).
public struct DiffHash: Equatable, Sendable {
    public let words: [UInt64]
    public var bitCount: Int { words.count * 64 }

    public func distance(to o: DiffHash) -> Int {
        guard words.count == o.words.count else { return bitCount }
        return zip(words, o.words).reduce(0) { $0 + ($1.0 ^ $1.1).nonzeroBitCount }
    }
}

public func dHash(_ image: CGImage, side: Int = 32) -> DiffHash? {
    let w = side + 1, h = side
    var px = [UInt8](repeating: 0, count: w * h)
    let ok = px.withUnsafeMutableBytes { buf -> Bool in
        guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    guard ok else { return nil }
    var words = [UInt64](repeating: 0, count: (side * side + 63) / 64)
    var bit = 0
    for y in 0..<h {
        for x in 0..<side {
            // a small dead band keeps flat areas (equal neighbours ± JPEG noise) at 0
            if Int(px[y * w + x]) > Int(px[y * w + x + 1]) + 2 { words[bit / 64] |= 1 << UInt64(bit % 64) }
            bit += 1
        }
    }
    return DiffHash(words: words)
}

// ChangeDetector decides which frames to keep. A frame is kept when it differs from the
// last kept frame by more than `change` of the bits AND the next frame is nearly the same
// (within `settle`): the screen changed and then stayed put, as a new slide or page does.
// Moving content (a speaker's video, scrolling, animations) never settles, so it is not
// kept over and over. Edits smaller than `change` (a few characters) are not detected.
public struct ChangeDetector: Sendable {
    public var change: Double
    public var settle: Double
    private var kept: DiffHash?
    private var pending: DiffHash?

    public init(change: Double = 0.005, settle: Double = 0.02) {
        self.change = change
        self.settle = settle
    }

    // observe returns true when this frame should be kept.
    public mutating func observe(_ h: DiffHash) -> Bool {
        let n = Double(h.bitCount)
        if let k = kept, Double(k.distance(to: h)) <= change * n {
            pending = nil // back to (or still on) the kept screen
            return false
        }
        if let p = pending, Double(p.distance(to: h)) <= settle * n {
            kept = h
            pending = nil
            return true
        }
        pending = h
        return false
    }
}

// MARK: image output and OCR

// scaledToFit returns the image scaled down so its long edge is at most `maxEdge` px
// (Claude's vision input is downscaled past ~1568 px anyway).
public func scaledToFit(_ image: CGImage, maxEdge: Int) -> CGImage {
    let long = max(image.width, image.height)
    guard long > maxEdge else { return image }
    let s = Double(maxEdge) / Double(long)
    let w = Int(Double(image.width) * s), h = Int(Double(image.height) * s)
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return ctx.makeImage() ?? image
}

public func writeJPEG(_ image: CGImage, to path: String, quality: Double = 0.7) throws {
    let url = URL(fileURLWithPath: path) as CFURL
    guard let dest = CGImageDestinationCreateWithURL(url, UTType.jpeg.identifier as CFString, 1, nil) else {
        throw SummaryError("cannot create \(path)")
    }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { throw SummaryError("cannot write \(path)") }
}

// recognizeText runs Vision's accurate text recognition (Japanese first, then English) and
// returns the lines top to bottom. Runs on the calling thread; takes ~1–2 s per frame.
public func recognizeText(_ image: CGImage, languages: [String] = ["ja-JP", "en-US"]) throws -> [String] {
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.recognitionLanguages = languages
    req.usesLanguageCorrection = true
    try VNImageRequestHandler(cgImage: image, options: [:]).perform([req])
    let obs = (req.results ?? []).sorted { a, b in
        // Vision's origin is bottom-left: higher y = nearer the top.
        abs(a.boundingBox.midY - b.boundingBox.midY) > 0.01 ? a.boundingBox.midY > b.boundingBox.midY
                                                            : a.boundingBox.minX < b.boundingBox.minX
    }
    return obs.compactMap { $0.topCandidates(1).first?.string }
}

// MARK: summarizer support

// pickEvenly keeps at most `max` items spread over the list, always including the last one,
// so a long run of slide changes is still sampled from beginning to end.
public func pickEvenly<T>(_ items: [T], max: Int) -> [T] {
    guard max > 0 else { return [] }
    guard items.count > max else { return items }
    if max == 1 { return [items[items.count - 1]] }
    let step = Double(items.count - 1) / Double(max - 1)
    return (0..<max).map { items[Int((Double($0) * step).rounded())] }
}
