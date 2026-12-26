import Foundation
import Darwin
import CryptoKit

struct TestTask: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var command: [String]
    var cwd: String
    var pid: Int32
    var state: String
    var submitted: Double
    var started: Double?
    var ended: Double?
    var exitCode: Int32?
    var failures: [String]
    var counts: String?
    var expected: Double?
    var source: TestClient?
    var identity: String?
    var progress: TestProgress?
    var testlock: TestlockDisplay?
    var isScript: Bool?
    var temporary: Bool { source != nil || isScript == true }

    /// 防止运行器异常退出后，复用同一 PID 的新进程让旧任务重新变成“运行中”。
    var ownerAlive: Bool { taskOwnerAlive(pid, submitted) }
}

func taskOwnerAlive(_ pid: Int32, _ submitted: Double) -> Bool {
    guard pid > 0 else { return false }
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return pidAlive(pid) }
    return Double(info.pbi_start_tvsec) <= submitted
}

enum TestTasksState {
    static let recentLimit = 4
    case loading, failed, ready([TestTask], [TestTask])
}

func taskDirectory() -> URL {
    let override = ProcessInfo.processInfo.environment["REGRESSBAR_TASK_DIR"] ?? ""
    let path = override.hasPrefix("/") ? override : NSString(string: "~/.local/state/regressbar/tasks").expandingTildeInPath
    return URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
}

/// 沙盒内的命令也可以使用本用户的临时目录。统一锁与实时文件，不依赖各终端的 TMPDIR。
func taskRuntimeDirectory() -> URL {
    if ProcessInfo.processInfo.environment["REGRESSBAR_TASK_DIR"]?.hasPrefix("/") == true { return taskDirectory() }
    var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
    let size = confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count)
    let base = size > 0 && size <= buf.count ? URL(fileURLWithPath: String(cString: buf)) : FileManager.default.temporaryDirectory
    return base.appendingPathComponent("io.github.loroa123.regressbar/tasks", isDirectory: true)
}

/// 以 0600 写完，再原子替换。中途退出不会短暂暴露参数或发布半条记录。
func savePrivateData(_ data: Data, to file: URL) -> Bool {
    let temp = file.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString + ".tmp")
    let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, mode_t(0o600))
    guard fd >= 0 else { return false }
    let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
        try output.write(contentsOf: data)
        try output.close()
        if rename(temp.path, file.path) == 0 { return true }
    } catch { /* 清理未发布的临时文件 */ }
    unlink(temp.path)
    return false
}

func saveTestRecord<T: Encodable>(_ record: T, to file: URL) -> Bool {
    guard let data = try? JSONEncoder().encode(record) else { return false }
    return savePrivateData(data, to: file)
}

func loadTestTasks(directory: URL = taskDirectory()) -> [TestTask]? {
    let fm = FileManager.default
    if !fm.fileExists(atPath: directory.path) { return [] }
    guard let paths = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return nil }
    return paths.filter { $0.pathExtension == "json" }.compactMap { url in
        guard let data = try? Data(contentsOf: url), var task = try? JSONDecoder().decode(TestTask.self, from: data) else { return nil }
        if task.temporary && url.lastPathComponent != task.id + ".json" { return nil }
        if (task.state == "running" || task.state == "queued") && !task.ownerAlive { task.state = "interrupted" }
        return task
    }.sorted { $0.submitted < $1.submitted }
}

/// 每次保存都是原子替换，目录修改时间随之改变。进程异常退出时可能没有写入，仍须检查活动 PID。
final class TestTaskReader {
    private let directories: [URL]
    private var modified: [Date?]?
    private var previousActive: [TestTask] = []
    private var local: TestTasksState = .loading
    private let external: TestlockReader
    private var previous = TestlockSnapshot()

    init(directory: URL? = nil, testlock: URL? = nil) {
        if let directory { directories = [directory] }
        else { directories = Array(Set([taskDirectory(), taskRuntimeDirectory()])) }
        external = TestlockReader(root: testlock)
    }

