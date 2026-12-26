import Foundation
import Darwin

/// Display metadata only. No command, project path, session ID or free-form
/// verdict is retained. External rows are never submitted to the local runner.
struct TestlockDisplay: Codable, Equatable {
    var reason: String?
    var files = false
    var jobID: String?
}

struct TestlockSnapshot: Equatable {
    var active = [TestTask]()
    var done = [TestTask]()
}

/// The background refresh reads only status and history. Failure details use
/// a single job's result file on demand.
final class TestlockReader {
    private let root: URL
    private let decoder = JSONDecoder()
    private var historyStamp: Stamp?
    private var recent = [TestTask]()
    private var lists = [String: (Stamp, [String])]()

    init(root: URL? = nil) {
        self.root = root ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state/testlock")
    }

    private struct Stamp: Equatable {
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanos: Int
        init?(_ url: URL, _ kind: mode_t) {
            var st = stat()
            guard lstat(url.path, &st) == 0, st.st_mode & S_IFMT == kind else { return nil }
            inode = st.st_ino; size = st.st_size
            seconds = st.st_mtimespec.tv_sec; nanos = st.st_mtimespec.tv_nsec
        }
    }

    /// Files in the three active directories may be updated in place. Cache
    /// the names, not their contents. Avoid following links or opening a FIFO.
    private func names(_ folder: String) -> [String] {
        let url = root.appendingPathComponent(folder)
        guard let stamp = Stamp(url, S_IFDIR) else { lists[folder] = nil; return [] }
        if let cached = lists[folder], cached.0 == stamp { return cached.1 }
        guard let it = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [],
                    options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { return [] }
        let files = it.prefix(128).compactMap { ($0 as? URL)?.lastPathComponent }.sorted()
        lists[folder] = (stamp, files)
        return files
    }

