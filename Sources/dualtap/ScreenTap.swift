// ScreenTap — `record --live --screen`: shoot the meeting window (or the whole display) every
// few seconds with ScreenCaptureKit, keep only frames whose dHash changed, save them as JPEG
// under <name>.screens/, OCR them on-device and append `kind: screen` lines to the transcript.
// Needs the Screen Recording permission for the terminal; failures never stop the recording.
import CoreGraphics
import DualtapCore
import Foundation
import ScreenCaptureKit

final class ScreenTap: @unchecked Sendable {
    private let transcriptDir: String
    private let dir: String
    private let writer: TranscriptWriter
    private let recordingStart: Date
    private let every: TimeInterval
    private let prefer: String?
    private let fullScreen: Bool

    private let lock = NSLock()
    private var detector = ChangeDetector()
    private var busy = false
    private var stopped = false
    private var lastTarget = ""
    private var warnedNoWindow = false
    private var warnedError = false
    private(set) var kept = 0

    private var timer: DispatchSourceTimer?
    private let ocrQueue = DispatchQueue(label: "dualtap.screen.ocr")

    init(transcriptPath: String, writer: TranscriptWriter, recordingStart: Date,
         every: TimeInterval, prefer: String?, fullScreen: Bool) {
        transcriptDir = (transcriptPath as NSString).deletingLastPathComponent
        dir = screensDir(forTranscript: transcriptPath)
        self.writer = writer
        self.recordingStart = recordingStart
        self.every = every
        self.prefer = prefer
        self.fullScreen = fullScreen
    }

    func start() throws {
        // A CLI process has no window-server connection until something asks for one;
        // SCContentFilter(desktopIndependentWindow:) asserts (CGS_REQUIRE_INIT) without it.
        _ = CGMainDisplayID()
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "dualtap.screen.tick"))
        t.schedule(deadline: .now(), repeating: every)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
        logErr("screen: every \(Int(every))s → \(dir) (\(fullScreen ? "whole display" : prefer.map { "window of \($0)" } ?? "meeting app window"))")
    }

    // stop ends capturing and waits for OCR of frames already kept.
    func stop() {
        lock.withLock { stopped = true }
        timer?.cancel()
        let deadline = Date().addingTimeInterval(15)
        while lock.withLock({ busy }) && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        ocrQueue.sync {}
        logErr("screen: kept \(kept) changed frame(s)")
    }

    private func tick() {
        let go: Bool = lock.withLock {
            if stopped || busy { return false }
            busy = true
            return true
        }
        guard go else { return }
        Task {
            defer { self.lock.withLock { self.busy = false } }
            await self.captureOnce()
        }
    }

    private func captureOnce() async {
        do {
            guard let (filter, label) = try await target() else { return }
            let config = SCStreamConfiguration()
            let scale = Double(filter.pointPixelScale)
            config.width = max(1, Int(filter.contentRect.width * scale))
            config.height = max(1, Int(filter.contentRect.height * scale))
            config.showsCursor = false
            let shotAt = Date()
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            guard let h = dHash(image), lock.withLock({ detector.observe(h) }) else { return }
            keep(image, at: shotAt.timeIntervalSince(recordingStart), app: label)
        } catch {
            let first: Bool = lock.withLock { defer { warnedError = true }; return !warnedError }
            if first {
                logErr("screen: capture failed: \(error) — allow Screen Recording for this terminal in System Settings › Privacy & Security; audio recording continues")
            }
        }
    }

    // target picks what to shoot this tick: the main display, or the meeting window.
    private func target() async throws -> (SCContentFilter, String)? {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        if fullScreen {
            guard let d = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else { return nil }
            note(target: "display")
            return (SCContentFilter(display: d, excludingWindows: []), "display")
        }
        let wins = content.windows.filter { $0.windowLayer == 0 && $0.owningApplication != nil }
        let infos = wins.map { w in
            WindowInfo(bundleID: w.owningApplication?.bundleIdentifier ?? "",
                       appName: w.owningApplication?.applicationName ?? "",
                       title: w.title ?? "", width: w.frame.width, height: w.frame.height)
        }
        guard let i = pickMeetingWindow(infos, prefer: prefer) else {
            let first: Bool = lock.withLock { defer { warnedNoWindow = true }; return !warnedNoWindow }
            if first { logErr("screen: no meeting window found yet (use --screen-app NAME or --screen-full); retrying") }
            note(target: "")
            return nil
        }
        let app = infos[i].appName.isEmpty ? infos[i].bundleID : infos[i].appName
        note(target: "\(app) — \(infos[i].title)")
        return (SCContentFilter(desktopIndependentWindow: wins[i]), app)
    }

    private func note(target: String) {
        let changed: Bool = lock.withLock {
            defer { lastTarget = target }
            return lastTarget != target
        }
        if changed && !target.isEmpty { logErr("screen: shooting \(target)") }
    }

    private func keep(_ image: CGImage, at elapsed: Double, app: String) {
        let name = screenFileName(elapsed: elapsed)
        let path = (dir as NSString).appendingPathComponent(name)
        let small = scaledToFit(image, maxEdge: 1600)
        do { try writeJPEG(small, to: path) } catch {
            logErr("screen: \(error)"); return
        }
        lock.withLock { kept += 1 }
        let rel = path.hasPrefix(transcriptDir + "/") ? String(path.dropFirst(transcriptDir.count + 1)) : path
        let start = recordingStart
        ocrQueue.async { [writer] in
            let text = ((try? recognizeText(small)) ?? []).joined(separator: "\n")
            do { try writer.append(ScreenLine(start: elapsed, recordingStart: start, image: rel, app: app, text: text)) }
            catch { logErr("screen: write failed: \(error)") }
        }
    }
}
