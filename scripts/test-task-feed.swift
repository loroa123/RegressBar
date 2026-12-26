// Build with the three test runner sources and TestlockReader.swift, outside the app.
import Foundation
import Darwin

func pidAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

@main struct FeedTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("regressbar-feed-\(UUID().uuidString)")
        let local = root.appendingPathComponent("local")
        let remote = root.appendingPathComponent("external")
        defer { try? fm.removeItem(at: root) }
        let reader = TestTaskReader(directory: local, testlock: remote)
        let now = Date().timeIntervalSince1970
        let pid = getpid()
        var passed = 0
        func check(_ condition: Bool, _ label: String) {
            guard condition else { fputs("FAIL \(label)\n", stderr); exit(1) }
            passed += 1
        }
        check(testCommandLine(["--task-counts", "extra"]) == 2, "count-only diagnostic rejects arguments")
        func write(_ name: String, _ text: String) throws {
            let url = remote.appendingPathComponent(name)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url, options: .atomic)
        }
        func row(_ id: String, _ age: Double, _ cmd: String, code: Int = 0) -> String {
            #"{"type":"run","run_id":"\#(id)","kind":"cmd","cmd":"\#(cmd)","epoch":\#(now-age),"wall_s":7.5,"wait_s":2,"rc":\#(code),"agent_proc":{"kind":"codex"},"cwd":"/secret-dir","project":"secret-project"}"# + "\n"
        }
        func rows(_ enabled: Bool = true) -> ([TestTask], [TestTask]) {
            guard case .ready(let active, let done)? = reader.readChanges(includeTestlock: enabled) else {
                fputs("FAIL expected refreshed snapshot\n", stderr); exit(1)
            }
            return (active, done)
        }
        check(rows().1.isEmpty && !fm.fileExists(atPath: remote.path), "missing installation is read-only")
        let generic = row("cmd1", 3, "/usr/bin/env PATH=/secret-dir TOKEN=secret-value /secret-dir/python3.12 -u /secret-dir/demo.py --key secret-argument")
        let other = row("cmd2", 4, "python -c secret-expression", code: 5)
        let tests = #"{"type":"run","run_id":"pytest","epoch":\#(now-1),"wall_s":0.25,"rc":1,"kind":"pytest","job":"abc123","origin":{"host":"Codex"},"tests":{"done":4,"n":4,"ledger":{"total":{"failed":1,"passed":3}}}}"# + "\n"
        let history = row("old", 90, "python old.py") + String(repeating: "x", count: 200_000) + "\n" +
            "{malformed}\n" + other + generic + generic + tests + "{\"type\":\"run\""
        try write("history.jsonl", history)
        let first = rows().1
        check(first.count == 3 && first.first?.title == "pytest", "bounded tail, partial rows, deduplication and order")
        check(first[0].state == "failed" && first[0].counts?.contains("1 failed") == true, "structured results")
        check(first[0].source == .codex && first[0].testlock?.jobID == "abc123", "origin without process and linked failure")
        check(first[1].title == "demo.py" && first[1].source == .codex && first[1].exitCode == 0, "script label and source")
        let encoded = try JSONEncoder().encode(first)
        check(!String(decoding: encoded, as: UTF8.self).contains("secret"), "no project, path, argument, or expression")
        check(first.allSatisfy { $0.command.isEmpty && $0.cwd.isEmpty }, "no raw commands or paths")
        let details = TestlockReader(root: remote)
        check(details.failureDetails(jobID: "abc123").isEmpty, "missing summary")
        try write("jobs/abc123/result.json", #"{"summary":{"tail":["E  Left contains 1 more item: secret","E  AssertionError: /secret-dir","FAILED /secret-dir/test_demo.py::test_one[secret-value] - secret"]}}"#)
        check(details.failureDetails(jobID: "abc123") == ["test_demo.py::test_one", "AssertionError", "Assertion found extra fields"], "bounded summary excludes private output")
        try write("jobs/abc123/result.json", #"{"summary":{"tail":["HTTP 409 returned for secret-value"]}}"#)
        check(details.failureDetails(jobID: "abc123") == ["HTTP 409"], "extract HTTP status only")
        check(details.failureDetails(jobID: "../jobs/abc123").isEmpty, "reject traversal")
        try fm.createSymbolicLink(at: remote.appendingPathComponent("jobs/link"), withDestinationURL: remote.appendingPathComponent("jobs/abc123"))
        check(details.failureDetails(jobID: "link").isEmpty, "reject symlink job")
        try write("jobs/oversized/result.json", String(repeating: " ", count: 128 * 1024) + #"{"summary":{"tail":["AssertionError"]}}"#)
        check(details.failureDetails(jobID: "oversized").isEmpty, "reject oversized summary")
        check(reader.readChanges(includeTestlock: true) == nil, "no update when unchanged")
        let ticket = "queue/targeted/000000000012-\(pid).json"
        try write(ticket, #"{"kind":"cmd","cmd":"python work.py","host":"Claude Code","entered_wall":\#(now),"verdict":{"code":"mem","text":"secret-text"}}"#)
        try write("queue/full/000000000014-2147483646.json", #"{"kind":"cmd","entered_wall":\#(now-2)}"#)
        let queued = rows().0
        check(queued.count == 1 && queued[0].state == "queued" && queued[0].testlock?.reason == "mem", "queue code and stale PID")
        check(queued[0].source == .claude, "top-level host fallback")
        let next = #"{"kind":"cmd","cmd":"python work.py","entered_wall":\#(now),"verdict":{"code":"cpu"}}"#
        try Data(next.utf8).write(to: remote.appendingPathComponent(ticket))
        check(rows().0.first?.testlock?.reason == "cpu", "in-place reason update")
        try write("holders/live.json", #"{"kind":"pytest","pid":\#(pid),"admitted_wall":\#(now),"run_id":"live","ticket":12,"expect":{"p50":45}}"#)
        try write("holders/live.progress", #"{"done":3,"n":10}"#)
        try write("holders/live.worker.progress", #"{"done":1,"n":6}"#)
        let active = rows().0
        check(active.count == 1 && active[0].state == "running" && active[0].expected == 45, "queue to running without duplicate")
        check(active[0].progress == TestProgress(completed: 4, total: 16, percent: 25), "aggregate reporters")
        let progress = remote.appendingPathComponent("holders/live.progress")
        try Data(#"{"done":5,"n":10}"#.utf8).write(to: progress)
        check(rows().0.first?.progress?.completed == 6, "in-place progress updates")
        try write("holders/live.progress", #"{"done":6,"n":null}"#)
        let unknown = rows().0.first?.progress
        check(unknown?.completed == 7 && unknown?.percent == nil, "no fake percentages")
        try fm.removeItem(at: remote.appendingPathComponent("holders/live.worker.progress"))
        try write("holders/live.progress", #"{"files_done":2,"files":5,"done":91}"#)
        let byFile = rows().0.first
        check(byFile?.testlock?.files == true && byFile?.progress == TestProgress(completed: 2, total: 5, percent: 40), "file counts stay separate from test counts")
        try write("holders/live.progress", #"{"done":5,"n":3}"#)
        check(rows().0.first?.progress?.percent == nil, "impossible totals ignored")
        try write("holders/live.progress", String(repeating: " ", count: 4096) + #"{"done":10,"n":10}"#)
        check(rows().0.first?.progress == nil, "oversized progress skipped")
        try write("holders/large.json", String(repeating: " ", count: 32_768) + #"{"pid":\#(pid),"admitted_wall":\#(now)}"#)
        try fm.createSymbolicLink(at: remote.appendingPathComponent("holders/link.progress"), withDestinationURL: progress)
        try write("holders/actual", #"{"pid":\#(pid),"admitted_wall":\#(now)}"#)
        try fm.createSymbolicLink(at: remote.appendingPathComponent("holders/link.json"), withDestinationURL: remote.appendingPathComponent("holders/actual"))
        check(reader.readChanges(includeTestlock: true) == nil, "oversized and symlinked state files are ignored")
        let off = rows(false)
        check(off.0.isEmpty && off.1.isEmpty, "toggle clears external rows")
        check(reader.readChanges() == nil, "off is idle")
        try fm.removeItem(at: remote.appendingPathComponent(ticket))
        try fm.removeItem(at: remote.appendingPathComponent("holders"))
        try write("history.jsonl", (0...8).map { row("r\($0)", Double(10 - $0), "python task\($0).py") }.joined())
        check(reader.readChanges() == nil, "external rotation ignored while off")
        let rotated = rows()
        check(rotated.0.isEmpty && rotated.1.map(\.title) == ["task8.py", "task7.py", "task6.py", "task5.py"],
              "external history shows the four most recent results")
        try fm.createDirectory(at: local, withIntermediateDirectories: true)
        let own = TestTask(id: "native", title: "local", command: [], cwd: "", pid: pid, state: "ok",
                           submitted: now-50, started: now-40, ended: now, exitCode: 0, failures: [])
        check(saveTestRecord(own, to: local.appendingPathComponent("local.json")), "local fixture")
        let merged = rows().1
        check(merged.map(\.id) == ["native", "testlock/r8", "testlock/r7", "testlock/r6"],
              "the four most recent results are shared across both sources")
        try write("history.jsonl", String(repeating: "x", count: 70_000))
        check(rows().1.map(\.id) == ["native"], "large incomplete tail does not mask local results")
        try write("history.jsonl", row("new", 10, "python -m foo secret.py"))
        check(rows().1.last?.title == "Script", "do not infer script names from arguments")
        try fm.removeItem(at: remote)
        check(rows().1.map(\.id) == ["native"], "removal keeps local tasks")
        for i in 1...6 {
            var item = own
            item.id = "local-\(i)"
            item.ended = now - Double(i)
            check(saveTestRecord(item, to: local.appendingPathComponent(item.id + ".json")), "local result \(i)")
        }
        var busy = own
        busy.id = "busy"; busy.state = "running"; busy.started = now; busy.submitted = now; busy.ended = nil
        check(saveTestRecord(busy, to: local.appendingPathComponent("busy.json")), "active local fixture")
        let localOnly = rows(false)
        check(localOnly.0.map(\.id) == ["busy"] && localOnly.1.map(\.id) == ["native", "local-1", "local-2", "local-3"],
              "active tasks stay separate from the four local results")
        print("Passed \(passed) task feed checks")
    }
}
