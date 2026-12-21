// Menubar.swift — menu bar indicator reading state.json and the .level files.
// 🔴 recording with live audio / ⚠️ recording but no audio / ⚪︎ idle
import AppKit
import DualtapCore
import Foundation

final class MenubarController: NSObject {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

    override init() {
        super.init()
        item.menu = NSMenu()
        update()
        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in self.update() }
    }

    private func trunc(_ s: String) -> String {
        s.count > 16 ? String(s.prefix(16)) + "…" : s
    }

    private func hhmm(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f.string(from: d)
    }

    func update() {
        guard let menu = item.menu else { return }
        menu.removeAllItems()
        if let rec = loadState() {
            if levelsFresh(rec.dir) {
                item.button?.title = "🔴 " + trunc(rec.title)
                menu.addItem(NSMenuItem(title: "🔴 recording: " + rec.title, action: nil, keyEquivalent: ""))
            } else {
                item.button?.title = "⚠️ rec?"
                menu.addItem(NSMenuItem(title: "⚠️ recording but no audio: " + rec.title, action: nil, keyEquivalent: ""))
            }
            if let stop = rec.stopAt {
                menu.addItem(NSMenuItem(title: "stop at " + hhmm(stop), action: nil, keyEquivalent: ""))
            }
        } else {
            item.button?.title = "⚪︎"
            menu.addItem(NSMenuItem(title: "idle (not recording)", action: nil, keyEquivalent: ""))
        }
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }
}

func cmdMenubar() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory) // no Dock icon
    let controller = MenubarController()
    _ = controller
    app.run()
}