    private func read(_ url: URL, maxBytes: Int, tail: Bool = false) -> Data? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        return read(fd, maxBytes: maxBytes, tail: tail)
    }

    private func read(_ fd: Int32, maxBytes: Int, tail: Bool = false) -> Data? {
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size > 0,
              tail || st.st_size <= maxBytes else { return nil }
        let offset = max(0, st.st_size - off_t(maxBytes))
        let n = Int(st.st_size - offset)
        var data = Data(count: n)
        guard data.withUnsafeMutableBytes({ pread(fd, $0.baseAddress, n, offset) }) == n else { return nil }
        if offset > 0 {
            guard let newline = data.firstIndex(of: 10) else { return Data() }
            data = data.suffix(from: newline + 1)
        }
        return data
    }

    /// Keep arbitrary test output out of the panel. Extract only recognized
    /// exception types, test identifiers and common assertion diagnostics.
    func failureDetails(jobID: String) -> [String] {
        guard Self.validJobID(jobID) else { return [] }
        let directories = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY
        let base = open(root.path, directories)
        guard base >= 0 else { return [] }
        defer { close(base) }
        let jobs = openat(base, "jobs", directories)
        guard jobs >= 0 else { return [] }
        defer { close(jobs) }
        let job = openat(jobs, jobID, directories)
        guard job >= 0 else { return [] }
        defer { close(job) }
        let result = openat(job, "result.json", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard result >= 0 else { return [] }
        defer { close(result) }
        guard let data = read(result, maxBytes: 128 * 1024),
              let record = try? decoder.decode(JobResult.self, from: data),
              let lines = record.summary?.tail else { return [] }
        var details: [String] = []
        for line in lines.suffix(80).reversed() {
            let line = line.trimmingCharacters(in: .whitespaces)
            let diagnostic: String
            if let status = line.range(of: #"\bHTTP(?: status)? [45][0-9]{2}\b"#, options: .regularExpression) {
                diagnostic = String(line[status])
            } else if let comparison = line.range(of: #"(?<![0-9])[0-9]{3}\s*==\s*[0-9]{3}(?![0-9])"#, options: .regularExpression),
                      line.hasPrefix("E ") || line.hasPrefix("assert ") {
                diagnostic = line[comparison].replacingOccurrences(of: "==", with: "≠")
            } else if line.hasPrefix("FAILED "),
                      let test = line.range(of: #"[A-Za-z_][A-Za-z0-9_-]{0,58}\.py(?:::[A-Za-z_][A-Za-z0-9_]{0,89}){1,2}(?=\[|\s|$)"#, options: .regularExpression) {
                diagnostic = String(line[test])
            } else if line.range(of: #"^(?:E\s+)?(?:Left|Right) contains \d+ more (?:item|key)"#, options: .regularExpression) != nil {
                diagnostic = "Assertion found extra fields"
            } else if let kind = line.range(of: #"^(?:E\s+)?(AssertionError|ValueError|TypeError|KeyError|FileNotFoundError|PermissionError|ModuleNotFoundError|ImportError|TimeoutError|ConnectionError|RuntimeError|CalledProcessError)(?=:|$)"#, options: .regularExpression) {
                diagnostic = line[kind].split(separator: " ").last.map(String.init) ?? ""
            } else {
                continue
            }
            if !details.contains(diagnostic) { details.append(diagnostic) }
            if details.count == 3 { break }
        }
        return details
    }

    private static func validJobID(_ id: String) -> Bool {
        id.utf8.count <= 64 && id.range(of: #"\A[A-Za-z0-9_-]+\z"#, options: .regularExpression) != nil
    }

    private struct JobResult: Decodable {
        struct Summary: Decodable { let tail: [String]? }
        let summary: Summary?
    }

    private struct Record: Decodable {
        let type, run_id, kind, cmd: String?
        let epoch, wall_s, wait_s, entered_wall, admitted_wall, p50: Double?
        let rc, pid: Int32?
        let ticket: Int?
        let host, job: String?
        let origin: Origin?
        let agent_proc: Agent?
        let tests: Counts?
        let expect: Estimate?
        let verdict: Verdict?
        struct Agent: Decodable { let kind: String? }
        struct Origin: Decodable { let host: String? }
        struct Estimate: Decodable { let p50: Double? }
        struct Verdict: Decodable { let code: String? }
        struct Counts: Decodable {
            let done, n, files, files_done: Int?
            let ledger: Ledger?
            struct Ledger: Decodable {
                let total: Totals?
                struct Totals: Decodable { let passed, failed, skipped, error: Int? }
            }
        }

        var title: String {
            switch kind {
            case "cmd":
                if let cmd, let call = literalInvocation(cmd) {
                    let words = call.words
                    if words.first.map({ ($0 as NSString).lastPathComponent }) == "env" {
                        let nested = words.dropFirst().drop(while: {
                            $0.range(of: #"^[a-zA-Z_][a-zA-Z0-9_]*="#, options: .regularExpression) != nil
                        })
                        if let script = pythonScriptName(Array(nested)) { return script }
                    } else if let script = pythonScriptName(words) { return script }
                }
                return "Script"
            case "cargo-test": return "cargo test"
            case "go-test": return "go test"
            case "node-test": return "node --test"
            case "pytest", "vitest", "jest", "playwright", "unittest": return kind ?? "Test"
            default: return "Test"
            }
        }

        var source: TestClient? {
            for name in [origin?.host, host, agent_proc?.kind] {
                switch name?.lowercased() {
                case "codex": return .codex
                case "claude", "claude code", "claude-code": return .claude
                default: continue
                }
            }
            return nil
        }

        func task(_ key: String, pid: Int32, submitted: Double, started: Double?, ended: Double? = nil) -> TestTask {
            let reason = verdict?.code.flatMap { ["key_held", "ahead", "heavy_slot", "cpu", "cores", "mem", "weighing"].contains($0) ? $0 : nil }
            let state = ended == nil ? (started == nil ? "queued" : "running") : (rc == 0 ? "ok" : "failed")
            let eta = (expect?.p50 ?? p50).flatMap { $0 > 0 && $0 < 31_536_000 ? $0 : nil }
            var counts: String?
            if let t = tests?.ledger?.total {
                let parts = [(t.failed,"failed"),(t.error,"errors"),(t.passed,"passed"),(t.skipped,"skipped")]
                    .compactMap { n, name in n.flatMap { $0 > 0 ? "\($0) \(name)" : nil } }
                if !parts.isEmpty { counts = parts.joined(separator: ", ") }
            }
            return TestTask(id: "testlock/" + key, title: title, command: [], cwd: "", pid: pid, state: state,
                            submitted: submitted, started: started, ended: ended, exitCode: rc, failures: [],
                            counts: counts, expected: eta, source: source,
                            testlock: TestlockDisplay(reason: reason, jobID: state == "failed" ? job.flatMap {
                                TestlockReader.validJobID($0) ? $0 : nil
                            } : nil))
        }
    }

    private func history() -> [TestTask] {
        let url = root.appendingPathComponent("history.jsonl")
        guard let stamp = Stamp(url, S_IFREG) else { historyStamp = nil; recent = []; return [] }
        if stamp == historyStamp { return recent }
        guard let data = stamp.size == 0 ? Data() : read(url, maxBytes: 65_536, tail: true) else { return [] }
        var ids = Set<String>(), tasks = [TestTask]()
        // Only decode complete rows. Skip the final fragment, including an empty
        // fragment after a terminating newline.
        for line in data.split(separator: 10, omittingEmptySubsequences: false).dropLast().reversed().prefix(64) {
            guard let row = try? decoder.decode(Record.self, from: line), row.type == "run",
                  let id = row.run_id, !id.isEmpty, id.utf8.count < 128,
                  let end = row.epoch, end > 0, end < 1e11, let seconds = row.wall_s,
                  seconds >= 0, seconds <= end, row.rc != nil, ids.insert(id).inserted else { continue }
            let start = end - seconds
            var job = row.task(id, pid: 0, submitted: start - max(0, row.wait_s ?? 0), started: start, ended: end)
            if let done = row.tests?.done, done > 0 { job.progress = TestProgress(completed: done) }
            tasks.append(job)
            if tasks.count == TestTasksState.recentLimit { break }
        }
        historyStamp = stamp
        recent = tasks
        return tasks
    }

    private func progress(_ names: [String], for job: inout TestTask) {
        guard !names.isEmpty, names.count <= 12 else { return }
        var completed = 0, total = 0, known = true
        var byFile: Bool?
        for name in names {
            guard let data = read(root.appendingPathComponent("holders/" + name), maxBytes: 4096),
                  let counts = try? decoder.decode(Record.Counts.self, from: data) else { return }
            let files = counts.files != nil
            if let byFile, byFile != files { return }
            byFile = files
            guard let done = (files ? counts.files_done : counts.done), (0...100_000_000).contains(done) else { return }
            completed += done
            if let n = files ? counts.files : counts.n, n > 0, n <= 100_000_000, done <= n { total += n }
            else { known = false }
        }
        job.testlock?.files = byFile == true
        job.progress = TestProgress(completed: completed, total: known ? total : nil, percent: known ? completed * 100 / total : nil)
    }

    func snapshot() -> TestlockSnapshot {
        var result = TestlockSnapshot(done: history())
        let files = names("holders")
        var tickets = Set<Int>()
        for name in files.lazy.filter({ $0.hasSuffix(".json") }).prefix(8) {
            let key = String(name.dropLast(5))
            guard !key.isEmpty, !result.done.contains(where: { $0.id == "testlock/" + key }),
                  let data = read(root.appendingPathComponent("holders/" + name), maxBytes: 32_768),
                  let row = try? decoder.decode(Record.self, from: data), row.run_id == nil || row.run_id == key,
                  let start = row.admitted_wall, start > 0, start < 1e11,
                  let pid = row.pid, taskOwnerAlive(pid, start) else { continue }
            if let ticket = row.ticket { tickets.insert(ticket) }
            var job = row.task(key, pid: pid, submitted: start - max(0, row.wait_s ?? 0), started: start)
            progress(files.filter { $0.hasPrefix(key + ".") && $0.hasSuffix(".progress") }, for: &job)
            result.active.append(job)
        }
        for folder in ["queue/full", "queue/targeted"] {
            for name in names(folder).lazy.filter({ $0.hasSuffix(".json") }).prefix(8) {
                let parts = name.dropLast(5).split(separator: "-")
                guard parts.count == 2, parts[0].count == 12, let seq = Int(parts[0]), !tickets.contains(seq),
                      let pid = Int32(parts[1]), let data = read(root.appendingPathComponent(folder + "/" + name), maxBytes: 32_768),
                      let row = try? decoder.decode(Record.self, from: data),
                      let entered = row.entered_wall, entered > 0, entered < 1e11, taskOwnerAlive(pid, entered) else { continue }
                tickets.insert(seq)
                result.active.append(row.task("queue/\(seq)", pid: pid, submitted: entered, started: nil))
            }
        }
        return result
    }
}
