import Foundation
import Darwin

struct TestProgress: Codable, Equatable {
    var completed = 0
    var total: Int?
    var percent: Int?

    mutating func advance(_ count: Int, percent reported: Int?) {
        completed += count
        if let total, completed > total { self.total = nil }
        if let reported, (0...100).contains(reported) { percent = reported }
        else if let total, total > 0 { percent = completed * 100 / total }
        else { percent = nil }
    }
}

struct RunningTest: Codable, Equatable {
    let id: String
    let pid: Int32
    let submitted: Double
    var progress: TestProgress
}

/// The menu bar only checks this small file. History is loaded separately when
/// the panel is open. A killed runner cannot leave a permanent progress bar.
final class RunningTestReader {
    private let file: URL
    private var inode: ino_t?
    private var previous: RunningTest?

    init(directory: URL = taskRuntimeDirectory()) { file = directory.appendingPathComponent("live/current.json") }

    func read() -> RunningTest? {
        var state = stat()
        guard lstat(file.path, &state) == 0, state.st_mode & S_IFMT == S_IFREG, state.st_size <= 4096 else {
            previous = nil; inode = nil
            return nil
        }
        if inode != state.st_ino {
            inode = state.st_ino
            previous = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(RunningTest.self, from: $0) }
        }
        guard let job = previous, taskOwnerAlive(job.pid, job.submitted) else { return nil }
        return job
    }
}

private extension NSRegularExpression {
    func capture(_ text: String, _ index: Int = 1) -> String? {
        guard let match = firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: index), in: text) else { return nil }
        return String(text[range])
    }
}

