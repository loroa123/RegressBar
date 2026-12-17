// RegressBar —— macOS 菜单栏系统监视（CPU/内存/磁盘/温度/电池/网络）+ 可选的测试进度面板
//
// - 菜单栏：迷你 CPU 走势线 + 百分比；回归在跑时追加 "▶ 已完成/总数" 和状态点
// - 鼠标悬停图标：弹出放大面板（CPU 走势、每核、内存、回归测试按模块分组的进度、当前最忙的进程）
// - 面板分两栏：左 = CPU / 内存与磁盘（swap、压力、压缩、磁盘剩余、热状态）/ 内存大户（真实占用）/ 磁盘 I/O；
//               右 = 回归测试 / 谁在跑测试（启动者+worktree）/ 正在做什么（CPU 大户）
// - 图标：左上角小点 = 内存/磁盘告警（红=严重 橙=吃紧），右上角小点 = 回归状态，底部细条 = 回归进度
// - 文件分工：RegressBar.swift（界面与应用）、SystemMetrics.swift（内存/磁盘/真实内存/I/O）、TestWho.swift（谁在跑测试）
// - 点击图标：立刻打开面板。无论怎么打开，鼠标一离开（图标/面板可见区/两者之间的连接带）就立刻收起，无动画；右键：菜单
// - 悬停判断不依赖 NSTrackingArea（它在状态栏按钮上不可靠），而是每 0.05s 直接读鼠标位置，见 hoverStep / hoverRegionContains
// - CPU/内存/进程由本进程自己采样；回归进度读 status.json（可选，路径见 ~/.config/regressbar/config.json）
//
// 调试参数：
//   --dump                 采样一次，把解析结果打印成文本后退出（无界面，用于验证采样与状态解析）
//   --snapshot <目录>      把面板与菜单栏图标渲染成 PNG 写到目录后退出（无需屏幕录制权限）
//   --status <文件>        指定回归状态文件（默认见 defaultStatusPath）
//   --open                 启动即打开面板并保持不收起（仅用于调试/截图）
//   --selftest             悬停状态机 + 健康度/应用归并/I/O 速率 + 启动者归因 的确定性自测（不涉及真实鼠标/系统状态），通过返回 0

import SwiftUI
import AppKit
import Charts
import Darwin

// 可选配置：~/.config/regressbar/config.json
//   {"statusPath": "...", "runsPath": "...", "externalDrive": {"name": "MyDisk", "dependents": ["模型缓存"]}, "forbiddenHosts": ["192.0.2.1"]}
// 缺省：不配置就没有测试面板内容、不显示外置盘行、不禁止任何探测主机。
struct AppConfig {
    var statusPath: String
    var runsPath: String
    var externalDriveName: String?
    var externalDependents: [String]
    var forbiddenHosts: Set<String>
}
func loadAppConfig(path: String = NSString(string: "~/.config/regressbar/config.json").expandingTildeInPath) -> AppConfig {
    let base = NSString(string: "~/.config/regressbar").expandingTildeInPath
    var c = AppConfig(statusPath: base + "/live/status.json", runsPath: base + "/runs",
                      externalDriveName: nil, externalDependents: [], forbiddenHosts: [])
    guard let data = FileManager.default.contents(atPath: path),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return c }
    func expand(_ s: String) -> String { NSString(string: s).expandingTildeInPath }
    if let s = root["statusPath"] as? String { c.statusPath = expand(s) }
    if let s = root["runsPath"] as? String { c.runsPath = expand(s) }
    if let d = root["externalDrive"] as? [String: Any], let n = d["name"] as? String, !n.isEmpty {
        c.externalDriveName = n
        c.externalDependents = (d["dependents"] as? [String]) ?? []
    }
    if let h = root["forbiddenHosts"] as? [String] { c.forbiddenHosts = Set(h) }
    return c
}
let appConfig = loadAppConfig()
let defaultStatusPath = appConfig.statusPath
let runsPath = appConfig.runsPath

// MARK: - 回归状态（与 regress.py 的 LiveState 对应）

struct LiveSuite: Codable, Identifiable {
    let name: String
    let module: String
    let features: [String]
    let tier: String
    let weight: Double
    let status: String
    let reason: String?
    let workers: Int?
    let started: Double?
    let seconds: Double?
    let tests: Int?
    let failures: Int?
    let progress: Int?
    var id: String { name }
    var group: String { String(module.split(separator: "/").first ?? Substring(module)) }
}

struct LiveCPU: Codable {
    let ncpu: Int?
    let idle_pct: Double?
    let busy_cores: Double?
    let mem_free_pct: Double?
    let allowance: Double?
    let running_weight: Double?
}

struct LiveStatus: Codable {
    let schema: Int
    let pid: Int32
    let run_id: String
    let run_dir: String
    let tier: String
    let mode: String
    let started: Double
    let state: String
    let updated: Double
    let cpu: LiveCPU?
    let exit_code: Int?
    let suites: [LiveSuite]
}

enum LiveHealth { case none, running, done, interrupted }

func pidAlive(_ pid: Int32) -> Bool {
    if kill(pid, 0) == 0 { return true }
    return errno == EPERM
}

func readLive(path: String, now: Date = Date()) -> (LiveStatus?, LiveHealth) {
    guard let data = FileManager.default.contents(atPath: path),
          let s = try? JSONDecoder().decode(LiveStatus.self, from: data) else { return (nil, .none) }
    switch s.state {
    case "running":
        // 调度周期约 1.5s；超过 15s 没更新或进程已不在 → 视为中断，不再显示 running
        let fresh = now.timeIntervalSince1970 - s.updated < 15
        return (s, fresh && pidAlive(s.pid) ? .running : .interrupted)
    case "done":
        // 完成超过 1 小时的旧结果不再挂在面板上
        if now.timeIntervalSince1970 - s.updated > 3600 { return (nil, .none) }
        return (s, .done)
    default: return (s, .interrupted)
    }
}

// MARK: - 系统采样

struct Sample: Identifiable {
    let t: Date
    let total: Double   // 0...1
    let user: Double
    let sys: Double
    var id: Date { t }
}

final class CPUSampler {
    private var prev: [[UInt32]] = []

    /// 返回 (总占用, 用户, 系统, 每核占用)；第一次调用没有基准，返回全 0
    func sample() -> (Double, Double, Double, [Double]) {
        var count: natural_t = 0
        var info: processor_info_array_t? = nil
        var infoCount: mach_msg_type_number_t = 0
        let r = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount)
        guard r == KERN_SUCCESS, let info else { return (0, 0, 0, []) }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)),
                          vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.size))
        }
        var cur: [[UInt32]] = []
        for i in 0..<Int(count) {
            let b = 4 * i   // CPU_STATE_MAX = 4：user, system, idle, nice
            cur.append([UInt32(bitPattern: info[b]), UInt32(bitPattern: info[b + 1]),
                        UInt32(bitPattern: info[b + 2]), UInt32(bitPattern: info[b + 3])])
        }
        defer { prev = cur }
        guard prev.count == cur.count else { return (0, 0, 0, Array(repeating: 0, count: cur.count)) }
        var perCore: [Double] = []
        var tu = 0.0, ts = 0.0, tt = 0.0
        for i in 0..<cur.count {
            let d = (0..<4).map { Double(cur[i][$0] &- prev[i][$0]) }   // 无符号回绕安全
            let total = d.reduce(0, +)
            perCore.append(total > 0 ? (d[0] + d[1] + d[3]) / total : 0)
            tu += d[0] + d[3]; ts += d[1]; tt += total
        }
        guard tt > 0 else { return (0, 0, 0, perCore) }
        return ((tu + ts) / tt, tu / tt, ts / tt, perCore)
    }
}

/// 系统范围的内存空闲百分比（与 memory_pressure 的 "free percentage" 同源）
func memoryFreePercent() -> Int {
    var v: Int32 = 0
    var size = MemoryLayout<Int32>.size
    return sysctlbyname("kern.memorystatus_level", &v, &size, nil, 0) == 0 ? Int(v) : -1
}

enum Category: String {
    case test = "测试", web = "前端", python = "Python", ide = "IDE/AI", browser = "浏览器", system = "系统", other = "其它"
    var label: String {
        switch self {
        case .test: return tr("测试", "Test")
        case .web: return tr("前端", "Frontend")
        case .python: return "Python"
        case .ide: return "IDE/AI"
        case .browser: return tr("浏览器", "Browser")
        case .system: return tr("系统", "System")
        case .other: return tr("其它", "Other")
        }
    }
    var symbol: String {
        switch self {
        case .test: return "checkmark.seal.fill"
        case .web: return "globe"
        case .python: return "chevron.left.forwardslash.chevron.right"
        case .ide: return "hammer.fill"
        case .browser: return "safari"
        case .system: return "gearshape.fill"
        case .other: return "app.fill"
        }
    }
    var color: Color {
        switch self {
        case .test: return .blue
        case .web: return .teal
        case .python: return .indigo
        case .ide: return .purple
        case .browser: return .orange
        case .system: return .gray
        case .other: return .secondary
        }
    }
}

struct ProcInfo: Identifiable {
    let id: Int32
    let cores: Double
    let label: String
    let category: Category
}

/// 把一条完整命令行归类并生成可读标签（回答“机器现在在做什么工作”）
func classify(_ cmd: String) -> (String, Category) {
    let lower = cmd.lowercased()
    var exe = cmd
    if let r = cmd.range(of: ".app/Contents/MacOS/") {
        exe = String(cmd[r.upperBound...])
        if let sp = exe.range(of: " --") { exe = String(exe[..<sp.lowerBound]) }
    } else {
        exe = String(cmd.split(separator: " ", maxSplits: 1).first ?? "")
        exe = (exe as NSString).lastPathComponent
    }
    func firstArg(after flag: String) -> String? {
        let parts = cmd.split(separator: " ").map(String.init)
        guard let i = parts.firstIndex(of: flag), i + 1 < parts.count else { return nil }
        return parts[i + 1]
    }
    if lower.contains("pytest") {
        let target = cmd.split(separator: " ").first(where: { $0.hasPrefix("tests") || $0.hasSuffix(".py") && $0.contains("test") })
        return ("pytest " + (target.map(String.init) ?? ""), .test)
    }
    if lower.contains("vitest") { return ("vitest", .test) }
    if lower.range(of: #"(^|[ /])tsc( |$)"#, options: .regularExpression) != nil { return (tr("tsc 类型检查", "tsc type check"), .test) }
    if lower.contains("regress.py") || lower.contains("verify-all.sh") { return (tr("regress 调度器", "regress scheduler"), .test) }
    if exe.lowercased().hasPrefix("python") {
        if let m = firstArg(after: "-m") { return ("python -m " + m, .python) }
        if let s = cmd.split(separator: " ").first(where: { $0.hasSuffix(".py") }) {
            return ("python " + (String(s) as NSString).lastPathComponent, .python)
        }
        return ("python", .python)
    }
    if ["node", "esbuild", "pnpm", "npm", "vite"].contains(exe.lowercased()) {
        for k in ["vite", "next", "webpack", "eslint", "prettier"] where lower.contains(k) { return ("node · " + k, .web) }
        return ("node", .web)
    }
    for k in ["Code Helper", "Cursor", "Xcode", "claude", "codex", "Electron"] where exe.contains(k) { return (exe, .ide) }
    for k in ["Chrome", "Safari", "Firefox", "Arc", "Edge", "WebKit"] where exe.contains(k) { return (exe, .browser) }
    for k in ["kernel_task", "WindowServer", "mds", "mdworker", "fseventsd", "launchd", "coreaudiod", "trustd", "syspolicyd", "Spotlight", "backupd"]
    where exe.hasPrefix(k) { return (exe, .system) }
    return (exe.isEmpty ? "?" : exe, .other)
}

func topProcesses(limit: Int = 7) -> [ProcInfo] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/ps")
    p.arguments = ["-Ao", "pid=,pcpu=,rss=,command=", "-r"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return [] }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let me = getpid()
    var out: [ProcInfo] = []
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n").prefix(60) {
        let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
        guard f.count == 4, let pid = Int32(f[0]), let pcpu = Double(f[1]), pcpu >= 1.0, pid != me else { continue }
        let cmd = f[3].trimmingCharacters(in: .whitespaces)
        if cmd.hasPrefix("/bin/ps") { continue }
        let (label, cat) = classify(cmd)
        out.append(ProcInfo(id: pid, cores: pcpu / 100.0, label: String(label.prefix(44)), category: cat))
        if out.count >= limit { break }
    }
    return out
}