    /// 由面板的单个后台读取任务调用。nil 表示保持原有内容。
    func readChanges(includeTestlock: Bool = false) -> TestTasksState? {
        let change = readLocalChanges()
        if let change { local = change }
        let other = includeTestlock ? external.snapshot() : TestlockSnapshot()
        guard change != nil || previous != other else { return nil }
        previous = other
        guard !other.active.isEmpty || !other.done.isEmpty else { return local }
        var active = other.active, done = other.done
        if case .ready(let running, let finished) = local { active += running; done += finished }
        active.sort { $0.state == $1.state ? $0.submitted < $1.submitted : $0.state == "running" }
        done.sort { ($0.ended ?? $0.submitted) > ($1.ended ?? $1.submitted) }
        return .ready(active, Array(done.prefix(TestTasksState.recentLimit)))
    }

    private func readLocalChanges() -> TestTasksState? {
        let stamp = directories.map { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date }
        if stamp == modified, previousActive.allSatisfy(\.ownerAlive) { return nil }
        var tasks: [TestTask] = []
        for directory in directories {
            guard let batch = loadTestTasks(directory: directory) else { modified = nil; return .failed }
            tasks += batch
        }
        tasks.sort { $0.submitted < $1.submitted }
        let active = tasks.filter { $0.state == "running" || $0.state == "queued" }
        let ended = tasks.filter { $0.state != "running" && $0.state != "queued" }
            .sorted { ($0.ended ?? $0.submitted) > ($1.ended ?? $1.submitted) }.prefix(TestTasksState.recentLimit)
        modified = stamp
        previousActive = active
        return .ready(active, Array(ended))
    }
}

func taskSummary(_ text: String) -> (String?, [String]) {
    let plain = text.contains("\u{1B}") ? text.replacingOccurrences(of: "\u{1B}\\[[0-9;:]*[mK]", with: "", options: .regularExpression) : text
    let lines = plain.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
    let summary = lines.reversed().first { line in
        let s = line.lowercased()
        if s.hasPrefix("failed (") || (s.hasPrefix("ran ") && s.contains(" test") && s.contains(" in ")) { return true }
        return (s.contains(" passed") || s.contains(" failed") || s.contains(" skipped") || s.contains(" error"))
            && (s.contains(" in ") || s.hasPrefix("tests"))
    }
    let failures = lines.lazy.filter { line in
        (line.hasPrefix("FAILED ") && !line.hasPrefix("FAILED (")) || line.hasPrefix("FAIL ") || line.hasPrefix("FAIL: ")
            || line.hasPrefix("ERROR ") || line.hasPrefix("ERROR: ")
    }.prefix(3).map { String($0.prefix(250)) }
    return (summary.map { String($0.prefix(250)) }, Array(failures))
}

/// 只在启动子进程之前降级，确保命令最多执行一次。嵌套入口继承外层队列。
private func runDirectly(_ command: [String]) -> Int32 {
    let argv = (["/usr/bin/env"] + command).map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    _ = argv.withUnsafeBufferPointer { execv("/usr/bin/env", $0.baseAddress!) }
    return 127
}

