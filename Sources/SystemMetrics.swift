// SystemMetrics —— 内存 / swap / 磁盘 / 热状态，以及按应用聚合的“真实内存”和磁盘 I/O。
//
// 全部不需要 root：
//   - swap / 压力等级 / 空闲率：sysctl；压缩内存：host_statistics64；磁盘剩余：statfs；热状态：ProcessInfo
//   - 每进程真实内存与累计磁盘 I/O：libproc 的 proc_pid_rusage（ri_phys_footprint / ri_diskio_*），
//     同一用户的进程可读，系统/root 进程读不到（约三成，面板里会注明）
//
// 阈值：swap 70%/90%，磁盘剩余 10/2 GB。

import Foundation
import Darwin

// MARK: - 健康度（纯函数）

enum Health: Int { case ok = 0, strained, critical }

/// critical：swap ≥ 90% 或 压力等级 ≥ 4 或 磁盘剩余 < 2 GB；strained：swap ≥ 70% 或 磁盘剩余 < 10 GB。
/// 压力等级 2（警告）只在面板里提示，不单独触发——这台机器上它长期是 2，单独告警会变成噪音。
func healthLevel(swapPct: Double, pressure: Int, diskFreeGB: Double,
                 swapStrained: Double = 70, swapCritical: Double = 90,
                 diskStrained: Double = 10, diskCritical: Double = 2) -> Health {
    if swapPct >= swapCritical || pressure >= 4 || diskFreeGB < diskCritical { return .critical }
    if swapPct >= swapStrained || diskFreeGB < diskStrained { return .strained }
    return .ok
}

struct MemoryStatus {
    var swapUsed: UInt64 = 0
    var swapTotal: UInt64 = 0
    var pressure: Int = 1            // 1 正常 2 警告 4 严重
    var compressed: UInt64 = 0       // 压缩器占用的物理内存
    var freePercent: Int = -1
    var diskFree: UInt64 = 0
    var diskTotal: UInt64 = 0
    var thermal: Int = 0             // ProcessInfo.ThermalState.rawValue：0 正常 1 轻度 2 较高 3 严重

    var swapPct: Double { swapTotal > 0 ? Double(swapUsed) / Double(swapTotal) * 100 : 0 }
    var diskFreeGB: Double { Double(diskFree) / 1e9 }
    var diskUsedFraction: Double { diskTotal > 0 ? 1 - Double(diskFree) / Double(diskTotal) : 0 }
    /// 磁盘读取失败（total=0）时不能当成“剩余 0”去误报
    var health: Health {
        healthLevel(swapPct: swapPct, pressure: pressure, diskFreeGB: diskTotal > 0 ? diskFreeGB : .infinity)
    }
    var thermalLabel: String { [tr("正常", "Normal"), tr("轻度", "Light"), tr("较高", "Elevated"), tr("严重", "Critical")][min(max(thermal, 0), 3)] }
    var pressureLabel: String { pressure >= 4 ? tr("严重", "Critical") : pressure >= 2 ? tr("警告", "Warning") : tr("正常", "Normal") }
}

func readMemoryStatus() -> MemoryStatus {
    var m = MemoryStatus()

    var xsu = xsw_usage()
    var sz = MemoryLayout<xsw_usage>.size
    if sysctlbyname("vm.swapusage", &xsu, &sz, nil, 0) == 0 { m.swapUsed = xsu.xsu_used; m.swapTotal = xsu.xsu_total }

    var lvl: Int32 = 1
    var lsz = MemoryLayout<Int32>.size
    if sysctlbyname("kern.memorystatus_vm_pressure_level", &lvl, &lsz, nil, 0) == 0 { m.pressure = Int(lvl) }

    var free: Int32 = -1
    var fsz = MemoryLayout<Int32>.size
    if sysctlbyname("kern.memorystatus_level", &free, &fsz, nil, 0) == 0 { m.freePercent = Int(free) }

    var vm = vm_statistics64_data_t()
    var cnt = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
    let kr = withUnsafeMutablePointer(to: &vm) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(cnt)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &cnt) }
    }
    if kr == KERN_SUCCESS { m.compressed = UInt64(vm.compressor_page_count) * UInt64(sysconf(_SC_PAGESIZE)) }

    var fs = statfs()
    if statfs("/System/Volumes/Data", &fs) == 0 {     // 数据卷才是 swap 能扩展的地方，与 regress.py 同一口径
        m.diskFree = UInt64(fs.f_bavail) * UInt64(fs.f_bsize)
        m.diskTotal = UInt64(fs.f_blocks) * UInt64(fs.f_bsize)
    }
    m.thermal = ProcessInfo.processInfo.thermalState.rawValue
    return m
}

