// TestWho —— “谁在跑测试”：进程普查 + 启动者归因（regress.py who 的 Swift 版）。
//
// 三步，只读、不需要特权：
//   1. 普查：ps 一次拿全机进程（pid/ppid/运行时间/近期 CPU/完整命令行），用命令行正则识别测试进程
//   2. 归因：沿 ppid 往上找启动者——regress.py、Claude Code 会话（--session-id）、Codex 会话（resume <id>）、终端/IDE；
//      后台脚本脱离终端后父进程变成 launchd，改用路径里的 ~/.claude/jobs/<会话id>/ 归因
//   3. 定位：lsof 取工作目录，得知在哪个 worktree 里跑
// 归因规则有一组确定性自测（--selftest）。

import Foundation

struct PsRow {
    let pid: Int32
    let ppid: Int32
    let etime: String
    let cpu: Double
    let cmd: String
}

struct WhoItem: Identifiable {
    let pid: Int32
    let label: String
    let cwd: String
    let elapsed: String
    let cpu: Double
    var id: Int32 { pid }
}

struct WhoGroup: Identifiable {
    let who: String
    var cpu: Double
    var items: [WhoItem]
    var id: String { who }
}

// MARK: - 纯函数

func matches(_ pattern: String, _ s: String) -> Bool { s.range(of: pattern, options: .regularExpression) != nil }

func capture(_ pattern: String, _ s: String) -> String? {
    guard let re = try? NSRegularExpression(pattern: pattern),
          let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
          m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: s) else { return nil }
    return String(s[r])
}