// MARK: - 模型

final class Model: ObservableObject {
    @Published var history: [Sample] = []
    @Published var perCore: [Double] = []
    @Published var memFree: Int = -1
    @Published var mem = MemoryStatus()
    @Published var sensors = SensorStatus()
    @Published var vitals = VitalsStatus()
    @Published var layout = loadPanelLayout()
    @Published var editingLayout = false
    var layoutChangedAt = Date.distantPast
    @Published var cpuTemp: [TempSample] = []      // CPU 温度趋势（约 3s 一个样本，保留约 20 分钟）
    @Published var drive = ExternalDrive()
    @Published var net = NetworkStatus()
    @Published var netRateHistory: [Double] = []     // 物理网卡总速率 B/s，供菜单栏“速率”模式画走势
    @Published var snap = ProcSnapshot()
    @Published var who: [WhoGroup] = []
    @Published var whoTotal = 0
    @Published var procs: [ProcInfo] = []
    let physicalMemory: UInt64
    @Published var live: LiveStatus? = nil
    @Published var health: LiveHealth = .none
    let ncpu: Int
    init(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
         ncpu: Int = ProcessInfo.processInfo.activeProcessorCount) {
        self.physicalMemory = physicalMemory
        self.ncpu = ncpu
    }
    var current: Sample? { history.last }

    func push(_ s: Sample, perCore: [Double]) {
        history.append(s)
        if history.count > 90 { history.removeFirst(history.count - 90) }
        self.perCore = perCore
    }
}

// MARK: - 面板视图

func fmtDuration(_ s: Double) -> String {
    let t = Int(max(0, s))
    return t >= 3600 ? String(format: "%dh%02dm", t / 3600, t % 3600 / 60)
         : t >= 60 ? String(format: "%dm%02ds", t / 60, t % 60) : "\(t)s"
}

/// 截图渲染时为 true：ImageRenderer 画不了按钮，截图里把它们藏起来
var snapshotRendering = false

struct PopoverView: View {
    @ObservedObject var m: Model
    var now: Date = Date()

    var body: some View {
        let cols = m.editingLayout ? [0, 1, 2] : (m.layout.visibleColumns.isEmpty ? [0] : m.layout.visibleColumns)
        return VStack(alignment: .leading, spacing: 10) {
            if m.editingLayout {
                if snapshotRendering {
                    layoutEditor
                } else {
                    ScrollView(.vertical) { layoutEditor }
                        .frame(maxHeight: Self.maxColumnsHeight, alignment: .top)
                }
            } else {
                if snapshotRendering {
                    panelColumns(cols)
                } else {
                    panelColumns(cols)
                }
            }
            HStack {
                Text(m.editingLayout ? tr("拖动调整位置（可拖到别的栏）· 点眼睛显示/隐藏", "Drag to reorder (across columns) · click the eye to show/hide") : tr("悬停或点击打开 · 鼠标移开自动收起 · 右键菜单", "Hover or click to open · closes when the mouse leaves · right-click for menu"))
                    .font(.caption2).foregroundStyle(.tertiary)
                Spacer()
                if m.editingLayout {
                    Button(tr("恢复默认", "Reset to default")) { m.layout = .factory; savePanelLayout(m.layout) }.buttonStyle(.link).font(.caption)
                }
                if !snapshotRendering { Button(m.editingLayout ? tr("完成", "Done") : tr("自定义布局", "Customize layout")) { m.layoutChangedAt = Date(); m.editingLayout.toggle() }.buttonStyle(.link).font(.caption) }
            }
        }
        .padding(14)
        .frame(width: Self.width(columns: cols.count))
    }