/// Foreground CLI process owns the lock and child; the GUI may quit independently.
func runTestTask(_ command: [String], source: TestClient? = nil, scriptName: String? = nil) -> Int32 {
    guard !command.isEmpty else { fputs("Usage: RegressBar --run-test -- COMMAND [ARG...]\n", stderr); return 2 }
    if ProcessInfo.processInfo.environment["REGRESSBAR_TEST_ACTIVE"] == "1" { return runDirectly(command) }
    let fm = FileManager.default, runtime = taskRuntimeDirectory()
    let isTest = scriptName == nil
    let temporary = source != nil || !isTest
    let dir = temporary ? runtime : taskDirectory()
    func unavailable() -> Int32 {
        if temporary { return runDirectly(command) }
        fputs("RegressBar: unable to access test queue\n", stderr)
        return 1
    }
    let live = runtime.appendingPathComponent("live/current.json")
    do {
        for folder in isTest ? [dir, runtime, live.deletingLastPathComponent()] : [dir] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    } catch { return unavailable() }
    // Script recording never competes for the test slot or touches its live progress.
    let lock = isTest ? open(runtime.appendingPathComponent("queue.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600)) : -1
    guard !isTest || lock >= 0 else { return unavailable() }
    defer { if lock >= 0 { close(lock) } }
    let now = Date().timeIntervalSince1970
    let cwd = fm.currentDirectoryPath
    let title = scriptName ?? (source == nil ? command.joined(separator: " ") : (recognizedTest(command) ?? "Test"))
    let identity = temporary ? Data(SHA256.hash(data: Data(([cwd] + command).joined(separator: "\0").utf8))).base64EncodedString() : nil
    let records = loadTestTasks(directory: dir) ?? []
    let history = records.filter { item in
        guard item.state == "ok" else { return false }
        if let identity { return item.identity == identity }
        return item.command == command && item.cwd == cwd
    }.compactMap { item -> Double? in
        guard let a = item.started, let b = item.ended, b >= a else { return nil }
        return b - a
    }.suffix(5).sorted()
    var task = TestTask(id: UUID().uuidString, title: title, command: temporary ? [] : command,
                        cwd: temporary ? "" : cwd, pid: getpid(), state: "queued", submitted: now,
                        started: nil, ended: nil, exitCode: nil, failures: [], counts: nil,
                        expected: history.isEmpty ? nil : history[history.count / 2], source: source, identity: identity,
                        isScript: isTest ? nil : true)
    let file = dir.appendingPathComponent(task.id + ".json")
    func save() -> Bool { saveTestRecord(task, to: file) }
    if isTest && !save() { return unavailable() }
    if isTest && flock(lock, LOCK_EX | LOCK_NB) != 0 {
        fputs("RegressBar: waiting for another test\n", stderr)
        guard flock(lock, LOCK_EX) == 0 else {
            task.state = "interrupted"; task.ended = Date().timeIntervalSince1970; _ = save()
            return unavailable()
        }
    }
    defer { if isTest { flock(lock, LOCK_UN) } }
    task.state = "running"; task.started = Date().timeIntervalSince1970
    guard save() else { unlink(file.path); return unavailable() }
    let current = RunningTest(id: task.id, pid: task.pid, submitted: task.submitted, progress: TestProgress())
    if isTest { _ = saveTestRecord(current, to: live) }
    defer { if isTest { unlink(live.path) } }
    let child = Process()
    let pipes = isTest ? (Pipe(), Pipe()) : nil
    child.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    child.arguments = command
    if let (out, err) = pipes {
        var env = ProcessInfo.processInfo.environment
        env["REGRESSBAR_TEST_ACTIVE"] = "1"
        child.environment = env
        child.standardOutput = out; child.standardError = err
    }
    // Process 在 macOS 上会另建进程组。转发中断，并持锁等到命令清理完毕再放行下一项。
    let control = DispatchQueue(label: "RegressBar.test.signals")
    var interrupted: Int32?
    var sources: [DispatchSourceSignal] = []
    defer { sources.forEach { $0.cancel() } }
    do {
        try control.sync {
            for number in [SIGINT, SIGTERM, SIGHUP] {
                signal(number, { _ in }) // exec 后恢复默认处理，子进程仍能收到 Ctrl+C
                let source = DispatchSource.makeSignalSource(signal: number, queue: control)
                source.setEventHandler {
                    guard child.isRunning else { return }
                    interrupted = interrupted ?? number
                    let pid = child.processIdentifier
                    guard pid > 0 else { return }
                    kill(getpgid(pid) == pid ? -pid : pid, number)
                }
                source.resume()
                sources.append(source)
            }
            try child.run()
        }
    } catch {
        task.state = "failed"; task.ended = Date().timeIntervalSince1970; task.exitCode = 127
        task.failures = ["Could not start command"] ; _ = save(); return 127
    }
    // 下游（例如 head）提前关闭 stdout 时仍需收完测试输出并等待子进程退出。
    // 在启动子进程后才忽略 SIGPIPE，保留测试命令自己的信号处理行为。
    let result = pipes.map { out, err in
        signal(SIGPIPE, SIG_IGN)
        return readTestOutput(out, err, command: command, current: current, live: live)
    }
    child.waitUntilExit()
    let cancellation = control.sync { interrupted }
    let rc = cancellation.map { 128 + $0 } ?? (child.terminationReason == .exit ? child.terminationStatus : 128 + child.terminationStatus)
    let (counts, failures) = result?.summary(privateMode: source != nil) ?? (nil, [])
    task.progress = result?.progress
    task.state = cancellation != nil ? "interrupted" : (rc == 0 ? "ok" : "failed")
    task.exitCode = rc; task.ended = Date().timeIntervalSince1970
    task.counts = counts; task.failures = failures
    if !save() { fputs("RegressBar: command finished but its result could not be saved\n", stderr) }
    else if temporary && records.count >= 100 {
        // 仅回收自动接入和脚本的临时记录，保留活动任务和手动提交的测试。
        let closed = records.filter { $0.temporary && $0.state != "running" && $0.state != "queued" }
        for old in closed.dropLast(99) where UUID(uuidString: old.id) != nil {
            unlink(dir.appendingPathComponent(old.id + ".json").path)
        }
    }
    return rc
}

func testTasksSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ result: Bool) {
        if !result { ok = false }
        print((result ? "ok    " : "FAIL  ") + name)
    }
    let (counts, failures) = taskSummary("FAILED tests/test_demo.py::test_one\n1 failed, 4 passed in 2.0s\n")
    check("本机任务：pytest 统计与失败用例", counts == "1 failed, 4 passed in 2.0s" && failures == ["FAILED tests/test_demo.py::test_one"])
    let color = taskSummary("\u{1B}[31mFAILED\u{1B}[0m tests/test_demo.py::test_one\n\u{1B}[31m1 failed in 0.1s\u{1B}[0m\n")
    check("本机任务：彩色输出不保留终端控制码", color.0 == "1 failed in 0.1s" && color.1 == failures)
    let error = taskSummary("ERROR test_demo.py - RuntimeError: missing fixture\n1 error in 0.1s\n")
    check("本机任务：pytest 收集失败", error.0 == "1 error in 0.1s" && error.1 == ["ERROR test_demo.py - RuntimeError: missing fixture"])
    let unit = taskSummary("FAIL: test_demo (Tests)\nRan 1 test in 0.1s\nFAILED (failures=1)\n")
    check("本机任务：unittest 区分统计和用例", unit.0 == "FAILED (failures=1)" && unit.1 == ["FAIL: test_demo (Tests)"])
    check("本机任务：普通输出无统计，最多列出三个失败", taskSummary("ordinary output").0 == nil && taskSummary("FAIL a\nFAIL b\nFAIL c\nFAIL d").1 == ["FAIL a", "FAIL b", "FAIL c"])
    var stream = TestOutput(command: ["pytest", "-v"])
    stream.receive(Data("\u{1B}[1mcollecting ... \u{1B}[0mcollected 4 items / 1 deselected / 3 selected\n".utf8), stream: 0)
    stream.receive(Data("test_demo.py::test_a PASSED   [ 33%]\n".utf8), stream: 0)
    check("详细模式使用筛选后的用例总数", stream.progress == TestProgress(completed: 1, total: 3, percent: 33))
    var quiet = TestOutput(command: ["pytest", "-q"])
    quiet.receive(Data("..".utf8), stream: 0)
    check("安静模式未换行时只显示已完成数", quiet.progress == TestProgress(completed: 2))
    quiet.receive(Data("F.  [100%]\n".utf8), stream: 0)
    check("换行后不重复计数", quiet.progress == TestProgress(completed: 4, percent: 100))
    var parallel = TestOutput(command: ["pytest", "-n", "auto"])
    parallel.receive(Data("2 workers [8 items]\r\n[gw1] [ 12%] PASSED test_demo.py::test_a\r\n".utf8), stream: 0)
    check("并行测试解析进度", parallel.progress == TestProgress(completed: 1, total: 8, percent: 12))
    var failed = TestOutput(command: ["python", "-m", "unittest"])
    failed.receive(Data("..F.\nFAIL: test_c (Tests)\nRan 4 tests in 1.0s\nFAILED (failures=1)\n".utf8), stream: 1)
    let summary = failed.summary(privateMode: true)
    check("自动入口保留 unittest 统计与用例名称", summary.0 == "4 tests, 1 failed" && summary.1 == ["test_c"])
    var garbage = TestOutput(command: ["pytest"])
    garbage.receive(Data((String(repeating: "A", count: 10000) + " [ 12%]\nBuilding [ 50%]\n").utf8), stream: 0)
    check("超长输出与构建日志不构成用例进度", garbage.progress == TestProgress())
    var tap = TestOutput(command: ["node", "--test"])
    tap.receive(Data("ok 1 - test_a\nnot ok 2 - test_b\n# tests 2\n# pass 1\n# fail 1\n".utf8), stream: 0)
    let node = tap.summary(privateMode: true)
    check("Node TAP 统计与失败用例", tap.progress.completed == 2 && node.0 == "1 passed, 1 failed" && node.1 == ["test_b"])
    var go = TestOutput(command: ["go", "test", "-v"])
    go.receive(Data("--- PASS: TestOne (0.00s)\n--- FAIL: TestTwo (0.01s)\nFAIL\texample\t0.02s\n".utf8), stream: 0)
    check("Go 测试区分用例与包", go.progress.completed == 2 && go.summary(privateMode: true).1 == ["TestTwo"])
    var swift = TestOutput(command: ["swift", "test"])
    swift.receive(Data("Test Case '-[DemoExamples.TestClass testAddition]' failed (0.001 seconds).\nExecuted 1 test, with 1 failure (0 unexpected)\n".utf8), stream: 1)
    check("XCTest 统计与失败用例", swift.progress.completed == 1 && swift.summary(privateMode: true).1 == ["testAddition"])
    var rust = TestOutput(command: ["cargo", "test"])
    rust.receive(Data("test tests::test_name ... FAILED\ntest result: FAILED. 0 passed; 1 failed; 0 ignored; finished in 0.01s\n".utf8), stream: 0)
    check("Rust 统计与失败用例", rust.progress.completed == 1 && rust.summary(privateMode: true).1 == ["tests::test_name"])
    check("进度独立刷新，异常退出不残留活动任务", testProgressReaderLifecycle())
    return ok
}

