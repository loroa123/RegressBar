// Vitals —— 系统级吞吐指标（整机磁盘读写、换页速率、GPU 利用率）与面板布局（显示哪些、放在哪一栏、顺序）。
//
// 全部不需要 root：
//   - 整机磁盘吞吐：IOKit 的 IOBlockStorageDriver 累计字节数（所有块设备求和）的差分
//   - 换页：host_statistics64 的 pageins / pageouts / swapins / swapouts 累计页数的差分
//   - GPU：IOAccelerator 的 PerformanceStatistics["Device Utilization %"]
// 读不到的字段保持 nil，面板不显示，不当成 0。

import Foundation
import IOKit
import Darwin

// MARK: - 速率（纯函数）

/// 累计值差分成速率；计数器回退或间隔无效记 0（与 ioRate 同一规则，但用 Double 避免溢出）。
func counterRate(prev: UInt64, cur: UInt64, dt: Double) -> Double {
    guard cur >= prev, dt > 0 else { return 0 }
    return Double(cur - prev) / dt
}

/// 换页是否值得提示：每秒换出 ≥ 50 页（约 800 KB/s）持续才算在“真卡”，偶发的小量换页不算。
enum PagingLevel { case calm, busy, thrashing }
func pagingLevel(outPagesPerSec: Double, inPagesPerSec: Double) -> PagingLevel {
    let s = max(outPagesPerSec, inPagesPerSec)
    return s >= 500 ? .thrashing : s >= 50 ? .busy : .calm
}

struct VitalsStatus {
    var diskRead: Double? = nil        // B/s，整机
    var diskWrite: Double? = nil
    var pageIn: Double? = nil          // 页/秒（磁盘到内存）
    var pageOut: Double? = nil         // 页/秒（内存到磁盘）
    var swapIn: Double? = nil
    var swapOut: Double? = nil
    var gpuPct: Int? = nil
    var pageBytes: Double = Double(sysconf(_SC_PAGESIZE))
    var paging: PagingLevel {
        pagingLevel(outPagesPerSec: max(pageOut ?? 0, swapOut ?? 0), inPagesPerSec: max(pageIn ?? 0, swapIn ?? 0))
    }
}

// MARK: - 采样

final class VitalsSampler {
    private var prevDisk: (r: UInt64, w: UInt64)? = nil
    private var prevVM: (pi: UInt64, po: UInt64, si: UInt64, so: UInt64)? = nil
    private var prevT: Date? = nil

    func sample() -> VitalsStatus {
        var st = VitalsStatus()
        let now = Date()
        let dt = prevT.map { now.timeIntervalSince($0) } ?? 0
        if let d = readDiskBytes() {
            if let p = prevDisk, dt > 0 {
                st.diskRead = counterRate(prev: p.r, cur: d.r, dt: dt)
                st.diskWrite = counterRate(prev: p.w, cur: d.w, dt: dt)
            }
            prevDisk = d
        }
        if let v = readVMCounters() {
            if let p = prevVM, dt > 0 {
                st.pageIn = counterRate(prev: p.pi, cur: v.pi, dt: dt)
                st.pageOut = counterRate(prev: p.po, cur: v.po, dt: dt)
                st.swapIn = counterRate(prev: p.si, cur: v.si, dt: dt)
                st.swapOut = counterRate(prev: p.so, cur: v.so, dt: dt)
            }
            prevVM = v
        }
        prevT = now
        st.gpuPct = readGPUUtilization()
        return st
    }
}

private func readVMCounters() -> (pi: UInt64, po: UInt64, si: UInt64, so: UInt64)? {
    var vm = vm_statistics64_data_t()
    var cnt = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
    let kr = withUnsafeMutablePointer(to: &vm) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(cnt)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &cnt) }
    }
    guard kr == KERN_SUCCESS else { return nil }
    return (UInt64(vm.pageins), UInt64(vm.pageouts), UInt64(vm.swapins), UInt64(vm.swapouts))
}