    func panelColumns(_ cols: [Int]) -> some View {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(Array(cols.enumerated()), id: \.element) { i, c in
                        if i > 0 { Divider() }
                        if snapshotRendering {
                            panelColumn(c)
                        } else {
                            ScrollView(.vertical) { panelColumn(c) }
                                .frame(width: Self.colWidth)
                                .frame(maxHeight: Self.maxColumnsHeight, alignment: .topLeading)
                        }
                    }
                }
    }

    func panelColumn(_ c: Int) -> some View {
                        VStack(alignment: .leading, spacing: 12) {
                            let items = m.layout.visible(column: c)
                            ForEach(Array(items.enumerated()), id: \.element.rawValue) { j, sec in
                                if j > 0 { Divider() }
                                sectionView(sec)
                            }
                            if items.isEmpty { Text(tr("这一栏没有内容", "Nothing in this column")).font(.caption).foregroundStyle(.secondary) }
                        }.frame(width: Self.colWidth, alignment: .topLeading)
    }

    @ViewBuilder func sectionView(_ s: PanelSection) -> some View {
        switch s {
        case .cpu: cpuSection
        case .mem: memSection
        case .vitals: vitalsSection
        case .sensor: sensorSection
        case .hog: hogSection
        case .test: testSection
        case .who: whoSection
        case .proc: procSection
        case .io: ioSection
        case .net: NetworkSidebar(m: m)                 // 网络：见 NetworkView.swift
        }
    }

    /// n 栏、每栏 370pt：n×370 + (n-1) 条分隔线与两侧 14pt 间距 + 2×14 内边距；三栏 = 1196pt。
    static let colWidth: CGFloat = 370
    static func width(columns n: Int) -> CGFloat { colWidth * CGFloat(n) + CGFloat(max(0, n - 1)) * 29 + 28 }
    static let panelWidth: CGFloat = width(columns: 3)

    /// 按鼠标所在屏幕限制高度；截图不使用 ScrollView，以支持 ImageRenderer。
    static var maxColumnsHeight: CGFloat {
        let screenH = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame.height ?? 900
        return max(300, screenH - 140)
    }

    // ---- 自定义布局：三栏，拖动板块换位置/换栏，眼睛控制显示 ----
    var layoutEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 18) {                                                        // 界面语言 / 外观
                HStack(spacing: 6) {
                    Text(tr("语言", "Language")).font(.caption)
                    Picker("", selection: Binding(get: { uiLanguage }, set: { uiLanguage = $0; m.objectWillChange.send() })) {
                        ForEach(AppLanguage.allCases, id: \.self) { Text($0.label).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 230)
                }
                HStack(spacing: 6) {
                    Text(tr("外观", "Appearance")).font(.caption)
                    Picker("", selection: Binding(get: { uiAppearance }, set: { uiAppearance = $0; m.objectWillChange.send() })) {
                        ForEach(AppAppearance.allCases, id: \.self) { Text($0.label).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 230)
                }
                Spacer()
            }
            layoutColumns
        }
    }

    var layoutColumns: some View {
        HStack(alignment: .top, spacing: 14) {
            ForEach(0..<3, id: \.self) { c in
                VStack(alignment: .leading, spacing: 6) {
                    Text(tr("第 \(c + 1) 栏", "Column \(c + 1)")).font(.caption).foregroundStyle(.secondary)
                    ForEach(m.layout.columns[c], id: \.self) { id in
                        if let sec = PanelSection(rawValue: id) { layoutRow(sec, column: c) }
                    }
                    Color.clear.frame(maxWidth: .infinity, minHeight: 40)          // 栏尾落点
                        .contentShape(Rectangle())
                        .dropDestination(for: String.self) { ids, _ in
                            guard let id = ids.first else { return false }
                            m.layout = m.layout.moving(id, toColumn: c, before: nil); savePanelLayout(m.layout); return true
                        }
                }
                .frame(width: Self.colWidth, alignment: .topLeading)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
            }
        }
    }

    func layoutRow(_ sec: PanelSection, column c: Int) -> some View {
        let hidden = m.layout.hidden.contains(sec.rawValue)
        return HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.secondary)
            Text(sec.title).font(.system(size: 13)).lineLimit(1).opacity(hidden ? 0.4 : 1)
            Spacer()
            Button { m.layout = m.layout.toggled(sec.rawValue); savePanelLayout(m.layout) } label: {
                Image(systemName: hidden ? "eye.slash" : "eye")
            }.buttonStyle(.plain).foregroundStyle(hidden ? Color.secondary : Color.accentColor)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
        .draggable(sec.rawValue)
        .dropDestination(for: String.self) { ids, _ in                              // 拖到某一项上 = 插到它前面
            guard let id = ids.first else { return false }
            m.layout = m.layout.moving(id, toColumn: c, before: sec.rawValue); savePanelLayout(m.layout); return true
        }
    }

    // ---- 系统吞吐 ----
    var vitalsSection: some View {
        let v = m.vitals
        func rate(_ x: Double?) -> String { x.map { fmtRate($0) } ?? "--" }
        func pages(_ x: Double?) -> String { x.map { String(format: tr("%.0f 页/s", "%.0f pg/s"), $0) } ?? "--" }
        let pColor: Color = v.paging == .thrashing ? .red : v.paging == .busy ? .orange : .secondary
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(tr("系统吞吐", "System throughput")).font(.headline)
                switch v.paging {
                case .thrashing: chip(tr("换页抖动", "Thrashing"), .red)
                case .busy: chip(tr("换页较多", "Heavy paging"), .orange)
                case .calm: EmptyView()
                }
                Spacer()
            }
            HStack {
                Text(tr("磁盘读 \(rate(v.diskRead))", "Disk read \(rate(v.diskRead))"))
                Spacer()
                Text(tr("写 \(rate(v.diskWrite))", "write \(rate(v.diskWrite))"))
            }.font(.caption).monospacedDigit()
            HStack {
                Text(tr("换入 \(pages(v.pageIn))", "Page-in \(pages(v.pageIn))"))
                Spacer()
                Text(tr("换出 \(pages(v.pageOut))", "Page-out \(pages(v.pageOut))"))
            }.font(.caption).monospacedDigit().foregroundStyle(pColor)
            if let g = v.gpuPct {
                meter("GPU", value: Double(g) / 100, text: "\(g)%", color: g >= 90 ? .orange : .green)
            }
            Text(tr("整机口径（含所有进程与系统）；换页持续偏高才是真卡，占用高但不换页通常没事。", "Whole-machine figures (all processes and system). Sustained high paging means real slowness; high usage without paging is usually fine."))
                .font(.caption2).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
        }
    }

    // ---- 内存与磁盘 ----
    func meter(_ label: String, value: Double, text: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.caption).frame(width: 38, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.18))
                    Capsule().fill(color).frame(width: max(4, g.size.width * CGFloat(min(max(value, 0), 1))))
                }
            }.frame(height: 8)
            Text(text).font(.caption).monospacedDigit().frame(width: 168, alignment: .trailing)
        }
    }

    func advice(_ mm: MemoryStatus) -> String {
        var why: [String] = []
        if mm.swapPct >= 70 { why.append(tr("swap 已用 \(Int(mm.swapPct))%", "swap \(Int(mm.swapPct))% used")) }
        if mm.diskTotal > 0 && mm.diskFreeGB < 10 { why.append(String(format: tr("磁盘仅剩 %.1f GB", "only %.1f GB disk left"), mm.diskFreeGB)) }
        if mm.pressure >= 4 { why.append(tr("内存压力严重", "severe memory pressure")) }
        let act = mm.health == .critical ? tr("回归测试已自动限流为串行；先关掉下方内存大户或清理磁盘", "regression tests throttled to serial; close the top memory users below or free up disk") : tr("回归测试并发已封顶 2 核", "regression test concurrency capped at 2 cores")
        return "⚠ " + why.joined(separator: tr("、", ", ")) + tr("：", ": ") + act
    }

    var memSection: some View {
        let mm = m.mem
        let swapColor: Color = mm.swapPct >= 90 ? .red : mm.swapPct >= 70 ? .orange : .green
        let diskColor: Color = mm.diskFreeGB < 2 ? .red : mm.diskFreeGB < 10 ? .orange : .green
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(tr("内存与磁盘", "Memory & Disk")).font(.headline)
                switch mm.health {
                case .critical: chip(tr("严重", "Critical"), .red)
                case .strained: chip(tr("吃紧", "Strained"), .orange)
                case .ok: chip(tr("正常", "OK"), .green)
                }
                Spacer()
                Text(tr("热状态 \(mm.thermalLabel)", "Thermal state \(mm.thermalLabel)")).font(.caption)
                    .foregroundStyle(mm.thermal >= 2 ? Color.red : mm.thermal == 1 ? .orange : .secondary)
            }
            meter("Swap", value: mm.swapPct / 100,
                  text: "\(fmtBytes(mm.swapUsed)) / \(fmtBytes(mm.swapTotal)) · \(Int(mm.swapPct))%", color: swapColor)
            meter(tr("磁盘", "Disk"), value: mm.diskUsedFraction, text: tr("剩余 \(fmtBytes(mm.diskFree))", "\(fmtBytes(mm.diskFree)) free"), color: diskColor)
            HStack {
                Text(tr("压力 \(mm.pressureLabel)", "Pressure \(mm.pressureLabel)"))
                    .foregroundStyle(mm.pressure >= 4 ? Color.red : mm.pressure >= 2 ? .orange : .secondary)
                Text(tr("压缩 \(fmtBytes(mm.compressed))", "Compressed \(fmtBytes(mm.compressed))"))
                Spacer()
                Text(mm.freePercent >= 0 ? tr("空闲 \(mm.freePercent)%", "Free \(mm.freePercent)%") : "")
            }.font(.caption).foregroundStyle(.secondary).monospacedDigit()
            if !m.drive.name.isEmpty { HStack(spacing: 6) {                       // 外置盘：没连上时点名哪些东西暂时不可用
                Image(systemName: m.drive.mounted ? "externaldrive.fill" : "externaldrive.badge.xmark")
                    .foregroundStyle(m.drive.mounted ? Color.green : .red).frame(width: 14)
                Text(driveLine(m.drive)).font(.caption).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(m.drive.mounted ? Color.secondary : .red)
            } }
            if mm.health != .ok {
                Text(advice(mm)).font(.caption).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(mm.health == .critical ? Color.red : .orange)
            }
        }
    }

    // ---- 温度与电池 ----
    var sensorSection: some View {
        let sn = m.sensors
        func deg(_ v: Double?) -> String { v.map { String(format: "%.0f°C", $0) } ?? "--" }
        let lvl = tempLevel(cpuMax: sn.cpuMax)
        let tColor: Color = lvl == .hot ? .red : lvl == .warm ? .orange : .green
        let batColor: Color = (sn.batteryPct ?? 100) <= 10 && !sn.onAC ? .red : (sn.batteryPct ?? 100) <= 20 && !sn.onAC ? .orange : .green
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(tr("温度与电池", "Temperature & Battery")).font(.headline)
                switch lvl {
                case .hot: chip(tr("过热", "Hot"), .red)
                case .warm: chip(tr("偏高", "Warm"), .orange)
                case .ok: if sn.cpuMax != nil { chip(tr("正常", "OK"), .green) }
                }
                Spacer()
            }
            if let cmax = sn.cpuMax {
                HStack(alignment: .firstTextBaseline) {
                    Text(tr("CPU 温度", "CPU temp")).font(.system(size: 12, weight: .medium))
                    Text(deg(cmax)).font(.system(size: 22, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(tColor)
                    Spacer()
                    Text(tr("平均 \(deg(sn.cpuAvg)) · 近 \(max(1, tempSpanMinutes(m.cpuTemp))) 分钟", "Avg \(deg(sn.cpuAvg)) · last \(max(1, tempSpanMinutes(m.cpuTemp))) min"))
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                cpuTempChart(color: tColor)
            } else {
                Text(tr("温度传感器不可用", "Temperature sensors unavailable")).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text("SSD \(deg(sn.ssd))")
                Text(tr("电池 \(deg(sn.batteryTemp))", "Battery \(deg(sn.batteryTemp))"))
                Spacer()
            }.font(.caption).foregroundStyle(.secondary).monospacedDigit()
            if let pct = sn.batteryPct {
                meter(tr("电量", "Charge"), value: Double(pct) / 100,
                      text: "\(pct)% · \(sn.charging ? tr("充电中", "Charging") : sn.onAC ? tr("已接电源", "On AC") : tr("电池供电", "On battery"))", color: batColor)
                HStack {
                    Text(tr("循环 \(sn.cycles.map(String.init) ?? "--") 次", "Cycles \(sn.cycles.map(String.init) ?? "--")"))
                    Text(tr("健康度", "Health") + " \(sn.healthPct.map { "\($0)%" } ?? "--")" + (sn.rawHealthPct.map { tr(" · 实测满充 \($0)%", " · measured full charge \($0)%") } ?? ""))
                    Spacer()
                }.font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }

    /// CPU 温度趋势：面积 = 各传感器最高值，虚线 = 平均值；纵轴贴合数据，小幅变化也看得见；85°C 告警线进入范围时画出。
    func cpuTempChart(color: Color) -> some View {
        let dom = tempChartDomain(m.cpuTemp)
        let ticks = Array(stride(from: dom.lowerBound, through: dom.upperBound, by: 10))
        return Chart {
            ForEach(m.cpuTemp) { s in
                AreaMark(x: .value("t", s.t), yStart: .value("base", dom.lowerBound), yEnd: .value("最高", s.max))
                    .foregroundStyle(color.opacity(0.2))
                LineMark(x: .value("t", s.t), y: .value("最高", s.max), series: .value("s", "max"))
                    .foregroundStyle(color)
                LineMark(x: .value("t", s.t), y: .value("平均", s.avg), series: .value("s", "avg"))
                    .foregroundStyle(Color.secondary.opacity(0.7)).lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 2]))
            }
            if dom.contains(85) {
                RuleMark(y: .value("偏高", 85)).foregroundStyle(Color.orange.opacity(0.6)).lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
        }
        .chartYScale(domain: dom)
        .chartYAxis { AxisMarks(values: ticks) { v in AxisGridLine(); AxisValueLabel { if let d = v.as(Double.self) { Text("\(Int(d))°") } } } }
        .chartXAxis(.hidden)
        .frame(height: 64)
    }

    // ---- 内存大户（按应用聚合的真实占用）----
    var hogSection: some View {
        let top = Array(m.snap.mem.prefix(6))
        let maxFP = Double(max(top.first?.footprint ?? 1, 1))
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(tr("内存大户", "Top memory users")).font(.headline)
                Text(tr("真实占用，含压缩/换出", "Actual usage incl. compressed/swapped")).font(.caption2).foregroundStyle(.tertiary)
                Spacer()
                Text(tr("合计 \(fmtBytes(m.snap.totalFootprint)) / 物理 \(fmtBytes(m.physicalMemory))", "Total \(fmtBytes(m.snap.totalFootprint)) / physical \(fmtBytes(m.physicalMemory))"))
                    .font(.caption).monospacedDigit()
                    .foregroundStyle(m.snap.totalFootprint > m.physicalMemory ? Color.orange : .secondary)
            }
            if top.isEmpty { Text(tr("采样中…", "Sampling…")).font(.caption).foregroundStyle(.secondary) }
            ForEach(top) { a in
                VStack(alignment: .leading, spacing: 1) {
                    HStack {
                        Text(a.name).font(.system(size: 12)).lineLimit(1)
                        if a.count > 1 { Text(tr("\(a.count) 个进程", "\(a.count) processes")).font(.caption2).foregroundStyle(.secondary) }   // 是 OS 进程数，不是标签页数
                        Spacer()
                        Text(fmtBytes(a.footprint)).font(.caption).monospacedDigit()
                    }
                    GeometryReader { g in
                        Capsule().fill(Color.purple.opacity(0.55)).frame(width: max(2, g.size.width * CGFloat(Double(a.footprint) / maxFP)))
                    }.frame(height: 3)
                }
            }
            if m.snap.readable > 0 {
                Text(tr("可读 \(m.snap.readable) 个进程，另有 \(m.snap.denied) 个系统进程无权限读取", "\(m.snap.readable) processes readable; \(m.snap.denied) system processes not permitted"))
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }

    // ---- 磁盘 I/O ----
    var ioSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(tr("磁盘 I/O", "Disk I/O")).font(.headline)
            if m.snap.ioNow.isEmpty {
                Text(tr("当前没有明显的磁盘读写", "No significant disk activity")).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(m.snap.ioNow.prefix(4)) { a in
                HStack {
                    Text(a.name).font(.system(size: 12)).lineLimit(1)
                    Spacer()
                    Text(tr("读 \(fmtRate(a.readRate)) · 写 \(fmtRate(a.writeRate))", "Read \(fmtRate(a.readRate)) · Write \(fmtRate(a.writeRate))"))
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if !m.snap.ioCum.isEmpty {
                Text(tr("累计写入最多（自进程启动）：", "Most written since process start: ") + m.snap.ioCum.map { "\($0.name) \(fmtBytes($0.cumWrite))" }.joined(separator: " · "))
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // ---- 谁在跑测试 ----
    var whoSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(tr("谁在跑测试", "Who's running tests")).font(.headline)
                Spacer()
                if m.whoTotal > 0 { Text(tr("\(m.whoTotal) 个进程", "\(m.whoTotal) processes")).font(.caption).foregroundStyle(.secondary) }
            }
            if m.who.isEmpty { Text(tr("当前没有测试进程", "No test processes")).font(.caption).foregroundStyle(.secondary) }
            ForEach(m.who) { g in
                let mine = ((g.who.hasPrefix("回归调度器") || g.who.contains("regress.py")) || g.who.contains("regress.py"))
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Image(systemName: mine ? "checkmark.seal.fill" : "person.crop.circle")
                            .foregroundStyle(mine ? Color.blue : .indigo).frame(width: 14)
                        Text(g.who).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        Spacer()
                        Text(String(format: "CPU %.0f%%", g.cpu)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                    ForEach(g.items) { it in
                        Text(tr("\(it.label) · \(it.cwd) · 已跑 \(it.elapsed)", "\(it.label) · \(it.cwd) · running \(it.elapsed)"))
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1).padding(.leading, 20)
                    }
                }
            }
        }
    }

    // ---- CPU ----
    var cpuSection: some View {
        let cur = m.current
        let total = cur?.total ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("CPU").font(.headline)
                Text("\(Int(total * 100))%")
                    .font(.system(size: 28, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(loadColor(total))
                Spacer()
                Text(String(format: tr("%.1f / %d 核忙碌", "%.1f / %d cores busy"), total * Double(m.ncpu), m.ncpu))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Chart(m.history) { s in
                AreaMark(x: .value("t", s.t), y: .value("CPU", s.total * 100))
                    .foregroundStyle(loadColor(total).opacity(0.25))
                LineMark(x: .value("t", s.t), y: .value("CPU", s.total * 100))
                    .foregroundStyle(loadColor(total))
            }
            .chartYScale(domain: 0...100)
            .chartYAxis { AxisMarks(values: [0, 50, 100]) { AxisGridLine(); AxisValueLabel() } }
            .chartXAxis(.hidden)
            .frame(height: 70)

            HStack(spacing: 3) {
                ForEach(Array(m.perCore.enumerated()), id: \.offset) { _, v in
                    ZStack(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: 2).fill(Color.secondary.opacity(0.15))
                        RoundedRectangle(cornerRadius: 2).fill(loadColor(v)).frame(height: max(2, 26 * v))
                    }.frame(height: 26)
                }
            }
            HStack {
                Text(tr("用户 \(Int((cur?.user ?? 0) * 100))%", "User \(Int((cur?.user ?? 0) * 100))%")).foregroundStyle(.secondary)
                Text(tr("系统 \(Int((cur?.sys ?? 0) * 100))%", "System \(Int((cur?.sys ?? 0) * 100))%")).foregroundStyle((cur?.sys ?? 0) > 0.3 ? Color.orange : .secondary)
                Spacer()
                Text(m.memFree >= 0 ? tr("内存空闲 \(m.memFree)%", "Memory free \(m.memFree)%") : tr("内存 --", "Memory --"))
                    .foregroundStyle(m.memFree >= 0 && m.memFree < 20 ? Color.red : .secondary)
            }.font(.caption).monospacedDigit()
        }
    }

    // ---- 回归测试 ----
    var testSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(tr("回归测试", "Regression tests")).font(.headline)
                healthChip
                Spacer()
                if let l = m.live, m.health == .running {
                    Text(String(format: tr("额度 %.1f 核 · 已用 %@", "Quota %.1f cores · used %@"), l.cpu?.allowance ?? 0, fmtDuration(now.timeIntervalSince1970 - l.started)))
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            if let l = m.live {
                Text("\(l.run_id) · \(l.tier) · \(l.mode)").font(.caption2).foregroundStyle(.secondary)
                let groups = Dictionary(grouping: l.suites, by: { $0.group })
                // 正在跑的分组排最前，其次排队中的，已结束/被阻断的最后——你最先想看的是“现在在做什么”
                let order = groups.keys.sorted { a, b in
                    func rank(_ g: String) -> Int {
                        let st = (groups[g] ?? []).map { $0.status }
                        return st.contains("running") ? 0 : st.contains("queued") ? 1 : 2
                    }
                    return (rank(a), a) < (rank(b), b)
                }
                ForEach(order, id: \.self) { g in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(g).font(.caption.bold()).foregroundStyle(.secondary)
                        ForEach(groups[g] ?? []) { s in suiteRow(s) }
                    }
                }
            } else {
                Text(tr("没有测试在跑。把测试进度写到 status.json 即可显示（见 README）", "No tests running. Write test progress to status.json to show it here (see README)"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder var healthChip: some View {
        switch m.health {
        case .running: chip(tr("运行中", "Running"), .blue)
        case .done:
            let bad = (m.live?.suites ?? []).contains { $0.status == "FAIL" || $0.status == "TIMEOUT" }
            chip(bad ? tr("有失败", "Failures") : tr("已完成", "Done"), bad ? .red : .green)
        case .interrupted: chip(tr("已中断", "Interrupted"), .orange)
        case .none: EmptyView()
        }
    }

    func chip(_ t: String, _ c: Color) -> some View {
        Text(t).font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 1)
            .background(c.opacity(0.18)).foregroundStyle(c).clipShape(Capsule())
    }

    func suiteRow(_ s: LiveSuite) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: icon(s.status)).foregroundStyle(color(s.status)).frame(width: 14)
                Text(s.module).font(.system(size: 12, weight: .medium))
                Spacer()
                Text(detail(s)).font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
            }
            if s.status == "running" { bar(progress: s.progress) }
        }.help(s.reason ?? "")
    }

    /// 纯 SwiftUI 进度条：不依赖 AppKit 控件，弹窗与离屏渲染都能正常显示。
    /// progress 为 nil（vitest 等没有百分比的 suite）时画一条整条的淡色“进行中”条。
    func bar(progress: Int?) -> some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.18))
                Capsule().fill(Color.blue.opacity(progress == nil ? 0.35 : 0.9))
                    .frame(width: g.size.width * CGFloat(progress ?? 100) / 100)
            }
        }.frame(height: 4)
    }

    func detail(_ s: LiveSuite) -> String {
        switch s.status {
        case "running":
            let el = s.started.map { fmtDuration(now.timeIntervalSince1970 - $0) } ?? ""
            return "\(s.progress.map { "\($0)% " } ?? "")\(el) ×\(s.workers ?? 1)"
        case "PASS": return "\(s.tests.map { tr("\($0) 用例 · ", "\($0) cases · ") } ?? "")\(fmtDuration(s.seconds ?? 0))"
        case "FAIL": return tr("\(s.failures ?? 0)/\(s.tests ?? 0) 失败 · \(fmtDuration(s.seconds ?? 0))", "\(s.failures ?? 0)/\(s.tests ?? 0) failed · \(fmtDuration(s.seconds ?? 0))")
        case "BLOCKED": return String((s.reason ?? tr("阻断", "Blocked")).prefix(26))
        case "queued": return tr("排队", "Queued")
        default: return s.status
        }
    }
    func icon(_ st: String) -> String {
        switch st {
        case "running": return "arrow.triangle.2.circlepath"
        case "PASS": return "checkmark.circle.fill"
        case "FAIL", "TIMEOUT": return "xmark.circle.fill"
        case "BLOCKED", "EMPTY": return "exclamationmark.triangle.fill"
        default: return "circle.dashed"
        }
    }
    func color(_ st: String) -> Color {
        switch st {
        case "running": return .blue
        case "PASS": return .green
        case "FAIL", "TIMEOUT": return .red
        case "BLOCKED", "EMPTY": return .orange
        default: return .secondary
        }
    }

    // ---- 正在做什么 ----
    var procSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(tr("正在做什么", "What's running")).font(.headline)
            if m.procs.isEmpty {
                Text(tr("没有明显占用 CPU 的进程", "No process using significant CPU")).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(m.procs) { p in
                HStack(spacing: 6) {
                    Image(systemName: p.category.symbol).foregroundStyle(p.category.color).frame(width: 14)
                    Text(p.label).font(.system(size: 12)).lineLimit(1)
                    Text(p.category.label).font(.caption2).padding(.horizontal, 4)
                        .background(p.category.color.opacity(0.15)).clipShape(Capsule())
                    Spacer()
                    Text(String(format: tr("%.1f 核", "%.1f cores"), p.cores)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
        }
    }
}

func loadColor(_ v: Double) -> Color { v > 0.85 ? .red : v > 0.6 ? .orange : .green }

// MARK: - 菜单栏图标

/// 菜单栏网络那一段的走势线（w×16）：数据拉满整个框（样本少时也不在左边留空），延迟模式画折线、丢掉的那次画红色竖线，
/// 速率模式画总速率折线。颜色跟总体状况走：正常 = 跟随菜单栏文字色，受影响 = 橙，断网 = 红。
func netSparkline(_ n: NetBarReading, width: CGFloat) -> NSImage {
    let size = NSSize(width: width, height: 16)
    return NSImage(size: size, flipped: false) { _ in
        let vs = Array(n.values.suffix(26))
        guard vs.count >= 2 else { return true }
        let ok = vs.compactMap { $0 }
        let hi = n.isRate ? max((ok.max() ?? 0) * 1.1, 50 * 1024) : max(60, (ok.max() ?? 0) * 1.1)
        let w = size.width, h = size.height
        func x(_ i: Int) -> CGFloat { CGFloat(i) / CGFloat(vs.count - 1) * w }
        let color: NSColor = n.health == .down ? .systemRed : n.health == .degraded ? .systemOrange : .labelColor
        let line = NSBezierPath(); line.lineWidth = 1.2; line.lineJoinStyle = .round
        var open = false
        for (i, v) in vs.enumerated() {
            guard let v else { open = false; continue }
            let pt = NSPoint(x: x(i), y: 1 + CGFloat(v / hi) * (h - 2))
            if open { line.line(to: pt) } else { line.move(to: pt); open = true }
        }
        color.setStroke(); line.stroke()
        let lost = NSBezierPath(); lost.lineWidth = 1.2
        for (i, v) in vs.enumerated() where v == nil { lost.move(to: NSPoint(x: x(i), y: 0)); lost.line(to: NSPoint(x: x(i), y: h)) }
        NSColor.systemRed.setStroke(); lost.stroke()
        return true
    }
}

/// 菜单栏图标：CPU 走势 + 百分比 + （可选）网络走势 + 数字，整个画成一张图，标题留空。
/// 文字宽度按实际内容量（再向上取整到 2pt，数字位数变化时图标宽度只小幅跳动），不留固定空位——
/// 上一版固定留了宽空位，CPU 数字和网络走势之间空出一大截、白白占菜单栏。
/// 网络那一段显示时，网络告警点就不再画（颜色已经体现在那一段里）。
func statusImage(cpu: [Double], cpuPct: Int, dot: NSColor?, progress: Double?, alarm: NSColor?,
                 net: NetBarReading?, netDot: NSColor?) -> NSImage {
    let cpuImg = sparkline(cpu, dot: dot, progress: progress, alarm: alarm, net: net == nil ? netDot : nil)
    let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    let cpuText = NSAttributedString(string: String(format: "%2d%%", cpuPct), attributes: [.font: font, .foregroundColor: NSColor.labelColor])
    let cpuTextW = ceil(cpuText.size().width / 2) * 2
    var netText: NSAttributedString? = nil
    if let n = net {
        let c: NSColor = n.health == .down ? .systemRed : n.health == .degraded ? .systemOrange : .labelColor
        netText = NSAttributedString(string: n.text, attributes: [.font: font, .foregroundColor: c])
    }
    let netTextW = netText.map { ceil($0.size().width / 2) * 2 } ?? 0
    let sparkW: CGFloat = (net?.showSpark ?? false) ? 22 : 0
    let sep: CGFloat = 6
    let netW: CGFloat = net == nil ? 0 : sep + (sparkW > 0 ? sparkW + 2 : 0) + netTextW
    let w: CGFloat = 30 + 3 + cpuTextW + netW, h: CGFloat = 16
    let img = NSImage(size: NSSize(width: w, height: h), flipped: false) { _ in
        cpuImg.draw(in: NSRect(x: 0, y: 0, width: 30, height: h))
        let ty = (h - cpuText.size().height) / 2
        cpuText.draw(at: NSPoint(x: 33, y: ty))
        if let n = net, let nt = netText {
            var x0 = 33 + cpuTextW + sep
            if sparkW > 0 { netSparkline(n, width: sparkW).draw(in: NSRect(x: x0, y: 0, width: sparkW, height: h)); x0 += sparkW + 2 }
            nt.draw(at: NSPoint(x: x0, y: ty))
        }
        return true
    }
    img.isTemplate = false
    return img
}

/// progress：回归进度 0...1。非 nil 时在图标底部画一条细进度条（不占用额外的菜单栏宽度）。
/// alarm：内存/磁盘告警色（红=严重 橙=吃紧），画在左上角；dot（回归状态）在右上角；
/// net：网络告警色（红=断网 橙=受影响，正常时不画），画在右下角、进度条上方。
func sparkline(_ values: [Double], dot: NSColor?, progress: Double? = nil, alarm: NSColor? = nil, net: NSColor? = nil) -> NSImage {
    let n = 26
    let v = Array((Array(repeating: 0.0, count: max(0, n - values.count)) + values).suffix(n))
    let size = NSSize(width: 30, height: 16)
    let img = NSImage(size: size, flipped: false) { _ in
        let last = v.last ?? 0
        let c: NSColor = last > 0.85 ? .systemRed : last > 0.6 ? .systemOrange : .labelColor
        let w = size.width, h = size.height
        let base: CGFloat = progress == nil ? 0 : 4          // 有进度条时，走势线整体上移 4px
        let pts = v.enumerated().map { NSPoint(x: CGFloat($0.offset) / CGFloat(n - 1) * w, y: base + 1 + CGFloat($0.element) * (h - base - 2)) }
        let area = NSBezierPath()
        area.move(to: NSPoint(x: 0, y: base))
        pts.forEach { area.line(to: $0) }
        area.line(to: NSPoint(x: w, y: base)); area.close()
        c.withAlphaComponent(0.22).setFill(); area.fill()
        let line = NSBezierPath()
        line.lineWidth = 1.2; line.lineJoinStyle = .round
        line.move(to: pts[0]); pts.dropFirst().forEach { line.line(to: $0) }
        c.setStroke(); line.stroke()
        if let pr = progress {
            NSColor.labelColor.withAlphaComponent(0.18).setFill()
            NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: w, height: 2), xRadius: 1, yRadius: 1).fill()
            NSColor.systemBlue.setFill()
            NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: max(2, w * CGFloat(pr)), height: 2), xRadius: 1, yRadius: 1).fill()
        }
        if let d = dot {
            let r = NSRect(x: w - 6, y: h - 6, width: 6, height: 6)
            d.setFill(); NSBezierPath(ovalIn: r).fill()
        }
        if let a = alarm {
            let r = NSRect(x: 0, y: h - 6, width: 6, height: 6)
            a.setFill(); NSBezierPath(ovalIn: r).fill()
        }
        if let nc = net {
            let r = NSRect(x: w - 5, y: 2, width: 5, height: 5)
            nc.setFill(); NSBezierPath(ovalIn: r).fill()
        }
        return true
    }
    img.isTemplate = false
    return img
}