private func testProgressReaderLifecycle() -> Bool {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("regressbar-reader-" + UUID().uuidString, isDirectory: true)
    let file = dir.appendingPathComponent("live/current.json")
    do { try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true) }
    catch { return false }
    defer { try? fm.removeItem(at: dir) }
    let records = TestTaskReader(directory: dir)
    let live = RunningTestReader(directory: dir)
    let now = Date().timeIntervalSince1970
    let task = TestTask(id: "demo", title: "pytest", command: [], cwd: "", pid: getpid(), state: "running",
                        submitted: now, started: now, failures: [])
    var current = RunningTest(id: task.id, pid: task.pid, submitted: now, progress: TestProgress())
    let log = dir.appendingPathComponent("demo.json")
    guard live.read() == nil, saveTestRecord(task, to: log), saveTestRecord(current, to: file),
          case .ready(let active, _)? = records.readChanges(), active.first?.id == current.id, live.read() == current else { return false }
    current.progress = TestProgress(completed: 2, total: 4, percent: 50)
    guard saveTestRecord(current, to: file), live.read() == current, records.readChanges() == nil else { return false }
    var stale = task
    stale.pid = -1
    let dead = RunningTest(id: task.id, pid: stale.pid, submitted: now, progress: current.progress)
    guard saveTestRecord(dead, to: file), live.read() == nil, saveTestRecord(stale, to: log),
          case .ready(let stillRunning, let done)? = records.readChanges(), stillRunning.isEmpty,
          done.first?.state == "interrupted" else { return false }
    return unlink(file.path) == 0 && live.read() == nil
}