// 全进程表每轮只匹配两条固定规则。--run-test 的父进程也带着测试命令，但它可能仍在等锁。
private let runnerPattern = try! NSRegularExpression(pattern: #"(\bpytest\b|\bvitest\b|(^|[ /])tsc( |$)|node --test|\bjest\b|playwright test| -m unittest\b|regress\.py|verify-all\.sh)"#)
private let noisePattern = try! NSRegularExpression(pattern: #"(\bgrep\b|/bin/zsh -c|ps -Ao|(^|/)RegressBar\s+--run-test(\s|$))"#)

func findTestProcesses(_ t: [Int32: PsRow], excluding me: Int32 = getpid()) -> [PsRow] {
    t.values.filter { row in
        guard row.pid != me else { return false }
        let range = NSRange(row.cmd.startIndex..., in: row.cmd)
        return runnerPattern.firstMatch(in: row.cmd, range: range) != nil
            && noisePattern.firstMatch(in: row.cmd, range: range) == nil
    }
}

func ancestors(_ t: [Int32: PsRow], of pid: Int32, limit: Int = 12) -> [PsRow] {
    var chain: [PsRow] = []
    var seen = Set<Int32>()
    var cur = pid
    while let row = t[cur], !seen.contains(cur), chain.count < limit {
        seen.insert(cur); chain.append(row); cur = row.ppid
    }
    return chain
}

/// mine：本进程自己的祖先 pid 集合（RegressBar 由 launchd 启动，通常为空，所以所有 Claude 会话都显示为“Claude Code 会话 <id>”）
func launcherOf(_ t: [Int32: PsRow], pid: Int32, mine: Set<Int32> = []) -> String {
    let chain = ancestors(t, of: pid).filter { $0.pid != 1 }      // launchd 只用来判断“孤儿”
    for c in chain where c.cmd.contains("regress.py") { return tr("回归调度器 regress.py", "Regression scheduler regress.py") }
    for c in chain {
        if matches(#"(^|/)claude( |$)|/claude/versions/"#, c.cmd) || c.cmd.contains("ClaudeCode.app") {
            if mine.contains(c.pid) { return tr("当前 Claude Code 会话", "This Claude Code session") }
            let sid = capture(#"--session-id\s+([0-9a-f]{8})"#, c.cmd)
            return tr("Claude Code 会话", "Claude Code session") + (sid.map { " " + $0 } ?? "")
        }
    }
    for c in chain {                                              // 后台脚本已脱离终端，但脚本路径里带会话 id
        if let job = capture(#"\.claude/jobs/([0-9a-f]{8})"#, c.cmd) { return tr("Claude Code 会话 \(job) 的后台脚本", "Background script of Claude Code session \(job)") }
    }
    for c in chain where matches(#"(^|/)codex( |$)|/bin/codex"#, c.cmd) {
        let model = capture(#"model=([\w.\-]+)"#, c.cmd) ?? "?"
        let ses = capture(#"resume\s+([0-9a-f]{8})"#, c.cmd)
        return tr("Codex 会话 model=\(model)", "Codex session model=\(model)") + (ses.map { " session=" + $0 } ?? "")
    }
    // 沙盒或后台终端可能只保留本机运行器这一层祖先。
    for c in chain where c.cmd.contains("RegressBar --run-test --source") {
        if let source = capture(#"(?:^|/)RegressBar --run-test --source (codex|claude) -- "#, c.cmd) {
            return source == "codex" ? "Codex" : "Claude Code"
        }
    }
    for c in chain {
        if c.cmd.contains("iTerm") || c.cmd.contains("Terminal.app") { return tr("终端里手动启动", "Started manually in a terminal") }
        if c.cmd.contains("Code Helper") || c.cmd.contains("Cursor") { return tr("IDE 内置终端", "IDE built-in terminal") }
    }
    let orphan = chain.last.map { $0.ppid == 1 } ?? false
    return tr("未识别", "Unknown") + (orphan ? tr("（孤儿进程：启动它的 shell 已退出）", " (orphan: the shell that started it has exited)") : "")
}

// MARK: - 采集

func readProcessTable() -> [Int32: PsRow] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/ps")
    p.arguments = ["-Ao", "pid=,ppid=,etime=,pcpu=,command="]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return [:] }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    var t: [Int32: PsRow] = [:]
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
        let f = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
        guard f.count == 5, let pid = Int32(f[0]), let ppid = Int32(f[1]), let cpu = Double(f[3]) else { continue }
        t[pid] = PsRow(pid: pid, ppid: ppid, etime: String(f[2]), cpu: cpu, cmd: f[4].trimmingCharacters(in: .whitespaces))
    }
    return t
}

func processCwds(_ pids: [Int32]) -> [Int32: String] {
    guard !pids.isEmpty else { return [:] }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
    p.arguments = ["-a", "-d", "cwd", "-Fpn", "-p", pids.map(String.init).joined(separator: ",")]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return [:] }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    var out: [Int32: String] = [:]
    var cur: Int32? = nil
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
        if line.hasPrefix("p") { cur = Int32(line.dropFirst()) }
        else if line.hasPrefix("n"), let c = cur { out[c] = String(line.dropFirst()) }
    }
    return out
}

/// 把工作目录里的家目录换成 ~
func shortPath(_ p: String) -> String {
    let home = NSHomeDirectory()
    return p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p
}

func collectWho(_ table: [Int32: PsRow], maxGroups: Int = 4, perGroup: Int = 3) -> (groups: [WhoGroup], total: Int) {
    let hits = findTestProcesses(table)
    let cwds = processCwds(hits.map { $0.pid })
    var groups: [String: WhoGroup] = [:]
    for h in hits {
        let who = launcherOf(table, pid: h.pid)
        let item = WhoItem(pid: h.pid, label: String(classify(h.cmd).0.prefix(40)), cwd: shortPath(cwds[h.pid] ?? "?"),
                           elapsed: h.etime, cpu: h.cpu)
        var g = groups[who] ?? WhoGroup(who: who, cpu: 0, items: [])
        g.cpu += h.cpu; g.items.append(item)
        groups[who] = g
    }
    let sorted = groups.values.sorted { $0.cpu > $1.cpu }.prefix(maxGroups).map { g -> WhoGroup in
        var g = g; g.items = Array(g.items.sorted { $0.cpu > $1.cpu }.prefix(perGroup)); return g
    }
    return (Array(sorted), hits.count)
}

// MARK: - 自测

func runWhoSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ cond: Bool) { if !cond { print("FAIL  \(name)"); ok = false } else { print("ok    \(name)") } }
    func table(_ rows: (Int32, Int32, String)...) -> [Int32: PsRow] {
        Dictionary(uniqueKeysWithValues: rows.map { ($0.0, PsRow(pid: $0.0, ppid: $0.1, etime: "00:10", cpu: 50, cmd: $0.2)) })
    }

    let t1 = table((1, 0, "/sbin/launchd"), (10, 1, "python -m pytest tests/core -q"), (11, 1, "node /x/node_modules/.bin/vitest run"),
                   (12, 1, "grep pytest"), (13, 1, "/usr/bin/safe-editor"))
    check("普查：识别 pytest/vitest，排除 grep 与无关进程", Set(findTestProcesses(t1, excluding: -1).map { $0.pid }) == [10, 11])
    let submitted = table((10, 1, "/Applications/RegressBar.app/Contents/MacOS/RegressBar --run-test -- pytest -q"),
                          (11, 10, "python -m pytest -q"), (12, 1, "RegressBar --run-test -- vitest run"),
                          (13, 1, "python -m pytesting"), (14, 1, "node --test demo.js"))
    check("普查：只统计实际测试，不把运行器和排队的命令算作测试进程",
          Set(findTestProcesses(submitted, excluding: -1).map { $0.pid }) == [11, 14])
    let hooked = table((100, 1, "/Applications/RegressBar.app/Contents/MacOS/RegressBar --run-test --source codex -- pytest -q"),
                       (101, 100, "python -m pytest -q"),
                       (102, 1, "RegressBar --run-test --source claude -- python -m unittest"),
                       (103, 102, "python -m unittest"))
    check("自动接入时沿父进程识别测试来源", launcherOf(hooked, pid: 101) == "Codex" && launcherOf(hooked, pid: 103) == "Claude Code")
    check("自动接入时排除等待中的运行器", Set(findTestProcesses(hooked, excluding: -1).map { $0.pid }) == [101, 103])

    let t2 = table((1, 0, "/sbin/launchd"),
                   (20, 1, "python regress.py run"), (21, 20, "python -m pytest tests"),
                   (30, 1, "~/.local/share/claude/versions/2.1.319 --session-id deadbeef-0000-4000-8000-000000000000"),
                   (31, 30, "bash cmp.sh"), (32, 31, "python -m pytest -q"),
                   (40, 1, "/x/claude/versions/2.1.319 --session-id 11111111-2222"), (42, 40, "python -m pytest tests/x"),
                   (50, 1, "python -m pytest -q"),
                   (70, 1, "bash ~/.claude/jobs/deadbeef/tmp/test.sh ~/work/proj/wt-a"), (71, 70, "python -m pytest -q"),
                   (60, 1, "node /opt/homebrew/bin/codex -c model=demo-model.1 exec resume cafebabe-0000"), (61, 60, "pytest tests"))
    check("归因：回归调度器", launcherOf(t2, pid: 21) == "回归调度器 regress.py")
    check("归因：Claude Code 会话带 id", launcherOf(t2, pid: 32) == "Claude Code 会话 deadbeef")
    check("归因：当前会话", launcherOf(t2, pid: 42, mine: [40]) == "当前 Claude Code 会话")
    check("归因：孤儿进程", launcherOf(t2, pid: 50).contains("孤儿"))
    check("归因：脱离终端的后台脚本按路径里的会话 id", launcherOf(t2, pid: 71) == "Claude Code 会话 deadbeef 的后台脚本")
    check("归因：Codex 会话 model 与 session", launcherOf(t2, pid: 61) == "Codex 会话 model=demo-model.1 session=cafebabe")
    check("归因：祖先链遇环不死循环", ancestors(table((5, 6, "a"), (6, 5, "b")), of: 5).count == 2)

    check("路径缩短：家目录换成 ~", shortPath(NSHomeDirectory() + "/work/proj") == "~/work/proj")
    return ok
}