// MARK: - 悬停状态机（纯函数，便于无界面自测）

struct HoverState {
    var enterAt: Date? = nil   // 鼠标进入图标的时刻
    var leftAt: Date? = nil    // 鼠标离开（图标+面板）整体区域的时刻
}
enum HoverAction: Equatable { case none, show, close }

/// 每个轮询周期调用一次。
/// - inButton：鼠标在图标上；inRegion：鼠标在 图标∪面板（含两者之间的缝隙）内；shown：面板已显示
/// - 未显示：鼠标在图标上停留满 showDelay → 弹出；鼠标移开则重新计时
/// - 已显示：鼠标在整体区域内 → 保持；离开 → 立刻收起（closeDelay 默认 0；面板约 1196×690pt，留着会遮挡下面的窗口）
func hoverStep(_ s: inout HoverState, now: Date, inButton: Bool, inRegion: Bool, shown: Bool,
               keepOpen: Bool = false, showDelay: TimeInterval = 0.12, closeDelay: TimeInterval = 0) -> HoverAction {
    if !shown {
        s.leftAt = nil
        guard inButton else { s.enterAt = nil; return .none }
        if s.enterAt == nil { s.enterAt = now }
        return now.timeIntervalSince(s.enterAt!) >= showDelay ? .show : .none
    }
    s.enterAt = nil
    if keepOpen || inRegion { s.leftAt = nil; return .none }
    if s.leftAt == nil { s.leftAt = now }
    if now.timeIntervalSince(s.leftAt!) >= closeDelay { s.leftAt = nil; return .close }
    return .none
}

