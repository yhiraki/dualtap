import CoreGraphics
import CoreText
import ImageIO
import XCTest
@testable import DualtapCore

final class ScreenTests: XCTestCase {
    private var dir: URL!
    private let t0 = Date(timeIntervalSince1970: 1_796_000_000)
    private let utc = TimeZone(identifier: "UTC")!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("dualtap-screen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    // slide draws a 1280×720 "presentation slide": a title, bullet lines and a bar chart.
    private func slide(_ title: String, _ lines: [String], bars: [Double], noise: Bool = false) -> CGImage {
        let w = 1280, h = 720
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        func text(_ s: String, size: CGFloat, x: CGFloat, y: CGFloat) {
            let font = CTFontCreateWithName("HiraginoSans-W6" as CFString, size, nil)
            let attr = NSAttributedString(string: s, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1),
            ])
            ctx.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(attr), ctx)
        }
        text(title, size: 56, x: 60, y: 610)
        for (i, l) in lines.enumerated() { text("・" + l, size: 36, x: 80, y: 500 - CGFloat(i) * 70) }
        ctx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        for (i, b) in bars.enumerated() { ctx.fill(CGRect(x: 820 + i * 90, y: 80, width: 60, height: Int(b * 300))) }
        // a call timer in the corner ticks between frames: not a new slide
        text(noise ? "00:12:35" : "00:12:34", size: 14, x: 1180, y: 690)
        return ctx.makeImage()!
    }

    private func jpegRoundTrip(_ img: CGImage, quality: Double) throws -> CGImage {
        let p = dir.appendingPathComponent("rt-\(UUID().uuidString).jpg").path
        try writeJPEG(img, to: p, quality: quality)
        let src = try XCTUnwrap(CGImageSourceCreateWithURL(URL(fileURLWithPath: p) as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
    }

    func testDHashSeparatesSlidesButNotNoise() throws {
        let a = slide("来月のリリース計画", ["目標は一月二十日", "予備日は一月二十七日"], bars: [0.3, 0.6, 0.9])
        let timer = slide("来月のリリース計画", ["目標は一月二十日", "予備日は一月二十七日"], bars: [0.3, 0.6, 0.9], noise: true)
        let b = slide("テスト体制", ["担当は自分", "計画は金曜まで"], bars: [0.8, 0.2])
        let (ha, ht, hb) = (try XCTUnwrap(dHash(a)), try XCTUnwrap(dHash(timer)), try XCTUnwrap(dHash(b)))
        XCTAssertEqual(ha.bitCount, 1024)
        XCTAssertLessThanOrEqual(ha.distance(to: ht), 2, "a ticking call timer is not a change")
        XCTAssertGreaterThan(ha.distance(to: hb), 50, "a new slide is far apart")
        XCTAssertLessThanOrEqual(ha.distance(to: try XCTUnwrap(dHash(scaledToFit(a, maxEdge: 900)))), 5, "scale barely matters")
    }

    func testChangeDetectorKeepsSettledChangesOnly() throws {
        let a = try XCTUnwrap(dHash(slide("来月のリリース計画", ["目標は一月二十日"], bars: [0.3])))
        let a2 = try XCTUnwrap(dHash(slide("来月のリリース計画", ["目標は一月二十日"], bars: [0.3], noise: true)))
        let b = try XCTUnwrap(dHash(slide("テスト体制", ["担当は自分", "計画は金曜まで"], bars: [0.8, 0.2])))
        let c = try XCTUnwrap(dHash(slide("監視の設定", ["案は次回まで"], bars: [0.1, 0.5, 0.2, 0.9])))
        var d = ChangeDetector()
        // first screen: kept once it is seen twice
        XCTAssertEqual([a, a2, a, a2].map { d.observe($0) }, [false, true, false, false])
        // next slide: kept on the second frame (≤ one interval late), then quiet
        XCTAssertEqual([b, b, b].map { d.observe($0) }, [false, true, false])
        // content that keeps moving (b → c → b → c …) never settles, so nothing is kept
        XCTAssertEqual([c, a, c, a].map { d.observe($0) }, [false, false, false, false])
        // a brief flash of another screen that goes back to the kept one is ignored
        XCTAssertEqual([c, b, b].map { d.observe($0) }, [false, false, false])
    }

    func testOCRReadsJapaneseSlide() throws {
        let img = slide("来月のリリース計画", ["目標は一月二十日", "決済画面の改修が遅延"], bars: [0.5])
        let text = try recognizeText(img).joined(separator: "\n")
        for word in ["リリース計画", "一月二十日", "決済画面"] {
            XCTAssertTrue(text.contains(word), "OCR missed \(word): \(text)")
        }
        // lines come top to bottom: the title before the bullets
        let rows = text.split(separator: "\n").map(String.init)
        let ti = try XCTUnwrap(rows.firstIndex { $0.contains("リリース計画") })
        let bi = try XCTUnwrap(rows.firstIndex { $0.contains("決済画面") })
        XCTAssertLessThan(ti, bi)
    }

    func testScaleAndJPEG() throws {
        let big = slide("x", [], bars: [])
        let s = scaledToFit(big, maxEdge: 640)
        XCTAssertEqual(s.width, 640)
        XCTAssertEqual(s.height, 360)
        XCTAssertTrue(scaledToFit(s, maxEdge: 1600) === s) // never upscales
        let p = dir.appendingPathComponent("a.jpg").path
        try writeJPEG(s, to: p)
        XCTAssertGreaterThan(try XCTUnwrap(FileManager.default.attributesOfItem(atPath: p)[.size] as? Int), 1000)
    }

    func testPickMeetingWindow() {
        let wins = [
            WindowInfo(bundleID: "com.apple.Terminal", appName: "Terminal", title: "zsh", width: 1600, height: 1000),
            WindowInfo(bundleID: "us.zoom.xos", appName: "zoom.us", title: "Zoom Workplace", width: 900, height: 600),
            WindowInfo(bundleID: "us.zoom.xos", appName: "zoom.us", title: "Zoom Meeting", width: 800, height: 500),
            WindowInfo(bundleID: "us.zoom.xos", appName: "zoom.us", title: "", width: 200, height: 40), // control bar
            WindowInfo(bundleID: "com.google.Chrome", appName: "Google Chrome", title: "メール - Gmail", width: 1700, height: 1000),
        ]
        XCTAssertEqual(pickMeetingWindow(wins), 2)                      // the call window, not the larger home window
        XCTAssertEqual(pickMeetingWindow(wins, prefer: "Terminal"), 0)  // --screen-app wins
        XCTAssertNil(pickMeetingWindow([wins[0], wins[4]]))              // no meeting: shoot nothing
        let meet = WindowInfo(bundleID: "com.google.Chrome", appName: "Google Chrome",
                              title: "Meet - abc-defg-hij", width: 1400, height: 900)
        XCTAssertEqual(pickMeetingWindow([wins[4], meet]), 1)           // browser tab only when it is a call
    }

    func testNamesAndLine() throws {
        XCTAssertEqual(screensDir(forTranscript: "/m/a.transcript.jsonl"), "/m/a.screens")
        XCTAssertEqual(screenFileName(elapsed: 754.9), "00-12-34.jpg")
        XCTAssertEqual(screenFileName(elapsed: 3725), "01-02-05.jpg")
        let l = ScreenLine(start: 12.5, recordingStart: t0, image: "a.screens/00-00-12.jpg", app: "zoom.us",
                           text: "来月の計画\n目標", timeZone: utc)
        XCTAssertEqual(try l.jsonLine(),
                       #"{"app":"zoom.us","at":"2026-11-30T00:53:32Z","end":12.5,"image":"a.screens/00-00-12.jpg","kind":"screen","start":12.5,"text":"来月の計画\n目標"}"#)
        let ev = try XCTUnwrap(decodeTranscriptEvent(Data(try l.jsonLine().utf8)))
        XCTAssertEqual(ev, .screen(l))
        XCTAssertEqual(formatEvent(ev), "[00:12 画面] (画像 a.screens/00-00-12.jpg) 来月の計画 / 目標")
        let long = ScreenLine(start: 0, recordingStart: t0, image: "x.jpg", app: "", text: String(repeating: "あ", count: 400))
        XCTAssertTrue(formatEvent(.screen(long)).hasSuffix("あ…"))
    }

    func testPickEvenly() {
        XCTAssertEqual(pickEvenly([1, 2, 3], max: 8), [1, 2, 3])
        XCTAssertEqual(pickEvenly(Array(1...10), max: 4), [1, 4, 7, 10])
        XCTAssertEqual(pickEvenly(Array(1...10), max: 1), [10])
        XCTAssertEqual(pickEvenly([Int](), max: 3), [])
    }

    func testTranscriptMixesSpeechAndScreenAndSummaryGetsImages() throws {
        let p = dir.appendingPathComponent("m.transcript.jsonl").path
        let shots = screensDir(forTranscript: p)
        try FileManager.default.createDirectory(atPath: shots, withIntermediateDirectories: true)
        let w = try TranscriptWriter(path: p)
        try w.append(TranscriptLine(source: .sys, start: 1, end: 3, recordingStart: t0, text: "資料を共有します", timeZone: utc))
        for i in 0..<12 {
            let name = screenFileName(elapsed: Double(10 + i))
            try writeJPEG(slide("p\(i)", [], bars: []), to: shots + "/" + name)
            try w.append(ScreenLine(start: Double(10 + i), recordingStart: t0, image: "m.screens/" + name, app: "zoom.us", text: "p\(i)"))
        }
        // a screen line whose image is gone must not be sent
        try w.append(ScreenLine(start: 30, recordingStart: t0, image: "m.screens/missing.jpg", app: "zoom.us", text: "x"))

        var prompt = ""
        let u = SummaryUpdater(transcriptPath: p, title: "t")
        XCTAssertEqual(try u.update(ask: { prompt = $0; return "** 要点\n- ok" }), .updated(events: 14))
        let listed = prompt.split(separator: "\n").filter { $0.hasPrefix("- /") }.map { String($0.dropFirst(2)) }
        XCTAssertEqual(listed.count, 8) // capped
        XCTAssertTrue(listed.allSatisfy { $0.hasPrefix(shots + "/") && FileManager.default.fileExists(atPath: $0) })
        XCTAssertEqual(listed.last, shots + "/" + screenFileName(elapsed: 21)) // the latest change is always sent
        XCTAssertTrue(prompt.contains("Read ツールで画像を開き"))
        XCTAssertTrue(prompt.contains("[00:10 画面] (画像 m.screens/00-00-10.jpg) p0"))

        // speech-only updates carry no image section
        try w.append(TranscriptLine(source: .mic, start: 40, end: 41, recordingStart: t0, text: "はい", timeZone: utc))
        XCTAssertEqual(try u.update(ask: { prompt = $0; return "** 要点\n- ok2" }), .updated(events: 1))
        XCTAssertFalse(prompt.contains("# 画面の画像"))
    }
}