/// 所有 IOBlockStorageDriver 的累计读写字节之和（内置 SSD、外置盘、磁盘映像都算；Docker 的 raw 盘不在其内）。
private func readDiskBytes() -> (r: UInt64, w: UInt64)? {
    var it: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &it) == KERN_SUCCESS else { return nil }
    defer { IOObjectRelease(it) }
    var r: UInt64 = 0, w: UInt64 = 0, found = false
    while case let svc = IOIteratorNext(it), svc != 0 {
        defer { IOObjectRelease(svc) }
        guard let s = IORegistryEntryCreateCFProperty(svc, "Statistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any] else { continue }
        r += (s["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
        w += (s["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
        found = true
    }
    return found ? (r, w) : nil
}

private func readGPUUtilization() -> Int? {
    var it: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) == KERN_SUCCESS else { return nil }
    defer { IOObjectRelease(it) }
    var best: Int? = nil
    while case let svc = IOIteratorNext(it), svc != 0 {
        defer { IOObjectRelease(svc) }
        guard let p = IORegistryEntryCreateCFProperty(svc, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
              let u = (p["Device Utilization %"] as? NSNumber)?.intValue else { continue }
        best = max(best ?? 0, u)
    }
    return best
}

// MARK: - 面板布局（纯函数 + 持久化）

enum PanelSection: String, CaseIterable {
    case cpu, mem, vitals, sensor, hog, test, who, proc, io, net
    var title: String {
        switch self {
        case .cpu: return "CPU"
        case .mem: return tr("内存与磁盘", "Memory & disk")
        case .vitals: return tr("系统吞吐（磁盘 / 换页 / GPU）", "System throughput (disk / paging / GPU)")
        case .sensor: return tr("温度与电池", "Temperature & battery")
        case .hog: return tr("内存大户", "Top memory users")
        case .test: return tr("测试进度", "Test progress")
        case .who: return tr("谁在跑测试", "Who's running tests")
        case .proc: return tr("CPU 大户", "Top CPU users")
        case .io: return tr("磁盘 I/O（按应用）", "Disk I/O (by app)")
        case .net: return tr("网络", "Network")
        }
    }
}

/// 出厂布局：三栏。
let defaultColumns: [[String]] = [
    ["cpu", "mem", "vitals", "sensor", "hog"],
    ["test", "who", "proc", "io"],
    ["net"],
]

struct PanelLayout: Codable, Equatable {
    var columns: [[String]]
    var hidden: Set<String>

    static let factory = PanelLayout(columns: defaultColumns, hidden: [])

    /// 保证：每个已知板块恰好出现一次；未知（旧版本留下的）丢弃；新增的板块放到最后一栏。固定三栏。
    func normalized() -> PanelLayout {
        let known = Set(PanelSection.allCases.map { $0.rawValue })
        var seen = Set<String>()
        var cols = columns.prefix(3).map { col in
            col.filter { known.contains($0) && seen.insert($0).inserted }
        }
        while cols.count < 3 { cols.append([]) }
        for s in PanelSection.allCases where !seen.contains(s.rawValue) {
            let target = defaultColumns.firstIndex { $0.contains(s.rawValue) } ?? 2
            cols[target].append(s.rawValue)
        }
        return PanelLayout(columns: cols, hidden: hidden.intersection(known))
    }

    /// 把 id 移到第 col 栏、放在 before 之前（nil = 放到栏尾）。
    func moving(_ id: String, toColumn col: Int, before: String?) -> PanelLayout {
        guard PanelSection(rawValue: id) != nil, (0..<columns.count).contains(col), id != before else { return self }
        var cols = columns.map { $0.filter { $0 != id } }
        if let b = before, let i = cols[col].firstIndex(of: b) { cols[col].insert(id, at: i) } else { cols[col].append(id) }
        return PanelLayout(columns: cols, hidden: hidden)
    }

    func toggled(_ id: String) -> PanelLayout {
        var h = hidden
        if h.contains(id) { h.remove(id) } else { h.insert(id) }
        return PanelLayout(columns: columns, hidden: h)
    }

    /// 某栏里实际显示的板块（去掉隐藏的）。
    func visible(column: Int) -> [PanelSection] {
        guard columns.indices.contains(column) else { return [] }
        return columns[column].compactMap { hidden.contains($0) ? nil : PanelSection(rawValue: $0) }
    }
    /// 有内容的栏（全隐藏的栏整栏收起，面板变窄）。
    var visibleColumns: [Int] { (0..<columns.count).filter { !visible(column: $0).isEmpty } }
}

private let layoutKey = "panelLayout.v1"

func loadPanelLayout() -> PanelLayout {
    if let d = UserDefaults.standard.data(forKey: layoutKey), let l = try? JSONDecoder().decode(PanelLayout.self, from: d) {
        return l.normalized()
    }
    return PanelLayout.factory
}

func savePanelLayout(_ l: PanelLayout) {
    if let d = try? JSONEncoder().encode(l) { UserDefaults.standard.set(d, forKey: layoutKey) }
}

// MARK: - 自测

func vitalsSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ cond: Bool) { if !cond { print("FAIL  \(name)"); ok = false } else { print("ok    \(name)") } }
    check("速率：正常差分", counterRate(prev: 1000, cur: 3000, dt: 2) == 1000)
    check("速率：计数器回退记 0", counterRate(prev: 5000, cur: 100, dt: 1) == 0)
    check("速率：间隔无效记 0", counterRate(prev: 0, cur: 100, dt: 0) == 0)
    check("换页：平静", pagingLevel(outPagesPerSec: 3, inPagesPerSec: 10) == .calm)
    check("换页：繁忙", pagingLevel(outPagesPerSec: 60, inPagesPerSec: 0) == .busy)
    check("换页：抖动", pagingLevel(outPagesPerSec: 0, inPagesPerSec: 800) == .thrashing)

    let f = PanelLayout.factory
    check("布局：出厂每个板块恰好一次", f.normalized() == f && f.columns.flatMap { $0 }.count == PanelSection.allCases.count)
    let m1 = f.moving("sensor", toColumn: 1, before: "who")
    check("布局：跨栏移动并插到指定项之前", m1.columns[1] == ["test", "sensor", "who", "proc", "io"] && !m1.columns[0].contains("sensor"))
    let m2 = f.moving("cpu", toColumn: 2, before: nil)
    check("布局：移到栏尾", m2.columns[2].last == "cpu" && m2.columns[0].first == "mem")
    check("布局：拖到自己前面不变", f.moving("cpu", toColumn: 0, before: "cpu") == f)
    check("布局：未知 id 忽略", f.moving("nope", toColumn: 0, before: nil) == f)
    let broken = PanelLayout(columns: [["cpu", "cpu", "ghost"], ["net"]], hidden: ["ghost", "mem"])
    let n = broken.normalized()
    check("布局：去重、丢弃未知、补齐缺失、固定三栏",
          n.columns.count == 3 && n.columns.flatMap { $0 }.sorted() == PanelSection.allCases.map { $0.rawValue }.sorted()
          && n.columns[0].filter { $0 == "cpu" }.count == 1 && n.hidden == ["mem"])
    let hid = f.toggled("mem").toggled("vitals")
    check("布局：隐藏后不出现在可见列表", !hid.visible(column: 0).map { $0.rawValue }.contains("mem") && hid.toggled("mem").hidden == ["vitals"])
    let allHidden = PanelLayout(columns: f.columns, hidden: Set(f.columns[2]))
    check("布局：整栏隐藏则收起该栏", allHidden.visibleColumns == [0, 1])
    let data = try? JSONEncoder().encode(m1)
    check("布局：编码往返", data.flatMap { try? JSONDecoder().decode(PanelLayout.self, from: $0) } == m1)
    return ok
}