/// 图标是否真的显示在某块屏幕的菜单栏里。不能用 “x ≥ 0” 判断：副屏摆在主屏左边（或下边）时全局坐标本来就是负的。
/// 被菜单栏管理器挤出去的图标不在任何一块屏幕的顶部菜单栏带里（中心点不在屏幕内，或不贴着该屏顶边）。
func statusButtonVisible(_ r: NSRect, screens: [NSRect]) -> Bool {
    let c = NSPoint(x: r.midX, y: r.midY)
    return screens.contains { s in s.contains(c) && r.maxY >= s.maxY - 60 }
}

/// 悬停区域 = 图标 ∪ 面板可见内容区 ∪ 图标正下方到面板顶边的“连接带”（比图标宽一圈，容许斜着往下移）。
/// 坐标是屏幕坐标（原点在左下，y 向上），所以面板在图标“下方”意味着 panel.maxY ≤ button.minY。
/// 注意：不能用“图标与面板的外接矩形”，那会把菜单栏上图标左边的一大片也算成区域内。
func hoverRegionContains(_ p: NSPoint, button: NSRect, panel: NSRect?) -> Bool {
    if button.insetBy(dx: -2, dy: -2).contains(p) { return true }
    guard let panel else { return false }
    if panel.insetBy(dx: -1, dy: -1).contains(p) { return true }
    let gapHeight = button.minY - panel.maxY
    guard gapHeight > 0 else { return false }
    let strip = NSRect(x: button.minX - 24, y: panel.maxY, width: button.width + 48, height: gapHeight)
    return strip.contains(p)
}

func runHoverSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ cond: Bool) { if !cond { print("FAIL  \(name)"); ok = false } else { print("ok    \(name)") } }
    let t0 = Date(timeIntervalSince1970: 1000)
    func at(_ dt: Double) -> Date { t0.addingTimeInterval(dt) }

    // —— 弹出 ——
    var s = HoverState()
    check("鼠标刚进入图标：延迟内不弹", hoverStep(&s, now: at(0), inButton: true, inRegion: true, shown: false) == .none)
    check("停留满 0.12s：弹出", hoverStep(&s, now: at(0.13), inButton: true, inRegion: true, shown: false) == .show)
    s = HoverState()
    _ = hoverStep(&s, now: at(0), inButton: true, inRegion: true, shown: false)
    check("掠过图标即离开：不弹且计时清零", hoverStep(&s, now: at(0.05), inButton: false, inRegion: false, shown: false) == .none && s.enterAt == nil)
    check("再次进入：重新计时，延迟内不弹", hoverStep(&s, now: at(1.0), inButton: true, inRegion: true, shown: false) == .none)
    s = HoverState()
    check("收起后鼠标不在图标上：不会立刻重新弹出", hoverStep(&s, now: at(0), inButton: false, inRegion: false, shown: false) == .none)

    // —— 收起：默认离开就立刻收起 ——
    s = HoverState()
    check("已显示且鼠标在面板内：保持", hoverStep(&s, now: at(0), inButton: false, inRegion: true, shown: true) == .none)
    check("鼠标一离开区域：立刻收起（同一个轮询周期）", hoverStep(&s, now: at(1), inButton: false, inRegion: false, shown: true) == .close)
    s = HoverState()
    check("点击打开后鼠标仍在图标上：保持", hoverStep(&s, now: at(0), inButton: true, inRegion: true, shown: true) == .none)
    check("点击打开后鼠标移开：立刻收起（不存在“固定”状态）", hoverStep(&s, now: at(2), inButton: false, inRegion: false, shown: true) == .close)
    s = HoverState()
    check("调试保持打开：永不收起", hoverStep(&s, now: at(60), inButton: false, inRegion: false, shown: true, keepOpen: true) == .none)

    // —— 可选的收起缓冲（参数仍保留，机制要保持正确）——
    s = HoverState()
    check("缓冲 0.45s：刚离开不收起", hoverStep(&s, now: at(1), inButton: false, inRegion: false, shown: true, closeDelay: 0.45) == .none)
    check("缓冲 0.45s：中途回来则清零", hoverStep(&s, now: at(1.3), inButton: false, inRegion: true, shown: true, closeDelay: 0.45) == .none && s.leftAt == nil)
    _ = hoverStep(&s, now: at(2), inButton: false, inRegion: false, shown: true, closeDelay: 0.45)
    check("缓冲 0.45s：满了才收起", hoverStep(&s, now: at(2.46), inButton: false, inRegion: false, shown: true, closeDelay: 0.45) == .close)

    // —— 区域判断：用一块 1470×956 的屏幕模拟（图标在右上角菜单栏，面板在其下方）——
    let btn = NSRect(x: 940, y: 919, width: 81, height: 37)
    let pan = NSRect(x: 560, y: 220, width: 870, height: 690)      // 顶边 y=910，与图标底边 919 之间有 9pt 缝隙
    check("区域：图标中心在区域内", hoverRegionContains(NSPoint(x: 980, y: 937), button: btn, panel: pan))
    check("区域：面板中心在区域内", hoverRegionContains(NSPoint(x: 995, y: 565), button: btn, panel: pan))
    check("区域：图标正下方的缝隙在区域内", hoverRegionContains(NSPoint(x: 980, y: 914), button: btn, panel: pan))
    check("区域：斜着往下移经过缝隙（图标左侧 20pt）在区域内", hoverRegionContains(NSPoint(x: 925, y: 914), button: btn, panel: pan))
    check("区域：菜单栏上图标左边的空白不在区域内（旧外接矩形的 bug）", !hoverRegionContains(NSPoint(x: 700, y: 940), button: btn, panel: pan))
    check("区域：面板右侧之外不在区域内", !hoverRegionContains(NSPoint(x: 1440, y: 500), button: btn, panel: pan))
    check("区域：面板下方之外不在区域内", !hoverRegionContains(NSPoint(x: 900, y: 200), button: btn, panel: pan))
    check("区域：面板上方、图标左侧的缝隙之外不在区域内", !hoverRegionContains(NSPoint(x: 800, y: 914), button: btn, panel: pan))
    check("区域：没有面板时只有图标算区域", hoverRegionContains(NSPoint(x: 980, y: 937), button: btn, panel: nil) && !hoverRegionContains(NSPoint(x: 980, y: 900), button: btn, panel: nil))
    let scr = [NSRect(x: 0, y: 0, width: 1512, height: 982), NSRect(x: -2560, y: -116, width: 2560, height: 1440)]   // 内建屏 + 左侧副屏
    check("可见：主屏菜单栏上的图标", statusButtonVisible(NSRect(x: 1200, y: 945, width: 60, height: 37), screens: scr))
    check("可见：左侧副屏（x 为负）菜单栏上的图标", statusButtonVisible(NSRect(x: -400, y: 1300, width: 60, height: 24), screens: scr))
    check("可见：被挤出屏幕外的图标不算", !statusButtonVisible(NSRect(x: -5000, y: 945, width: 60, height: 37), screens: scr)
          && !statusButtonVisible(NSRect(x: -400, y: 945, width: 60, height: 37), screens: scr))   // 后者落在副屏中间，不贴副屏顶边
    return ok
}

