import Foundation
import IOKit
import IOKit.ps

// 温度与电池（Apple Silicon，无需 sudo）
// - 温度：IOHIDEventSystemClient 的温度传感器（私有符号，经 dlsym 取，取不到就整体降级为“无数据”，不影响其他指标）
//   PMU tdie*  = CPU/SoC 核心裸片温度；NAND* = SSD；gas gauge battery = 电池。tdev*（含负值）、tcal 是校准/器件量，不用。
// - 电池：IOPowerSources（电量/是否充电）+ AppleSmartBattery（循环次数、健康度、电池温度）

struct TempReading { let name: String; let celsius: Double }

struct SensorStatus {
    var cpuMax: Double? = nil
    var cpuAvg: Double? = nil
    var ssd: Double? = nil
    var batteryTemp: Double? = nil
    var batteryPct: Int? = nil
    var charging = false
    var onAC = false
    var cycles: Int? = nil
    var healthPct: Int? = nil       // 系统“最大容量”（与 系统设置 → 电池 一致，AppleSmartBattery.MaxCapacity）
    var rawHealthPct: Int? = nil    // 最近一次实测满充容量 / 设计容量（随温度与充放电状态波动，通常比系统值低）
    var hasBattery: Bool { batteryPct != nil }
}

enum TempLevel: Int { case ok = 0, warm, hot }

/// CPU 裸片 ≥ 95°C 为 hot；≥ 85°C 为 warm。Apple Silicon 满载时 90°C 上下属于常态区间的上沿，所以阈值取偏高，避免日常噪音。
func tempLevel(cpuMax: Double?, warm: Double = 85, hot: Double = 95) -> TempLevel {
    guard let t = cpuMax else { return .ok }          // 读不到不能当成过热
    return t >= hot ? .hot : t >= warm ? .warm : .ok
}

/// 纯函数：把一批传感器读数聚合成 CPU 最高/平均、SSD、电池温度。过滤掉明显无效的值（≤0 或 ≥150）。
func aggregateTemps(_ rs: [TempReading]) -> (cpuMax: Double?, cpuAvg: Double?, ssd: Double?, battery: Double?) {
    func valid(_ v: Double) -> Bool { v > 0 && v < 150 }
    let cpu = rs.filter { $0.name.contains("tdie") && valid($0.celsius) }.map { $0.celsius }
    let ssd = rs.filter { $0.name.hasPrefix("NAND") && valid($0.celsius) }.map { $0.celsius }
    let bat = rs.filter { $0.name.hasPrefix("gas gauge") && valid($0.celsius) }.map { $0.celsius }
    return (cpu.max(), cpu.isEmpty ? nil : cpu.reduce(0, +) / Double(cpu.count),
            ssd.max(), bat.isEmpty ? nil : bat.reduce(0, +) / Double(bat.count))
}

// MARK: - HID 温度传感器

