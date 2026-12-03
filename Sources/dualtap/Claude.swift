// Claude.swift — `dualtap claude`: start an interactive Claude Code that receives the live
// transcript. A UserPromptSubmit hook (`dualtap claude-hook`, added through --settings so the
// user's own settings are untouched) adds the lines finalized since the previous message to
// every message the user sends. See DualtapCore/ClaudeBridge.swift.
import DualtapCore
import Foundation

// selfPath is this executable's absolute path, for the hook command line.
private func selfPath() -> String {
    if let p = Bundle.main.executablePath { return (p as NSString).resolvingSymlinksInPath }
    let a = CommandLine.arguments[0]
    return a.hasPrefix("/") ? a : FileManager.default.currentDirectoryPath + "/" + a
}

private func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

// claudeArguments is the argv (without the executable) used to start Claude Code.
func claudeArguments(dualtap: String, transcript: String?, extra: [String]) throws -> [String] {
    var hookCmd = shq(dualtap) + " claude-hook"
    if let t = transcript { hookCmd += " --transcript " + shq(t) }
    let settings: [String: Any] = ["hooks": ["UserPromptSubmit": [["hooks": [["type": "command", "command": hookCmd, "timeout": 10]]]]]]
    let json = String(decoding: try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    var args = ["--settings", json, "--append-system-prompt", bridgeSystemPrompt]
    let known = transcript ?? loadState()?.transcript
    if let t = known { args += ["--add-dir", (t as NSString).deletingLastPathComponent] }
    return args + extra
}

func cmdClaude(_ argv: [String]) {
    var transcript: String?
    var claude = "claude"
    var dryRun = false
    var extra: [String] = []
    var i = 0
    while i < argv.count {
        let a = argv[i]
        switch a {
        case "--":
            extra = Array(argv[(i + 1)...]); i = argv.count; continue
        case "--claude":
            i += 1; guard i < argv.count else { logErr("missing value for --claude"); exit(2) }
            claude = argv[i]
        case "--dry-run": dryRun = true
        default:
            if a.hasPrefix("-") { logErr("unknown option: \(a) (pass Claude Code options after --)"); exit(2) }
            transcript = (a as NSString).expandingTildeInPath
        }
        i += 1
    }
    let args: [String]
    do { args = try claudeArguments(dualtap: selfPath(), transcript: transcript, extra: extra) }
    catch { logErr("cannot build claude arguments: \(error)"); exit(1) }
    if dryRun { // the exact argv as a JSON array
        let d = try? JSONSerialization.data(withJSONObject: [claude] + args, options: [.withoutEscapingSlashes])
        print(String(decoding: d ?? Data(), as: UTF8.self))
        return
    }
    if transcript == nil && loadState()?.transcript == nil {
        logErr("no `record --live` is running yet; the transcript will be picked up once it starts")
    }
    // Replace this process so Claude Code owns the terminal.
    let cargs = ([claude] + args).map { strdup($0) } + [nil]
    execvp(claude, cargs)
    logErr("cannot start \(claude): \(String(cString: strerror(errno)))")
    exit(1)
}

// cmdClaudeHook is the UserPromptSubmit hook. It must never block the user's prompt:
// on any problem it prints nothing and exits 0.
func cmdClaudeHook(_ argv: [String]) {
    var transcript: String?
    if let i = argv.firstIndex(of: "--transcript"), i + 1 < argv.count { transcript = argv[i + 1] }
    let input = FileHandle.standardInput.readDataToEndOfFile()
    struct HookInput: Decodable { let session_id: String? }
    let session = (try? JSONDecoder().decode(HookInput.self, from: input))?.session_id ?? "default"
    let hook = BridgeHook(store: BridgeStore(dir: Paths.stateDir + "/claude"))
    guard let ctx = try? hook.context(session: session, transcript: transcript ?? loadState()?.transcript),
          let out = try? hookOutput(ctx) else { return }
    print(out)
}