// MARK: - 应用

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let model = Model()
    let sampler = CPUSampler()
    let vitalsSampler = VitalsSampler()
    var item: NSStatusItem!
    let popover = NSPopover()
    var hover = HoverState()
    var keepOpen = false          // 仅 --open 调试时为 true
    let procSampler = ProcSampler()
    let netSampler = NetworkSampler()
    var heavyBusy = false         // 后台采样（ps / libproc / lsof）正在进行，避免叠加
    var lastHeavy = Date.distantPast
    var lastSensors = Date.distantPast
    var netBusy = false           // 网络 cycle 最多阻塞约 3s（TCP 握手超时），同一时刻只跑一个
    var lastNetProbe = Date.distantPast
    var lastNetPorts = Date.distantPast
    var lastNetProxy = Date.distantPast
    var netBarMode: NetBarMode = NetBarMode(rawValue: UserDefaults.standard.string(forKey: "netBarMode") ?? "") ?? .latency
    var statusPath = defaultStatusPath
    var args = CommandLine.arguments

    func arg(_ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        if let p = arg("--status") { statusPath = p }
        if args.contains("--selftest") {
            forceChineseForSelfTest()
            let a = runHoverSelfTest(), b = runMetricsSelfTest(), c = runWhoSelfTest(), d = runNetworkSelfTest(), e = sensorsSelfTest(), f = vitalsSelfTest(), g = prefsSelfTest()   // 不短路：失败时也把各组结果都打出来
            exit(a && b && c && d && e && f && g ? 0 : 1)
        }
        if args.contains("--dump") { dump(); exit(0) }
        if let dir = arg("--snapshot") {
            snapshotRendering = true
            if arg("--lang") == "en" { isEnglish = true } else if arg("--lang") == "zh" { isEnglish = false }   // 只改内存里的值，不写入用户设置
            snapshot(to: dir, demo: args.contains("--demo")); exit(0)
        }

        NSApp.setActivationPolicy(.accessory)
        onAppearanceChange = { [weak self] in
            guard let self else { return }
            self.popover.appearance = uiAppearance.nsAppearance
            self.popover.contentViewController?.view.appearance = uiAppearance.nsAppearance
        }
        applyAppearance()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "io.github.loroa123.regressbar"   // 记住用户拖到的位置；菜单栏很挤时不会每次都被丢回隐藏区
        guard let b = item.button else { return }
        b.target = self
        b.action = #selector(clicked(_:))
        b.sendAction(on: [.leftMouseUp, .rightMouseUp])

        let host = NSHostingController(rootView: PopoverView(m: model, now: Date()))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        popover.behavior = .applicationDefined
        popover.animates = false         // 弹出/收起都不做动画：离开就要马上消失，不能遮挡下面的窗口
        popover.delegate = self   // 保留代理以便将来扩展

        tick()
        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.tick() }
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.hoverTick() }   // 20Hz：只读鼠标位置，开销可忽略
        RunLoop.main.add(t, forMode: .common)   // .common：菜单/面板追踪期间也继续轮询
        if args.contains("--open") { keepOpen = true; showPopover() }
    }

    // 每秒：采样 CPU/内存、读回归状态、刷新菜单栏图标与面板
    func tick() {
        let (total, user, sys, per) = sampler.sample()
        model.push(Sample(t: Date(), total: total, user: user, sys: sys), perCore: per)
        model.vitals = vitalsSampler.sample()     // 整机磁盘字节 + vm 计数 + GPU，几次 IOKit/host 调用
        model.mem = readMemoryStatus()            // sysctl/statfs 几次系统调用，每秒一次足够便宜
        model.memFree = model.mem.freePercent
        model.drive = readExternalDrive(name: appConfig.externalDriveName ?? "")         // 一次 fileExists + statfs，足够便宜
        if Date().timeIntervalSince(lastSensors) >= 3 {   // 约 50 个 HID 传感器，3s 一次足够
            model.sensors = readSensors(); lastSensors = Date()
            model.cpuTemp = appendTempSample(model.cpuTemp, max: model.sensors.cpuMax, avg: model.sensors.cpuAvg)
        }
        let (live, health) = readLive(path: statusPath)
        model.live = live; model.health = health
        // 重采样（ps / libproc / lsof，约 0.1–0.2s）：面板打开时每 3s 一次；关闭时只每 15s 轻量采一次内存与 I/O，保持速率基线
        let interval: TimeInterval = popover.isShown ? 3 : 15
        if !heavyBusy && (Date().timeIntervalSince(lastHeavy) >= interval || model.snap.mem.isEmpty) {
            refreshHeavy(full: popover.isShown || model.procs.isEmpty)
        }
        refreshNetwork()
        refreshItem()
        if popover.isShown, let host = popover.contentViewController as? NSHostingController<PopoverView> {
            host.rootView = PopoverView(m: model, now: Date())   // 让耗时/进度随秒刷新
        }
    }

    /// full=false：只更新内存/I/O 快照（保持 I/O 速率基线）；full=true：连同 CPU 大户与“谁在跑测试”一起更新
    func refreshHeavy(full: Bool) {
        heavyBusy = true
        lastHeavy = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let snap = self.procSampler.sample()
            let procs = full ? topProcesses() : nil
            let who = full ? collectWho() : nil
            DispatchQueue.main.async {
                self.model.snap = snap
                if let procs { self.model.procs = procs }
                if let who { self.model.who = who.groups; self.model.whoTotal = who.total }
                self.heavyBusy = false
            }
        }
    }

    /// 网络：探测面板关闭时每 10s、打开时每 3s；端口统计（netstat，约 0.1s）只在面板打开时每 4s 一次。
    /// forcePorts：面板刚弹出时立刻采端口（首次没有速率基线，会隔 1s 采两次）。
    /// 记下物理网卡的总速率（菜单栏“速率”模式的走势用）；最多 26 个点
    func recordRates(_ st: NetworkStatus) {
        guard let p = st.ifaces.first(where: { $0.role == "物理" }), let rx = p.rx, let tx = p.tx else { return }
        model.netRateHistory.append(rx + tx)
        if model.netRateHistory.count > 26 { model.netRateHistory.removeFirst(model.netRateHistory.count - 26) }
    }

    func refreshNetwork(forcePorts: Bool = false) {
        guard !netBusy else { return }
        let now = Date(), shown = popover.isShown
        let probes = now.timeIntervalSince(lastNetProbe) >= (shown ? 3 : 5)       // 菜单栏上有网络走势，关闭时也 5s 一轮（一个 ICMP + 两次 TCP + 一次 DNS，很轻）
        let ports = shown && (forcePorts || now.timeIntervalSince(lastNetPorts) >= 4)
        // 代理探测会真的经每个代理各连国内、海外一个目标（5 个代理 = 10 条连接/轮），比全局探测稀：关闭 30s、打开 10s
        let proxies = now.timeIntervalSince(lastNetProxy) >= (shown ? 10 : 30)
        guard probes || ports || proxies else { return }
        netBusy = true
        if probes { lastNetProbe = now }
        if ports { lastNetPorts = now }
        if proxies { lastNetProxy = now }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let st = self.netSampler.cycle(probes: probes, ports: ports, proxyProbes: proxies)
            DispatchQueue.main.async { self.model.net = st; self.recordRates(st); self.netBusy = false }
        }
    }

    func refreshItem() {
        guard let b = item?.button else { return }
        var dot: NSColor? = nil
        var progress: Double? = nil
        if let l = model.live {
            let finished = l.suites.filter { !["queued", "running"].contains($0.status) }.count
            switch model.health {
            case .running: dot = .systemBlue; progress = Double(finished) / Double(max(1, l.suites.count))
            case .interrupted: dot = .systemOrange
            case .done:
                // 完成后保留状态点 10 分钟，之后恢复干净的菜单栏
                if Date().timeIntervalSince1970 - l.updated < 600 {
                    let sts = l.suites.map { $0.status }
                    dot = sts.contains { $0 == "FAIL" || $0 == "TIMEOUT" } ? .systemRed
                        : sts.contains { $0 == "BLOCKED" || $0 == "EMPTY" } ? .systemOrange : .systemGreen
                }
            case .none: break
            }
        }
        let tl = tempLevel(cpuMax: model.sensors.cpuMax)
        let alarm: NSColor? = (model.mem.health == .critical || tl == .hot) ? .systemRed : (model.mem.health == .strained || tl == .warm) ? .systemOrange : nil
        let netDot: NSColor? = model.net.health == .down ? .systemRed : model.net.health == .degraded ? .systemOrange : nil
        let pct = Int((model.current?.total ?? 0) * 100)
        let reading = netBarReading(mode: netBarMode, net: model.net, rates: model.netRateHistory)
        b.image = statusImage(cpu: model.history.suffix(26).map { $0.total }, cpuPct: pct, dot: dot, progress: progress, alarm: alarm, net: reading, netDot: netDot)
        b.imagePosition = .imageOnly
        b.title = ""
    }

    // ---- 悬停 / 点击 ----
    func buttonScreenRect() -> NSRect? {
        guard let b = item?.button, let bw = b.window else { return nil }
        let r = bw.convertToScreen(b.convert(b.bounds, to: nil))
        return statusButtonVisible(r, screens: NSScreen.screens.map { $0.frame }) ? r : nil    // 被菜单栏管理器挤到屏幕外时视为不可见，不参与判断
    }

    func showPopover() {
        guard !popover.isShown, let b = item.button, buttonScreenRect() != nil || keepOpen else { return }
        popover.appearance = uiAppearance.nsAppearance        // 每次弹出再设一次，确保与设置一致
        popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        if !heavyBusy { refreshHeavy(full: true) }   // 一弹出就刷新，不等下一个 3s 周期
        refreshNetwork(forcePorts: true)
    }

    /// 每 0.12s 读一次鼠标位置并交给状态机；不依赖任何鼠标事件。
    func panelScreenRect() -> NSRect? {
        guard popover.isShown, let v = popover.contentViewController?.view, let w = v.window else { return nil }
        return w.convertToScreen(v.convert(v.bounds, to: nil))     // 面板“可见内容区”，不含箭头与窗口外沿
    }

    func hoverTick() {
        guard let btn = buttonScreenRect() else { return }
        let m = NSEvent.mouseLocation
        let inButton = btn.insetBy(dx: -2, dy: -2).contains(m)
        let inRegion = hoverRegionContains(m, button: btn, panel: panelScreenRect())
        switch hoverStep(&hover, now: Date(), inButton: inButton, inRegion: inRegion,
                         shown: popover.isShown, keepOpen: keepOpen || model.editingLayout || Date().timeIntervalSince(model.layoutChangedAt) < 1.5) {
        case .show: showPopover()
        case .close: popover.close()      // close()：立即关闭，不走 performClose 的淡出动画
        case .none: break
        }
    }

    /// 左键点击：立刻打开（已打开则不动）。收起只由“鼠标移出”决定，没有“固定”状态。
    @objc func clicked(_ s: Any?) {
        if NSApp.currentEvent?.type == .rightMouseUp { showMenu(); return }
        showPopover()
    }

    func showMenu() {
        let m = NSMenu()
        m.addItem(withTitle: tr("打开最近一次回归报告", "Open latest regression report"), action: #selector(openLatest), keyEquivalent: "").target = self
        m.addItem(withTitle: tr("在 Finder 中显示 runs 目录", "Show runs folder in Finder"), action: #selector(openRuns), keyEquivalent: "").target = self
        m.addItem(.separator())
        for mode in NetBarMode.allCases {                       // 菜单栏上网络那一段显示什么
            let it = m.addItem(withTitle: tr("菜单栏网络：", "Menu bar network: ") + mode.label, action: #selector(setNetBarMode(_:)), keyEquivalent: "")
            it.target = self; it.representedObject = mode.rawValue; it.state = mode == netBarMode ? .on : .off
        }
        m.addItem(.separator())
        let langMenu = NSMenu()
        for l in AppLanguage.allCases {
            let it = langMenu.addItem(withTitle: l.label, action: #selector(setLanguage(_:)), keyEquivalent: "")
            it.target = self; it.representedObject = l.rawValue; it.state = l == uiLanguage ? .on : .off
        }
        let langItem = NSMenuItem(title: tr("语言", "Language"), action: nil, keyEquivalent: ""); langItem.submenu = langMenu; m.addItem(langItem)
        let appMenu = NSMenu()
        for a in AppAppearance.allCases {
            let it = appMenu.addItem(withTitle: a.label, action: #selector(setAppearance(_:)), keyEquivalent: "")
            it.target = self; it.representedObject = a.rawValue; it.state = a == uiAppearance ? .on : .off
        }
        let appItem = NSMenuItem(title: tr("外观", "Appearance"), action: nil, keyEquivalent: ""); appItem.submenu = appMenu; m.addItem(appItem)
        m.addItem(.separator())
        m.addItem(withTitle: tr("退出 RegressBar", "Quit RegressBar"), action: #selector(quit), keyEquivalent: "q").target = self
        item.menu = m; item.button?.performClick(nil); item.menu = nil
    }
    @objc func setNetBarMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = NetBarMode(rawValue: raw) else { return }
        netBarMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "netBarMode")
        refreshItem()
    }
    @objc func setLanguage(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let l = AppLanguage(rawValue: raw) else { return }
        uiLanguage = l; model.objectWillChange.send(); refreshItem()
    }
    @objc func setAppearance(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let a = AppAppearance(rawValue: raw) else { return }
        uiAppearance = a
    }
    @objc func openRuns() { NSWorkspace.shared.open(URL(fileURLWithPath: runsPath)) }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func openLatest() {
        let fm = FileManager.default
        let dirs = ((try? fm.contentsOfDirectory(atPath: runsPath)) ?? []).map { runsPath + "/" + $0 }
        let latest = dirs.compactMap { d -> (String, Date)? in
            guard let a = try? fm.attributesOfItem(atPath: d + "/summary.md"), let t = a[.modificationDate] as? Date else { return nil }
            return (d + "/summary.md", t)
        }.max { $0.1 < $1.1 }
        if let l = latest { NSWorkspace.shared.open(URL(fileURLWithPath: l.0)) }
    }

    // ---- 无界面调试 ----
    func warmUp() {
        _ = procSampler.sample()                  // 第一次只建立 I/O 基线
        for _ in 0..<4 {
            let (t, u, s, p) = sampler.sample()
            model.push(Sample(t: Date(), total: t, user: u, sys: s), perCore: p)
            let sn = readSensors()      // 无界面模式也多取几个温度点，趋势图才画得出来
            model.cpuTemp = appendTempSample(model.cpuTemp, max: sn.cpuMax, avg: sn.cpuAvg)
            Thread.sleep(forTimeInterval: 0.4)
        }
        model.mem = readMemoryStatus()
        model.memFree = model.mem.freePercent
        model.sensors = readSensors()
        model.cpuTemp = appendTempSample(model.cpuTemp, max: model.sensors.cpuMax, avg: model.sensors.cpuAvg)
        model.drive = readExternalDrive(name: appConfig.externalDriveName ?? "")         // 与 tick() 保持一致；漏掉它会让 --dump/--snapshot 误报“未连接”
        model.snap = procSampler.sample()         // 距第一次约 1.6s，I/O 速率有了
        model.procs = topProcesses()
        let w = collectWho(); model.who = w.groups; model.whoTotal = w.total
        let (l, h) = readLive(path: statusPath)
        model.live = l; model.health = h
        // 网络：健康度至少要 3 个探测样本；端口统计第一次会自己隔 1s 采两次建立基线。与 tick() 保持一致。
        recordRates(netSampler.cycle(probes: true, ports: true))
        for _ in 0..<2 { Thread.sleep(forTimeInterval: 0.7); recordRates(netSampler.cycle(probes: true, ports: false)) }
        Thread.sleep(forTimeInterval: 1.0)
        model.net = netSampler.cycle(probes: true, ports: true); recordRates(model.net)
    }

    func dump() {
        warmUp()
        let c = model.current
        print(String(format: "cpu total=%.0f%% user=%.0f%% sys=%.0f%% cores=%d mem_free=%d%%",
                     (c?.total ?? 0) * 100, (c?.user ?? 0) * 100, (c?.sys ?? 0) * 100, model.perCore.count, model.memFree))
        print("per-core: " + model.perCore.map { String(format: "%.0f", $0 * 100) }.joined(separator: " "))
        let mm = model.mem
        print(String(format: "memory: swap=%@/%@ (%.0f%%) pressure=%d(%@) compressed=%@ free=%d%% disk_free=%@ thermal=%@ health=%d",
                     fmtBytes(mm.swapUsed), fmtBytes(mm.swapTotal), mm.swapPct, mm.pressure, mm.pressureLabel,
                     fmtBytes(mm.compressed), mm.freePercent, fmtBytes(mm.diskFree), mm.thermalLabel, mm.health.rawValue))
        let sn = model.sensors
        func t1(_ v: Double?) -> String { v.map { String(format: "%.1f°C", $0) } ?? "--" }
        print("sensors: cpu_max=\(t1(sn.cpuMax)) cpu_avg=\(t1(sn.cpuAvg)) ssd=\(t1(sn.ssd)) battery_temp=\(t1(sn.batteryTemp)) level=\(tempLevel(cpuMax: sn.cpuMax).rawValue)")
        print("battery: pct=\(sn.batteryPct.map(String.init) ?? "--") charging=\(sn.charging) ac=\(sn.onAC) cycles=\(sn.cycles.map(String.init) ?? "--") health=\(sn.healthPct.map(String.init) ?? "--")% raw_health=\(sn.rawHealthPct.map(String.init) ?? "--")%")
        print(driveLine(model.drive))
        let nt = model.net
        let pctNow = Int((model.current?.total ?? 0) * 100)
        let barLine = NetBarMode.allCases.compactMap { m in netBarReading(mode: m, net: nt, rates: model.netRateHistory).map { "\(m.label)=\($0.text)" } }.joined(separator: " ")
        print("菜单栏: CPU \(pctNow)% | 网络（当前模式 \(netBarMode.label)）可选读数: \(barLine)")
        print("network: \(nt.health.label)\(nt.reasons.isEmpty ? "" : "（" + nt.reasons.joined(separator: "；") + "）") 默认路由=\(nt.defaultIface) 物理出口=\(nt.physical ?? "-") 隧道=\(nt.tunnel ? "是" : "否")")
        if let w = nt.wifi { print("  Wi-Fi \(w.iface) rssi=\(w.rssi)dBm noise=\(w.noise)dBm snr=\(w.snr) rate=\(Int(w.txRate))Mbps ch=\(w.channel) 信号\(wifiGrade(rssi: w.rssi, snr: w.snr).label)") }
        for i in nt.ifaces { print("  网卡 \(i.role) \(i.name) ↓\(i.rx.map { fmtRate($0) } ?? "-") ↑\(i.tx.map { fmtRate($0) } ?? "-")") }
        for p in nt.probes {
            print(String(format: "  探测 %@ → %@:%d  last=%@ avg=%@ p95=%@ 抖动=%@ 丢包=%.0f%% (%d/%d) %@",
                         p.spec.label as NSString, p.spec.host as NSString, Int(p.spec.port), fmtMs(p.stats.last) as NSString,
                         fmtMs(p.stats.avg) as NSString, fmtMs(p.stats.p95) as NSString, fmtMs(p.stats.jitter) as NSString,
                         p.stats.lossPct, p.stats.lost, p.stats.sent, p.note as NSString))
        }
        for r in nt.proxies {
            let e = r.endpoint
            func path(_ tag: String, _ p: ProxyPath) -> String {
                String(format: "%@ last=%@ avg=%@ p95=%@ 丢包=%.0f%%(%d/%d)%@", tag, fmtMs(p.stats.last), fmtMs(p.stats.avg), fmtMs(p.stats.p95), p.stats.lossPct, p.stats.lost, p.stats.sent, p.note.isEmpty ? "" : " " + p.note)
            }
            print("  代理 :\(e.port) \(e.owner) \(e.proto.label)\(e.system.isEmpty ? "" : " [系统 " + e.system.joined(separator: "/") + "]")\(e.needsAuth ? " 需认证" : "")  连接=\(r.established) ↓\(r.rxRate.map { fmtRate($0) } ?? "-") ↑\(r.txRate.map { fmtRate($0) } ?? "-")")
            print("      \(path("国内 223.5.5.5:443", r.cn))")
            print("      \(path("海外 8.8.8.8:443  ", r.os))\(proxyProblem(r).map { "  ⚠ " + $0 } ?? "")")
        }
        for r in nt.ports {
            print("  端口 \(r.role.rawValue) :\(r.port) \(r.label) [\(r.procs.joined(separator: "、"))] 已建立=\(r.established) 卡住=\(r.stalled) 对端已关=\(r.closeWait) 远端=\(r.remotes) 积压=\(r.backlog)B ↓\(r.rxRate.map { fmtRate($0) } ?? "-") ↑\(r.txRate.map { fmtRate($0) } ?? "-")")
        }
        let st = nt.states
        print("  netstat rx 校准: \(nt.rxFactor.map { "实测为真实值的 \(Int($0)) 倍，已按 1/\(Int($0)) 修正" } ?? "未校准/失败")")
        print("  TCP 已建立=\(st.established) 握手卡住=\(st.synSent) 对端已关=\(st.closeWait) FIN_WAIT_2=\(st.finWait2) TIME_WAIT=\(st.timeWait) 监听=\(st.listen)")
        if !nt.configWarnings.isEmpty { print("  net.json 警告: \(nt.configWarnings.joined(separator: "；"))") }
        print("footprint Top（合计 \(fmtBytes(model.snap.totalFootprint))，可读 \(model.snap.readable)/拒绝 \(model.snap.denied)）:")
        for a in model.snap.mem.prefix(6) { print("  \(fmtBytes(a.footprint))  ×\(a.count)  \(a.name)") }
        print("磁盘 I/O 当前:", model.snap.ioNow.isEmpty ? "无明显读写" : model.snap.ioNow.prefix(4).map { "\($0.name) 读\(fmtRate($0.readRate)) 写\(fmtRate($0.writeRate))" }.joined(separator: "; "))
        print("累计写入最多:", model.snap.ioCum.map { "\($0.name) \(fmtBytes($0.cumWrite))" }.joined(separator: "; "))
        print("谁在跑测试（\(model.whoTotal) 个进程）:")
        for g in model.who { print(String(format: "  ■ %@  CPU %.0f%%", g.who as NSString, g.cpu)); for it in g.items { print("      pid=\(it.pid) \(it.label) | \(it.cwd) | 已跑 \(it.elapsed)") } }
        for p in model.procs { print(String(format: "  %-8@ %5.2f 核  %@  [%@]", p.category.rawValue as NSString, p.cores, p.label as NSString, "\(p.id)" as NSString)) }
        if let l = model.live {
            print("regress: \(l.run_id) state=\(l.state) health=\(model.health) suites=\(l.suites.count)")
            for s in l.suites { print("  \(s.status.padding(toLength: 8, withPad: " ", startingAt: 0)) \(s.module) progress=\(s.progress.map(String.init) ?? "-") tests=\(s.tests.map(String.init) ?? "-")") }
        } else { print("regress: 无状态文件（\(statusPath)）") }
    }

    /// 公开截图使用单独的模拟数据，不采样本机进程、设备或网络。
    @MainActor func demoModel() -> Model {
        let model = Model(physicalMemory: 24 * 1_073_741_824, ncpu: 10)
        model.layout = .factory
        model.snap.readable = 400
        model.snap.denied = 120
        func app(_ n: String, _ gb: Double, _ c: Int) -> AppMem { var a = AppMem(name: n); a.footprint = UInt64(gb * 1_073_741_824); a.rss = a.footprint / 2; a.count = c; return a }
        model.snap.mem = [app("Browser", 4.2, 38), app("Editor", 2.6, 12), app("Docker", 2.1, 3), app("Chat", 1.4, 9), app("Terminal", 0.9, 4), app("Notes", 0.5, 3)]
        model.snap.totalFootprint = model.snap.mem.reduce(0) { $0 + $1.footprint }
        func io(_ n: String, _ r: Double, _ w: Double) -> AppIO { var a = AppIO(name: n); a.readRate = r * 1_048_576; a.writeRate = w * 1_048_576; return a }
        model.snap.ioNow = [io("Editor", 14.2, 0.6), io("Browser", 6.1, 1.3), io("Docker", 2.0, 4.8)]
        model.procs = [ProcInfo(id: 1, cores: 1.8, label: "build", category: .other), ProcInfo(id: 2, cores: 0.9, label: "python worker", category: .python),
                       ProcInfo(id: 3, cores: 0.6, label: "Browser", category: .browser), ProcInfo(id: 4, cores: 0.4, label: "Editor", category: .ide)]
        // 固定一组“健康机器”的数值，截图每次一致，也不会因为截图时机器正忙而难看
        let now = Date()
        model.cpuTemp = (0..<30).map { i in
            let peak = 65.0 + 8 * sin(Double(i) / 4)
            return TempSample(t: now.addingTimeInterval(Double(i - 29) * 3), max: peak, avg: peak - 7)
        }
        model.sensors = SensorStatus(cpuMax: model.cpuTemp.last?.max, cpuAvg: model.cpuTemp.last?.avg,
                                     ssd: 41, batteryTemp: 30, batteryPct: 80, onAC: true,
                                     cycles: 100, healthPct: 98, rawHealthPct: 97)
        model.history = (0..<90).map { i in
            let v = 0.30 + 0.12 * sin(Double(i) / 7) + 0.05 * sin(Double(i) / 2.3)
            return Sample(t: now.addingTimeInterval(Double(i - 90)), total: v, user: v * 0.7, sys: v * 0.3)
        }
        model.perCore = [0.52, 0.41, 0.38, 0.33, 0.30, 0.27, 0.22, 0.19, 0.15, 0.12]
        var mm = MemoryStatus()
        mm.swapUsed = 2_254_857_830; mm.swapTotal = 9_663_676_416; mm.pressure = 1
        mm.compressed = 3_221_225_472; mm.freePercent = 46
        mm.diskFree = 214_000_000_000; mm.diskTotal = 494_000_000_000
        model.mem = mm; model.memFree = 46
        var v = VitalsStatus()
        v.diskRead = 5.2 * 1_048_576; v.diskWrite = 1.4 * 1_048_576; v.pageIn = 4; v.pageOut = 1; v.swapIn = 0; v.swapOut = 0; v.gpuPct = 12
        model.vitals = v
        model.net.health = .ok
        model.net.wifi = WifiInfo(iface: "en0", rssi: -48, noise: -92, txRate: 866, channel: 36)
        model.net.physical = "en0"
        model.net.defaultIface = "utun0"
        model.net.tunnel = true
        model.net.ifaces = [IfaceRate(name: "en0", role: "物理", rx: 150_000, tx: 48_000),
                            IfaceRate(name: "utun0", role: "隧道", rx: 130_000, tx: 32_000)]
        model.netRateHistory = [120_000, 160_000, 140_000, 198_000]
        model.net.probes = buildProbePlan(tunnel: true, nameserver: "192.0.2.53", custom: []).map { spec in
            let base = spec.direct ? 24.0 : 58.0
            let hist: [Double?] = (0..<26).map { i in base + 6 * sin(Double(i) / 3) }
            return ProbeRow(spec: spec, stats: ProbeStats(sent: 30, lost: 0, last: base, avg: base + 2, p95: base + 14, jitter: 4, recentLost: 0), history: hist, note: "")
        }
        func path(_ base: Double) -> ProxyPath {
            ProxyPath(stats: ProbeStats(sent: 30, lost: 0, last: base, avg: base + 3, p95: base + 18, jitter: 5, recentLost: 0),
                      history: (0..<26).map { i in base + 8 * sin(Double(i) / 3.1) }, note: "")
        }
        model.net.proxies = [
            { var r = ProxyRow(endpoint: ProxyEndpoint(port: 7890, owner: "proxy-app", proto: .mixed, needsAuth: false, system: ["HTTP", "HTTPS", "SOCKS"]))
              r.cn = path(32); r.os = path(118); r.established = 14; r.rxRate = 48_000; r.txRate = 22_000; return r }(),
            { var r = ProxyRow(endpoint: ProxyEndpoint(port: 7891, owner: "proxy-app", proto: .socks5, needsAuth: false, system: []))
              r.cn = path(35); r.os = path(124); r.established = 6; r.rxRate = 9_000; r.txRate = 4_000; return r }(),
        ]
        model.net.ports = [
            PortRow(port: 443, role: .client, label: "HTTPS", procs: ["Browser", "Editor"], established: 134, stalled: 0, closeWait: 2, remotes: 41, backlog: 0, rxRate: 143_000, txRate: 15_000),
            PortRow(port: 5432, role: .server, label: "", procs: ["database"], established: 8, stalled: 0, closeWait: 0, remotes: 1, backlog: 0, rxRate: 33_000, txRate: 54_000),
            PortRow(port: 7890, role: .server, label: "", procs: ["proxy-app"], established: 14, stalled: 0, closeWait: 0, remotes: 1, backlog: 0, rxRate: 26_000, txRate: 46_000),
            PortRow(port: 3000, role: .server, label: "", procs: ["node"], established: 3, stalled: 0, closeWait: 0, remotes: 1, backlog: 0, rxRate: 4_000, txRate: 9_000),
        ]
        model.net.states = TCPStates(established: 186, synSent: 0, closeWait: 2, finWait2: 1, timeWait: 24, listen: 31)
        return model
    }

    @MainActor func snapshot(to dir: String, demo: Bool = false) {
        if !demo { warmUp() }
        let model = demo ? demoModel() : self.model
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let r = ImageRenderer(content: PopoverView(m: model).background(Color(nsColor: .windowBackgroundColor)))
        r.scale = 2
        func png(_ img: NSImage, _ name: String) {
            guard let t = img.tiffRepresentation, let rep = NSBitmapImageRep(data: t),
                  let d = rep.representation(using: .png, properties: [:]) else { return }
            try? d.write(to: URL(fileURLWithPath: dir + "/" + name))
        }
        if let img = r.nsImage { png(img, "popover.png") }
        // 深色模式：规范要求单独检查（颜色不是自动翻转就行），所以也渲染一张深色的
        let dark = ImageRenderer(content: PopoverView(m: model).environment(\.colorScheme, .dark).background(Color(red: 0.16, green: 0.16, blue: 0.17)))
        dark.scale = 2
        if let img = dark.nsImage { png(img, "popover-dark.png") }
        model.editingLayout = true                                  // 自定义布局页
        let ed = ImageRenderer(content: PopoverView(m: model).background(Color(nsColor: .windowBackgroundColor)))
        ed.scale = 2
        if let img = ed.nsImage { png(img, "layout-editor.png") }
        model.editingLayout = false
        let cpuNow = Int((model.current?.total ?? 0) * 100)
        for (name, mode) in [("menubar-icon.png", NetBarMode.latency), ("menubar-icon-text.png", NetBarMode.latencyText), ("menubar-icon-rate.png", NetBarMode.rate)] {
            let reading = netBarReading(mode: mode, net: model.net, rates: model.netRateHistory)
            let icon = statusImage(cpu: model.history.map { $0.total }, cpuPct: cpuNow, dot: .systemBlue, progress: 0.45, alarm: .systemRed, net: reading, netDot: nil)
            let big = NSImage(size: NSSize(width: icon.size.width * 3 + 16, height: 64), flipped: false) { rect in
                NSColor.windowBackgroundColor.setFill(); rect.fill()
                icon.draw(in: NSRect(x: 8, y: 8, width: icon.size.width * 3, height: 48)); return true
            }
            png(big, name)
        }
        print("snapshot -> \(dir)")
    }
}

@main
struct RegressBarApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