// MARK: - 外置盘（有符号链接依赖它）

struct ExternalDrive {
    var name = ""
    var mounted = false
    var free: UInt64 = 0
}

/// 依赖外置盘的东西（来自 config.json 的 externalDrive.dependents，仅用于未连接时的提示文字）。
var externalDependents: [String] { appConfig.externalDependents }

func readExternalDrive(name: String) -> ExternalDrive {
    guard !name.isEmpty else { return ExternalDrive(name: "") }
    let path = "/Volumes/\(name)"
    var fs = statfs()
    guard FileManager.default.fileExists(atPath: path), statfs(path, &fs) == 0 else { return ExternalDrive(name: name) }
    return ExternalDrive(name: name, mounted: true, free: UInt64(fs.f_bavail) * UInt64(fs.f_bsize))
}

func driveLine(_ d: ExternalDrive) -> String {
    d.mounted ? tr("外置盘 \(d.name) 已连接 · 剩余 \(fmtBytes(d.free))", "External drive \(d.name) connected · \(fmtBytes(d.free)) free")
              : externalDependents.isEmpty ? tr("外置盘 \(d.name) 未连接", "External drive \(d.name) not connected")
              : tr("外置盘 \(d.name) 未连接：\(externalDependents.joined(separator: "、")) 暂不可用", "External drive \(d.name) not connected: \(externalDependents.joined(separator: ", ")) unavailable")
}

// MARK: - 格式化（纯函数）

func fmtBytes(_ b: UInt64) -> String {
    let gb = Double(b) / 1_073_741_824
    if gb >= 100 { return String(format: "%.0f GB", gb) }
    if gb >= 1 { return String(format: "%.1f GB", gb) }
    return String(format: "%.0f MB", Double(b) / 1_048_576)
}

func fmtRate(_ bytesPerSec: Double) -> String {
    let mb = bytesPerSec / 1_048_576
    return mb >= 1 ? String(format: "%.1f MB/s", mb) : String(format: "%.0f KB/s", bytesPerSec / 1024)
}

// MARK: - 按应用聚合的真实内存与磁盘 I/O

struct AppMem: Identifiable {
    let name: String
    var footprint: UInt64 = 0     // phys_footprint：含被压缩/换出的部分，等同活动监视器“内存”列
    var rss: UInt64 = 0
    var count: Int = 0
    var id: String { name }
}

struct AppIO: Identifiable {
    let name: String
    var readRate: Double = 0      // B/s，两次采样之间的增量
    var writeRate: Double = 0
    var cumRead: UInt64 = 0       // 自进程启动以来累计
    var cumWrite: UInt64 = 0
    var count: Int = 0
    var id: String { name }
    var rate: Double { readRate + writeRate }
}

struct ProcSnapshot {
    var mem: [AppMem] = []        // 按 footprint 降序，前 12
    var ioNow: [AppIO] = []       // 当前读写速率最高的几个
    var ioCum: [AppIO] = []       // 累计写入最多的几个（异常写入，如 cloudd）
    var readable = 0
    var denied = 0
    var totalFootprint: UInt64 = 0
}