private typealias CreateF = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
private typealias SetMatchF = @convention(c) (CFTypeRef, CFDictionary) -> Void
private typealias CopyServicesF = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
private typealias CopyPropF = @convention(c) (CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?
private typealias CopyEventF = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
private typealias GetFloatF = @convention(c) (CFTypeRef, Int32) -> Double

final class HIDTempReader {
    private let client: CFTypeRef?
    private let copyServices: CopyServicesF?
    private let copyProp: CopyPropF?
    private let copyEvent: CopyEventF?
    private let getFloat: GetFloatF?
    private var services: [AnyObject] = []
    private var names: [String] = []

    init() {
        let h = dlopen(nil, RTLD_NOW)
        func sym<T>(_ n: String, _ t: T.Type) -> T? { h.flatMap { dlsym($0, n) }.map { unsafeBitCast($0, to: t) } }
        let create = sym("IOHIDEventSystemClientCreate", CreateF.self)
        let setMatch = sym("IOHIDEventSystemClientSetMatching", SetMatchF.self)
        copyServices = sym("IOHIDEventSystemClientCopyServices", CopyServicesF.self)
        copyProp = sym("IOHIDServiceClientCopyProperty", CopyPropF.self)
        copyEvent = sym("IOHIDServiceClientCopyEvent", CopyEventF.self)
        getFloat = sym("IOHIDEventGetFloatValue", GetFloatF.self)
        guard let create, let setMatch, copyServices != nil, copyProp != nil, copyEvent != nil, getFloat != nil,
              let c = create(kCFAllocatorDefault)?.takeRetainedValue() else { client = nil; return }
        setMatch(c, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)   // 温度传感器
        client = c
        loadServices()
    }

    private func loadServices() {
        guard let c = client, let cs = copyServices, let cp = copyProp,
              let arr = cs(c)?.takeRetainedValue() as [AnyObject]? else { return }
        services = arr
        names = arr.map { (cp($0, "Product" as CFString)?.takeRetainedValue() as? String) ?? "?" }
    }

    func read() -> [TempReading] {
        guard let ce = copyEvent, let gf = getFloat else { return [] }
        if services.isEmpty { loadServices() }
        var out: [TempReading] = []
        for (i, s) in services.enumerated() {
            // kIOHIDEventTypeTemperature = 15；字段 = type << 16
            if let e = ce(s, 15, 0, 0)?.takeRetainedValue() { out.append(TempReading(name: names[i], celsius: gf(e, 15 << 16))) }
        }
        return out
    }
}

// MARK: - 电池

func readBattery(into st: inout SensorStatus) {
    if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
       let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  (d[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
            if let cur = d[kIOPSCurrentCapacityKey] as? Int, let mx = d[kIOPSMaxCapacityKey] as? Int, mx > 0 {
                st.batteryPct = cur * 100 / mx
            }
            st.charging = (d[kIOPSIsChargingKey] as? Bool) ?? false
            st.onAC = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
        }
    }
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    guard svc != 0 else { return }
    defer { IOObjectRelease(svc) }
    var props: Unmanaged<CFMutableDictionary>?
    guard IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
          let p = props?.takeRetainedValue() as? [String: Any] else { return }
    st.cycles = p["CycleCount"] as? Int
    st.healthPct = p["MaxCapacity"] as? Int          // Apple Silicon 上它本身就是百分比
    if let raw = p["AppleRawMaxCapacity"] as? Int, let design = p["DesignCapacity"] as? Int, design > 0 {
        st.rawHealthPct = min(100, Int((Double(raw) * 100 / Double(design)).rounded()))
    }
}

let hidTemp = HIDTempReader()

func readSensors() -> SensorStatus {
    var st = SensorStatus()
    let a = aggregateTemps(hidTemp.read())
    st.cpuMax = a.cpuMax; st.cpuAvg = a.cpuAvg; st.ssd = a.ssd; st.batteryTemp = a.battery
    readBattery(into: &st)
    return st
}

func sensorsSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ cond: Bool) { if !cond { print("FAIL  \(name)"); ok = false } else { print("ok    \(name)") } }
    let rs = [TempReading(name: "PMU tdie1", celsius: 60), TempReading(name: "PMU tdie2", celsius: 70),
              TempReading(name: "PMU tdev1", celsius: -21), TempReading(name: "PMU tcal", celsius: 51),
              TempReading(name: "NAND CH0 temp", celsius: 49), TempReading(name: "gas gauge battery", celsius: 36),
              TempReading(name: "PMU tdie9", celsius: -300)]
    let a = aggregateTemps(rs)
    check("温度：CPU 取 tdie 最大值并排除无效值", a.cpuMax == 70)
    check("温度：CPU 平均", a.cpuAvg == 65)
    check("温度：SSD / 电池", a.ssd == 49 && a.battery == 36)
    check("温度：无读数不报 CPU 温度", aggregateTemps([]).cpuMax == nil)
    check("温度档位：70 → ok", tempLevel(cpuMax: 70) == .ok)
    check("温度档位：88 → warm", tempLevel(cpuMax: 88) == .warm)
    check("温度档位：96 → hot", tempLevel(cpuMax: 96) == .hot)
    check("温度档位：读不到不当成过热", tempLevel(cpuMax: nil) == .ok)
    return ok
}
