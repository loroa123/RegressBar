import Foundation
import Darwin

enum TestClient: String, CaseIterable, Codable {
    case codex, claude

    var name: String { self == .codex ? "Codex" : "Claude Code" }

    var settings: URL {
        let env = ProcessInfo.processInfo.environment
        let home = env[self == .codex ? "CODEX_HOME" : "CLAUDE_CONFIG_DIR"]
        let base = home.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? NSHomeDirectory() + (self == .codex ? "/.codex" : "/.claude")
        return URL(fileURLWithPath: base, isDirectory: true)
            .appendingPathComponent(self == .codex ? "hooks.json" : "settings.json")
    }
}

/// Settings are edited only on explicit request. Reject malformed files and
/// preserve unrelated commands, matchers, and client preferences.
enum TestHookAction: String { case status, enable, disable }

func configureTestHook(_ action: TestHookAction, for client: TestClient) throws -> Bool {
    typealias Object = [String: Any]
    let file = client.settings
    let fm = FileManager.default
    func contents() throws -> Data? {
        do {
            let attrs = try fm.attributesOfItem(atPath: file.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  (attrs[.size] as? NSNumber)?.intValue ?? Int.max <= 4_194_304 else { throw CocoaError(.fileReadCorruptFile) }
            return try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }
    let original = try contents()
    guard var settings = try JSONSerialization.jsonObject(with: original ?? Data("{}".utf8)) as? Object,
          var hooks = (settings["hooks"] ?? Object()) as? Object,
          var groups = (hooks["PreToolUse"] ?? [Object]()) as? [Object] else { throw CocoaError(.fileReadCorruptFile) }
    let command = "\(quotedRunner) --test-hook \(client.rawValue)"
    let ours: Object = ["type": "command", "command": command, "timeout": 5]
    let group: Object = ["matcher": "^Bash$", "hooks": [ours]]
    let enabled = groups.contains { ($0 as NSDictionary).isEqual(to: group) }
    // A moved app or a hand-edited group needs a manual review. Never create a
    // second wrapper, remove another command or reset the user's custom timeout.
    let existing = groups.flatMap { $0["hooks"] as? [Object] ?? [] }.compactMap { $0["command"] as? String }
    if !enabled && existing.contains(where: { $0.hasSuffix(" --test-hook \(client.rawValue)") && $0.contains("RegressBar") }) {
        throw CocoaError(.fileWriteFileExists)
    }
    if action == .status || (action == .enable) == enabled { return enabled }
    if action == .enable { groups.append(group) }
    else { groups.removeAll { ($0 as NSDictionary).isEqual(to: group) } }
    hooks["PreToolUse"] = groups.isEmpty ? nil : groups
    settings["hooks"] = hooks.isEmpty ? nil : hooks
    var data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    data.append(10)
    try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard try contents() == original, savePrivateData(data, to: file) else { throw CocoaError(.fileWriteUnknown) }
    return action == .enable
}

func testCommandLine(_ args: [String]) -> Int32? {
    switch args.first {
    case "--task-counts":
        guard args.count == 1 else { return 2 }
        let enabled = UserDefaults.standard.bool(forKey: "showTestlockTasks")
        guard case .ready(let active, let done)? = TestTaskReader().readChanges(includeTestlock: enabled) else { return 1 }
        let running = active.filter { $0.state == "running" }.count
        print("running=\(running) queued=\(active.count - running) recent=\(done.count) testlock=\(enabled ? "on" : "off") testlock_active=\(active.filter { $0.testlock != nil }.count) testlock_recent=\(done.filter { $0.testlock != nil }.count)")
        return 0
    case "--test-hook":
        guard args.count == 2, let client = TestClient(rawValue: args[1]) else { return 2 }
        handleTestHook(client)
        return 0
    case "--test-hooks":
        guard args.count == 3, let action = TestHookAction(rawValue: args[1]), let client = TestClient(rawValue: args[2]) else {
            fputs("Usage: RegressBar --test-hooks enable|disable|status codex|claude\n", stderr)
            return 2
        }
        do {
            let enabled = try configureTestHook(action, for: client)
            print(enabled ? "enabled" : "disabled")
            if enabled && action == .enable && client == .codex { fputs("Review this hook in Codex /hooks before use.\n", stderr) }
            return 0
        } catch {
            fputs("RegressBar: unable to read or update hook settings. Check file format and permissions.\n", stderr)
            return 1
        }
    case "--record-script":
        let command = Array(args.dropFirst(2))
        guard args.dropFirst().first == "--", let name = pythonScriptName(command) else {
            fputs("Usage: RegressBar --record-script -- python3 SCRIPT.py [ARG...]\n", stderr)
            return 2
        }
        return runTestTask(command, scriptName: name)
    case "--run-test":
        var command = Array(args.dropFirst())
        var source: TestClient?
        if command.first == "--source" {
            guard command.count >= 4, let client = TestClient(rawValue: command[1]), command[2] == "--" else { return 2 }
            source = client
            command.removeFirst(2)
        }
        if command.first == "--" { command.removeFirst() }
        return runTestTask(command, source: source)
    default: return nil
    }
}

private var quotedRunner: String {
    let path = Bundle.main.executableURL!.resolvingSymlinksInPath().path
    return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// Only classify literal command words. Keep the caller's original quoting, working
/// directory and environment intact when inserting the executable.
func literalInvocation(_ command: String) -> (start: String.Index, words: [String])? {
    guard command.utf8.count <= 32_768,
          command.rangeOfCharacter(from: CharacterSet(charactersIn: "\n\r\0\\$\u{60}|;<>#")) == nil else { return nil }
    let s = command.unicodeScalars
    var start = s.startIndex
    var words: [String] = []
    var positions: [String.Index] = []
    while start < s.endIndex {
        if s[start] == " " || s[start] == "\t" { start = s.index(after: start); continue }
        var word = ""
        var quote: UnicodeScalar?
        positions.append(start)
        while start < s.endIndex {
            let c = s[start]
            if let end = quote {
                if c == end { quote = nil } else { word.unicodeScalars.append(c) }
            } else if c == " " || c == "\t" { break }
            else if c == "'" || c == "\"" { quote = c }
            else if c == "&" {
                guard word.isEmpty, words.count == 2, words.first == "cd", command[start...].hasPrefix("&&") else { return nil }
                start = s.index(start, offsetBy: 2)
                word = "&&"
                break
            } else {
                guard !"(){}!*?[]".unicodeScalars.contains(c) else { return nil }
                word.unicodeScalars.append(c)
            }
            start = s.index(after: start)
        }
        guard quote == nil else { return nil }
        words.append(word)
    }
    var i = 0
    if words.first == "cd" {
        guard words.count >= 4, words[2] == "&&", command[positions[2]...].hasPrefix("&&") else { return nil }
        i = 3
    }
    while i < words.count, words[i].range(of: #"^[a-zA-Z_][a-zA-Z0-9_]*="#, options: .regularExpression) != nil {
        guard let key = words[i].split(separator: "=").first,
              command[positions[i]...].hasPrefix(String(key) + "="),
              !key.hasPrefix("DYLD_"), !key.hasPrefix("REGRESSBAR_"), key != "PATH" else { return nil }
        i += 1
    }
    guard i < words.count else { return nil }
    return (positions[i], Array(words[i...]))
}

/// Extract only a script basename in the interpreter's script position. An
/// argument ending in .py after -c, -m or another program is not a title.
func pythonScriptName(_ words: [String]) -> String? {
    guard let head = words.first,
          (head as NSString).lastPathComponent.range(of: #"^python(?:[23](?:\.[0-9]+)?)?$"#, options: .regularExpression) != nil,
          let path = words.dropFirst().drop(while: { ["-u", "-I", "-B", "-E", "-s", "-O", "-OO", "--"].contains($0) }).first,
          !path.hasPrefix("-") else { return nil }
    let name = (path as NSString).lastPathComponent
    guard name.count <= 90, name.range(of: #"^[\p{L}\p{N}_][\p{L}\p{N}_.-]*\.py$"#, options: .regularExpression) != nil else { return nil }
    return name
}

/// Some installations put scheduler shims ahead of the real test tools. Leave
/// the existing executable alone. Never launch a probe or modify PATH.
private func usesExternalQueue(_ executable: String) -> Bool {
    let path: String
    if executable.contains("/") { path = executable }
    else {
        let search = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let paths = search.split(separator: ":").lazy.map { String($0) + "/" + executable }
        guard let first = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return false }
        path = first
    }
    return path.contains("/testlock/bin/") || URL(fileURLWithPath: path).resolvingSymlinksInPath().path.contains("/testlock/bin/")
}

/// Fixed, non-sensitive labels double as the allowlist for automatic interception.
func recognizedTest(_ words: [String]) -> String? {
    guard let first = words.first, !first.isEmpty else { return nil }
    let exe = (first as NSString).lastPathComponent
    let args = words.dropFirst()
    if args.contains(where: { ["-h", "--help", "--version", "--co", "--collect-only", "--run-test", "--test-hook"].contains($0) ||
        $0.hasPrefix("--watch") }) { return nil }
    if exe == "uv", args.first == "run" {
        let nested = args.dropFirst().drop { ["--no-sync", "--frozen", "--locked", "--offline", "--"].contains($0) }
        guard let tool = nested.first, (tool as NSString).lastPathComponent != "uv" else { return nil }
        return recognizedTest(Array(nested))
    }
    if ["pytest", "py.test"].contains(exe) { return "pytest" }
    if exe.range(of: #"^python(?:[23](?:\.[0-9]+)?)?$"#, options: .regularExpression) != nil {
        let python = args.drop { ["-u", "-I", "-B", "-E", "-s"].contains($0) }
        if python.first == "-m", let module = python.dropFirst().first, ["pytest", "unittest"].contains(module) { return module }
        if let script = python.first, !script.hasPrefix("-") {
            let file = (script as NSString).lastPathComponent
            if file.hasSuffix(".py") && (file.hasPrefix("test_") || file.hasSuffix("_test.py") || ["test.py", "run_tests.py"].contains(file)) {
                return "Python tests"
            }
        }
    }
    if ["go", "cargo", "swift"].contains(exe), args.first == "test" { return exe + " test" }
    if exe == "node", args.first == "--test" { return "node --test" }
    if ["npm", "yarn", "pnpm", "bun"].contains(exe) {
        let script = args.first == "run" ? args.dropFirst().first : args.first
        if let script, script == "test" || script.hasPrefix("test:") && script != "test:watch" { return exe + " test" }
    }
    if exe == "npx" || (["pnpm", "yarn", "npm"].contains(exe) && args.first == "exec") {
        let nested = exe == "npx" ? args : args.dropFirst()
        guard let tool = nested.first, ["vitest", "jest", "playwright"].contains(tool) else { return nil }
        return recognizedTest(Array(nested))
    }
    if exe == "vitest", args.first == "run" { return "vitest" }
    if exe == "jest" { return "jest" }
    if exe == "playwright", args.first == "test" { return "playwright test" }
    return nil
}

private func handleTestHook(_ client: TestClient) {
    guard ProcessInfo.processInfo.environment["REGRESSBAR_TEST_ACTIVE"] != "1" else { return }
    let data = FileHandle.standardInput.readData(ofLength: 1_048_577)
    guard data.count <= 1_048_576,
          let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          event["hook_event_name"] as? String == "PreToolUse", event["tool_name"] as? String == "Bash",
          var input = event["tool_input"] as? [String: Any], let command = input["command"] as? String,
          let (at, words) = literalInvocation(command), recognizedTest(words) != nil,
          !usesExternalQueue(words[0]) else { return }
    input["command"] = command[..<at] + "\(quotedRunner) --run-test --source \(client.rawValue) -- " + command[at...]
    // Codex requires allow together with updatedInput. Claude rechecks the
    // modified input with its normal permission rules if the decision is omitted.
    var output: [String: Any] = ["hookEventName": "PreToolUse", "updatedInput": input]
    if client == .codex { output["permissionDecision"] = "allow" }
    if let encoded = try? JSONSerialization.data(withJSONObject: ["hookSpecificOutput": output]) {
        FileHandle.standardOutput.write(encoded)
    }
}