/// 把进程归到“应用”：路径里第一个 *.app 的名字（Chrome 的 54 个 Helper 都归到 Google Chrome）；
/// 没有 .app 就用进程名；WebKit 的 XPC 进程统一成一项。
func appGroup(path: String, name: String) -> String {
    if let app = path.split(separator: "/").first(where: { $0.hasSuffix(".app") }) {
        return String(app.dropLast(4))
    }
    if name.hasPrefix("com.apple.WebKit") { return tr("WebKit 网页进程", "WebKit web content") }
    // 可执行文件名就是版本号（如 ~/.local/share/claude/versions/2.1.328）：用 versions 的上一级目录当名字
    if isVersionLike(name) {
        let parts = path.split(separator: "/").map(String.init)
        if let i = parts.lastIndex(of: "versions"), i > 0 {
            let owner = parts[i - 1]
            return owner.lowercased() == "claude" ? "Claude Code" : owner
        }
    }
    return name.isEmpty ? "?" : name
}

/// "2.1.328"、"10.4" 这类纯数字加点的名字（不含 python3.12：它带字母前缀）
func isVersionLike(_ s: String) -> Bool {
    let parts = s.split(separator: ".", omittingEmptySubsequences: false)
    return parts.count >= 2 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isNumber } }
}

/// 两次累计值之间的速率；计数器回退（进程重启/回绕）或时间间隔无效时记 0
func ioRate(prev: UInt64, cur: UInt64, dt: Double) -> Double {
    guard cur >= prev, dt > 0 else { return 0 }
    return Double(cur - prev) / dt
}

final class ProcSampler {
    private struct Key: Hashable { let pid: pid_t; let start: UInt64 }   // 带启动时间，避免 pid 复用造成错配
    private struct Counters { var read: UInt64; var write: UInt64 }
    private var prev: [Key: Counters] = [:]
    private var prevTime: Date? = nil

    /// 一次约 700 个进程的 libproc 调用，几十毫秒；调用方应放在后台队列。
    func sample() -> ProcSnapshot {
        var pids = [pid_t](repeating: 0, count: 4096)
        let n = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        let now = Date()
        let dt = prevTime.map { now.timeIntervalSince($0) } ?? 0
        var mem: [String: AppMem] = [:]
        var io: [String: AppIO] = [:]
        var cur: [Key: Counters] = [:]
        var snap = ProcSnapshot()
        var nameBuf = [CChar](repeating: 0, count: 256)
        var pathBuf = [CChar](repeating: 0, count: 4096)

        for pid in pids.prefix(max(0, n)) where pid > 0 {
            var info = rusage_info_current()
            let r = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0) }
            }
            if r != 0 { snap.denied += 1; continue }
            snap.readable += 1
            nameBuf[0] = 0; pathBuf[0] = 0
            proc_name(pid, &nameBuf, 256)
            proc_pidpath(pid, &pathBuf, 4096)
            let app = appGroup(path: String(cString: pathBuf), name: String(cString: nameBuf))

            var a = mem[app] ?? AppMem(name: app)
            a.footprint += info.ri_phys_footprint; a.rss += info.ri_resident_size; a.count += 1
            mem[app] = a

            let key = Key(pid: pid, start: info.ri_proc_start_abstime)
            let c = Counters(read: info.ri_diskio_bytesread, write: info.ri_diskio_byteswritten)
            cur[key] = c
            var b = io[app] ?? AppIO(name: app)
            b.cumRead += c.read; b.cumWrite += c.write; b.count += 1
            if let p = prev[key] {
                b.readRate += ioRate(prev: p.read, cur: c.read, dt: dt)
                b.writeRate += ioRate(prev: p.write, cur: c.write, dt: dt)
            }
            io[app] = b
        }
        prev = cur; prevTime = now

        snap.mem = Array(mem.values.sorted { $0.footprint > $1.footprint }.prefix(12))
        snap.totalFootprint = mem.values.reduce(0) { $0 + $1.footprint }
        snap.ioNow = Array(io.values.filter { $0.rate >= 100 * 1024 }.sorted { $0.rate > $1.rate }.prefix(6))
        snap.ioCum = Array(io.values.sorted { $0.cumWrite > $1.cumWrite }.prefix(3))
        return snap
    }
}

// MARK: - 自测（纯函数，无需系统状态）

func runMetricsSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ cond: Bool) { if !cond { print("FAIL  \(name)"); ok = false } else { print("ok    \(name)") } }

    check("归类：版本号命名的 Claude Code 可执行文件", appGroup(path: "/Users/a/.local/share/claude/versions/2.1.328", name: "2.1.328") == "Claude Code")
    check("归类：其他版本号目录用上级目录名", appGroup(path: "/x/tool/versions/1.2", name: "1.2") == "tool")
    check("归类：python3.12 不被当成版本号", appGroup(path: "/opt/python3.12", name: "python3.12") == "python3.12")
    check("归类：.app 优先", appGroup(path: "/Applications/Orca.app/Contents/MacOS/x", name: "x") == "Orca")
    check("健康度：正常", healthLevel(swapPct: 10, pressure: 1, diskFreeGB: 100) == .ok)
    check("健康度：swap 75% → 吃紧", healthLevel(swapPct: 75, pressure: 1, diskFreeGB: 100) == .strained)
    check("健康度：磁盘 8GB → 吃紧", healthLevel(swapPct: 10, pressure: 1, diskFreeGB: 8) == .strained)
    check("健康度：swap 95% → 严重", healthLevel(swapPct: 95, pressure: 1, diskFreeGB: 100) == .critical)
    check("健康度：压力等级 4 → 严重", healthLevel(swapPct: 10, pressure: 4, diskFreeGB: 100) == .critical)
    check("健康度：磁盘 1.5GB → 严重", healthLevel(swapPct: 10, pressure: 1, diskFreeGB: 1.5) == .critical)
    check("健康度：压力等级 2 单独不触发", healthLevel(swapPct: 10, pressure: 2, diskFreeGB: 100) == .ok)

    var unreadable = MemoryStatus(); unreadable.swapTotal = 100; unreadable.swapUsed = 10
    check("磁盘读取失败（total=0）不误报", unreadable.health == .ok)
    var full = MemoryStatus(); full.swapTotal = 23552; full.swapUsed = 22568; full.diskTotal = 460_000_000_000; full.diskFree = 3_600_000_000
    check("本机实测值（swap 96%、磁盘 3.6GB）→ 严重", full.health == .critical)

    let chrome = "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/1/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)"
    check("应用归并：Chrome 的 Helper 归到 Google Chrome", appGroup(path: chrome, name: "Google Chrome Helper") == "Google Chrome")
    check("应用归并：RoxyChrome", appGroup(path: "/Users/x/Library/Application Support/RoxyBrowser/chrome-bin/152/RoxyChrome.app/Contents/MacOS/RoxyChrome", name: "RoxyChrome") == "RoxyChrome")
    check("应用归并：无 .app 用进程名", appGroup(path: "/opt/homebrew/bin/node", name: "node") == "node")
    check("应用归并：WebKit 进程统一", appGroup(path: "/System/Library/Frameworks/WebKit.framework/x.xpc/Contents/MacOS/com.apple.WebKit.WebContent", name: "com.apple.WebKit.WebContent") == "WebKit 网页进程")
    check("应用归并：空名字兜底", appGroup(path: "", name: "") == "?")

    check("I/O 速率：正常增量", ioRate(prev: 1_000, cur: 11_000, dt: 2) == 5_000)
    check("I/O 速率：计数器回退记 0", ioRate(prev: 5_000, cur: 1_000, dt: 2) == 0)
    check("I/O 速率：dt 无效记 0", ioRate(prev: 0, cur: 1_000, dt: 0) == 0)

    check("外置盘：已连接显示剩余空间", driveLine(ExternalDrive(name: "X", mounted: true, free: 840 * 1_073_741_824)) == "外置盘 X 已连接 · 剩余 840 GB")
    check("外置盘：未连接时提示盘名", driveLine(ExternalDrive(name: "X")) == "外置盘 X 未连接" || driveLine(ExternalDrive(name: "X")).hasPrefix("外置盘 X 未连接："))
    check("外置盘：没配置盘名则不读取", readExternalDrive(name: "").name.isEmpty)
    check("字节格式化", fmtBytes(22_568 * 1_048_576) == "22.0 GB" && fmtBytes(512 * 1_048_576) == "512 MB")
    check("速率格式化", fmtRate(3 * 1_048_576) == "3.0 MB/s" && fmtRate(2048) == "2 KB/s")
    return ok
}