/// Keep split UTF-8/ANSI lines separate per stream. Limit both parser memory and
/// the amount of output used to find a final summary.
struct TestOutput {
    private static let colors = try! NSRegularExpression(pattern: #"\x1b\[[0-9;:?]*[a-zA-Z]"#)
    private static let collected = try! NSRegularExpression(pattern: #"^(?:(?:collecting \.\.\. )?collected |[0-9]+ workers? \[)(\d+) items?\b"#)
    private static let selected = try! NSRegularExpression(pattern: #"(\d+) selected\b"#)
    private static let percent = try! NSRegularExpression(pattern: #"\[\s*(\d{1,3})%\]"#)
    private static let verbose = try! NSRegularExpression(pattern: #"(?:^|\s)(PASSED|FAILED|SKIPPED|ERROR|XFAIL|XPASS)(?:\s|$)"#)
    private static let dots = try! NSRegularExpression(pattern: #"^(?:\S+\.py\s+)?([.EFsxXu]+)(?:\s+\[\s*\d{1,3}%\])?$"#)
    private static let other = try! NSRegularExpression(pattern: #"^(?:test\S* .* \.\.\. (?:ok|FAIL|ERROR|skipped|ignored)|--- (?:PASS|FAIL|SKIP): |(?:not )?ok \d+ - |Test Case '.+' (?:passed|failed|skipped)|[✔✘] Test .+ (?:passed|failed))"#)
    private static let count = try! NSRegularExpression(pattern: #"\b\d+ (?:passed|failed|skipped|errors?|xfailed|xpassed|tests?)\b"#)
    private static let ran = try! NSRegularExpression(pattern: #"(?m)^Ran (\d+ tests?) in "#)
    private static let failed = try! NSRegularExpression(pattern: #"\bfailures=(\d+)"#)
    private static let errors = try! NSRegularExpression(pattern: #"\berrors=(\d+)"#)
    private static let failure = try! NSRegularExpression(pattern: #"^(?:FAILED|ERROR|FAIL):? (?:\S*/)?([\w.-]+\.py(?:::\w+)*|test_\w+|Test\w+)\b"#)
    private static let otherFailure = try! NSRegularExpression(pattern: #"(?m)^[ \t]*(?:--- FAIL: (Test\w+)|not ok \d+ - ([\w:]+)$|Test Case '-\[\S+ (\w+)\]' failed|test ([\w:]+) \.\.\. FAILED|[✘✖] (test\w+)\b)"#)
    private static let tapPass = try! NSRegularExpression(pattern: #"(?m)^(?:#|ℹ) pass (\d+)$"#)
    private static let tapFail = try! NSRegularExpression(pattern: #"(?m)^(?:#|ℹ) fail (\d+)$"#)
    private static let executed = try! NSRegularExpression(pattern: #"Executed (\d+ tests?), with (\d+) failures?\b"#)
    private let parseDots: Bool
    private var lines = [[UInt8](), [UInt8]()]
    private var tail = Data()
    private var finishedCases = false
    private var base = TestProgress()
    private(set) var progress = TestProgress()

    init(command: [String]) {
        parseDots = ["pytest", "unittest", "Python tests"].contains(recognizedTest(command) ?? "")
    }

    private func parsed(_ line: UnsafeBufferPointer<UInt8>, from initial: TestProgress, partial: Bool) -> TestProgress {
        guard let first = line.first, line.count <= 8192 else { return initial }
        // Reject ordinary log lines before decoding strings or running regexes.
        if parseDots, !line.contains(UInt8(ascii: ".")), !line.contains(UInt8(ascii: ":")), !line.contains(0x1B),
           !"EFXcsux0123456789".utf8.contains(first) { return initial }
        var text = String(decoding: line, as: UTF8.self)
        if text.contains("\u{1B}") {
            text = Self.colors.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        }
        text = text.trimmingCharacters(in: .whitespaces)
        var value = initial
        if !partial, text.contains("item"), let n = Self.collected.capture(text) {
            value.total = Int(Self.selected.capture(text) ?? n)
        } else if !partial, text.contains("::"), Self.verbose.capture(text) != nil,
                  !text.hasPrefix("FAILED "), !text.hasPrefix("ERROR ") {
            value.advance(1, percent: Self.percent.capture(text).flatMap(Int.init))
        } else if parseDots, let marks = Self.dots.capture(text) {
            value.advance(marks.count, percent: Self.percent.capture(text).flatMap(Int.init))
        } else if !partial, Self.other.capture(text, 0) != nil {
            value.advance(1, percent: nil)
        }
        return value
    }

    mutating func receive(_ chunk: Data, stream: Int) {
        tail.append(chunk)
        if tail.count > 131_072 { tail.removeFirst(tail.count - 131_072) }
        guard !finishedCases else { return }
        // Parse complete lines in the pipe buffer. Only copy an unfinished line.
        var pending = [UInt8]()
        swap(&pending, &lines[stream])
        chunk.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var start = 0
            for i in bytes.indices where bytes[i] == 10 || bytes[i] == 13 {
                let part = UnsafeBufferPointer(rebasing: bytes[start..<i])
                if pending.isEmpty { consume(part) }
                else {
                    pending.append(contentsOf: part.prefix(8193 - pending.count))
                    pending.withUnsafeBufferPointer { consume($0) }
                    pending.removeAll(keepingCapacity: true)
                }
                start = i + 1
                if finishedCases { return }
            }
            pending.append(contentsOf: bytes[start...].prefix(8193 - pending.count))
        }
        swap(&pending, &lines[stream])
        // pytest -q and unittest can flush dots long before the first newline.
        progress = lines.reduce(base) { value, line in
            line.withUnsafeBufferPointer { parsed($0, from: value, partial: true) }
        }
    }

    private mutating func consume(_ line: UnsafeBufferPointer<UInt8>) {
        if line.first == UInt8(ascii: "=") || line.first == 0x1B && line.contains(UInt8(ascii: "=")) {
            let heading = String(decoding: line, as: UTF8.self)
            if heading.contains("FAILURES") || heading.contains("short test summary") {
                finishedCases = true
                return
            }
        }
        base = parsed(line, from: base, partial: false)
    }

    func summary(privateMode: Bool) -> (String?, [String]) {
        let text = String(decoding: tail, as: UTF8.self)
        var (counts, failures) = taskSummary(text)
        var names = failures.compactMap { Self.failure.capture($0) }.map { String($0.prefix(120)) }
        if !parseDots {
            if let passed = Self.tapPass.capture(text), let failed = Self.tapFail.capture(text) {
                counts = "\(passed) passed, \(failed) failed"
            } else if let total = Self.executed.capture(text), let failed = Self.executed.capture(text, 2) {
                counts = "\(total), \(failed) failed"
            }
            if names.isEmpty {
                let matches = Self.otherFailure.matches(in: text, range: NSRange(text.startIndex..., in: text))
                for match in matches.prefix(3) {
                    for i in 1..<match.numberOfRanges {
                        if let r = Range(match.range(at: i), in: text) { names.append(String(text[r].prefix(120))); break }
                    }
                }
            }
        }
        guard privateMode else { return (counts, failures.isEmpty ? names : failures) }
        let line = counts ?? ""
        var parts = Self.count.matches(in: line, range: NSRange(line.startIndex..., in: line)).prefix(8)
            .compactMap { Range($0.range, in: line).map { String(line[$0]) } }
        if line.hasPrefix("FAILED (") {
            if let ran = Self.ran.capture(text) { parts.append(ran) }
            if let failed = Self.failed.capture(line) { parts.append("\(failed) failed") }
            if let errors = Self.errors.capture(line) { parts.append("\(errors) errors") }
        }
        return (parts.isEmpty ? nil : parts.joined(separator: ", "), names)
    }
}

/// Drain both pipes without merging stderr into stdout. Only wake to publish
/// a pending change, at most twice per second.
func readTestOutput(_ out: Pipe, _ err: Pipe, command: [String], current: RunningTest, live: URL) -> TestOutput {
    var inputs = [out, err].map { pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0) }
    let outputs = [FileHandle.standardOutput, FileHandle.standardError]
    var forwarding = [true, true]
    var running = current
    var result = TestOutput(command: command)
    var buffer = [UInt8](repeating: 0, count: 32_768)
    var nextWrite = 0.0
    while inputs.contains(where: { $0.fd >= 0 }) {
        var timeout: Int32 = -1
        if running.progress != result.progress {
            let now = ProcessInfo.processInfo.systemUptime
            if now >= nextWrite {
                running.progress = result.progress
                _ = saveTestRecord(running, to: live)
                nextWrite = now + 0.5
            } else { timeout = Int32(ceil((nextWrite - now) * 1000)) }
        }
        let ready = poll(&inputs, nfds_t(inputs.count), timeout)
        if ready < 0 { if errno == EINTR { continue }; break }
        for i in inputs.indices where inputs[i].revents != 0 {
            let count = Darwin.read(inputs[i].fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { inputs[i].fd = -1; continue }
            let chunk = Data(buffer.prefix(count))
            if forwarding[i] {
                do { try outputs[i].write(contentsOf: chunk) }
                catch { forwarding[i] = false }
            }
            result.receive(chunk, stream: i)
        }
    }
    return result
}
