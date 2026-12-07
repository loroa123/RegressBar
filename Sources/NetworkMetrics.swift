// RegressBar — 网络质量
//
// 三类数据，各取最便宜的来源（实测过替代方案：nettop 第一次采样要 11 秒、6 秒 CPU，不能轮询；
// `netstat -s -p tcp` 在这个系统上全是 0，用不了）：
//   1. 链路与全局：CoreWLAN（信号/噪声/速率）、getifaddrs（网卡字节数）、免 root 的 ICMP 套接字、TCP 握手、UDP DNS。
//      用 IP_BOUND_IF 把探测绑到物理网卡，可以绕开 Clash/VPN 的隧道，分别量“直连”和“经隧道”。
//   2. 按端口的被动统计：`netstat -anv -p tcp`（约 0.1s）每个连接的 rx/tx 字节、队列、状态、pid。
//   3. 端口探测：只对系统代理端口和用户在配置里列出的端口做 TCP 握手。
//
// 约束：
//   - 可在 config.json 的 forbiddenHosts 里列出禁止探测的主机（默认为空）。内置目标和配置目标都过 probeAllowed；
//     配置里只接受 IPv4 字面量，避免主机名解析到被禁地址。
//   - 默认不探测路由器/局域网：macOS 的“本地网络”隐私限制会让未授权的应用得到 “No route to host”，并弹授权框。
//   - 被动统计只给端口号，不展示远端 IP。

import Foundation
import Darwin
import CoreWLAN
import CFNetwork

// MARK: - 探测规格与结果

enum ProbeKind: String { case icmp, tcp, dns, proxy }

enum ProxyProto: String {
    case http, socks5, mixed
    var label: String { self == .http ? "HTTP" : self == .socks5 ? "SOCKS5" : tr("混合", "Mixed") }
}

struct ProbeSpec: Identifiable, Equatable {
    let id: String
    let label: String
    let kind: ProbeKind
    let host: String
    let port: UInt16
    let direct: Bool      // true：绑定到物理网卡，绕开隧道
    var proxyProto: ProxyProto? = nil     // kind == .proxy 时：经该本机代理端口探测所用的协议
}

enum ProbeOutcome: Equatable {
    case ok(Double)
    case timeout
    case refused
    case unreachable(Int32)
    case failed(String)
    var ms: Double? { if case .ok(let v) = self { return v }; return nil }
    var note: String {
        switch self {
        case .ok: return ""
        case .timeout: return tr("超时", "Timeout")
        case .refused: return tr("拒绝连接", "Refused")
        case .unreachable: return tr("无路由", "No route")
        case .failed(let s): return s
        }
    }
}

struct ProbeStats: Equatable {
    var sent = 0
    var lost = 0
    var last: Double? = nil
    var avg = 0.0
    var p95 = 0.0
    var jitter = 0.0               // 相邻成功样本差的平均绝对值
    var recentLost = 0             // 最近 3 次里丢了几次
    var lossPct: Double { sent == 0 ? 0 : Double(lost) / Double(sent) * 100 }
}

/// 滚动窗口：nil 表示这一次没有成功
struct ProbeWindow {
    private(set) var samples: [Double?] = []
    private(set) var lastNote = ""
    let capacity: Int
    init(capacity: Int = 60) { self.capacity = capacity }

    mutating func add(_ o: ProbeOutcome) {
        samples.append(o.ms); lastNote = o.note
        if samples.count > capacity { samples.removeFirst(samples.count - capacity) }
    }

    func stats(last n: Int = 30) -> ProbeStats {
        let w = Array(samples.suffix(n))
        var s = ProbeStats()
        s.sent = w.count
        s.lost = w.filter { $0 == nil }.count
        s.last = samples.last ?? nil
        s.recentLost = samples.suffix(3).filter { $0 == nil }.count
        let ok = w.compactMap { $0 }
        guard !ok.isEmpty else { return s }
        s.avg = ok.reduce(0, +) / Double(ok.count)
        let sorted = ok.sorted()
        let idx = max(0, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)
        s.p95 = sorted[min(sorted.count - 1, idx)]
        if ok.count > 1 { s.jitter = zip(ok, ok.dropFirst()).map { abs($1 - $0) }.reduce(0, +) / Double(ok.count - 1) }
        return s
    }
}

struct ProbeRow: Identifiable {
    let spec: ProbeSpec
    let stats: ProbeStats
    let history: [Double?]
    let note: String
    var id: String { spec.id }
}

func fmtMs(_ v: Double?) -> String {
    guard let v else { return "—" }
    return v >= 1000 ? String(format: "%.1f s", v / 1000) : v >= 100 ? String(format: "%.0f ms", v) : String(format: "%.1f ms", v)
}

// MARK: - 路由 / 网卡

struct RouteEntry: Equatable { let iface: String; let gateway: String; let scoped: Bool }

/// 解析 `netstat -rn -f inet`：只取 default 行。第一条就是实际生效的默认路由（本机是 utun5 隧道），
/// 带 I（ifscope）标记的是各物理网卡自己的默认路由。
func parseDefaultRoutes(_ text: String) -> [RouteEntry] {
    var out: [RouteEntry] = []
    for line in text.split(separator: "\n") {
        let f = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard f.count >= 4, f[0] == "default" else { continue }
        out.append(RouteEntry(iface: String(f[3]), gateway: String(f[1]), scoped: f[2].contains("I")))
    }
    return out
}

func isTunnelIface(_ name: String) -> Bool {
    ["utun", "ppp", "ipsec", "tun", "tap", "wg"].contains { name.hasPrefix($0) }
}

/// 物理出口：默认路由里第一个不是隧道的网卡
func physicalIface(_ routes: [RouteEntry]) -> String? { routes.first { !isTunnelIface($0.iface) }?.iface }

struct IfCounters: Equatable { var rx: UInt64; var tx: UInt64 }

/// getifaddrs 的 AF_LINK 计数器是 32 位，约 4GB 回绕一次；采样间隔只有几秒，按模 2^32 取增量即可
func counterDelta(prev: UInt64, cur: UInt64) -> UInt64 {
    cur >= prev ? cur - prev : (0x1_0000_0000 &- prev) &+ cur
}

func readIfCounters() -> [String: IfCounters] {
    var out: [String: IfCounters] = [:]
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0, let first = head else { return out }
    defer { freeifaddrs(head) }
    var p: UnsafeMutablePointer<ifaddrs>? = first
    while let c = p {
        let a = c.pointee
        if let addr = a.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK), let data = a.ifa_data {
            let d = data.assumingMemoryBound(to: if_data.self).pointee
            out[String(cString: a.ifa_name)] = IfCounters(rx: UInt64(d.ifi_ibytes), tx: UInt64(d.ifi_obytes))
        }
        p = a.ifa_next
    }
    return out
}

struct IfaceRate: Identifiable, Equatable {
    let name: String
    let role: String          // 物理 / 隧道
    let rx: Double?           // B/s；还没有基线时为 nil
    let tx: Double?
    var id: String { name }
}

// MARK: - Wi-Fi

struct WifiInfo: Equatable {
    var iface: String
    var rssi: Int
    var noise: Int
    var txRate: Double        // Mbps
    var channel: Int
    var snr: Int { rssi - noise }
}

enum LinkGrade: Int { case good = 0, fair, poor
    var label: String { [tr("优", "Good"), tr("良", "Fair"), tr("差", "Poor")][rawValue] }
}

func wifiGrade(rssi: Int, snr: Int) -> LinkGrade {
    if rssi >= -60 && snr >= 30 { return .good }
    if rssi >= -72 && snr >= 20 { return .fair }
    return .poor
}

/// CoreWLAN 读信号不需要定位权限（只有 SSID 需要）；rssi 为 0 表示没连上
func readWifi() -> WifiInfo? {
    guard let i = CWWiFiClient.shared().interface(), i.powerOn(), let name = i.interfaceName else { return nil }
    let rssi = i.rssiValue()
    if rssi == 0 { return nil }
    return WifiInfo(iface: name, rssi: rssi, noise: i.noiseMeasurement(), txRate: i.transmitRate(),
                    channel: i.wlanChannel()?.channelNumber ?? 0)
}

// MARK: - 系统代理 / DNS / 配置

struct SysProxyEntry: Equatable { let host: String; let port: UInt16 }

struct SystemProxyInfo: Equatable {
    var http: SysProxyEntry? = nil
    var https: SysProxyEntry? = nil
    var socks: SysProxyEntry? = nil
    var pac = false
    /// 这个本机端口被系统设成了哪几种代理（HTTP / HTTPS / SOCKS）
    func kinds(forPort p: UInt16) -> [String] {
        var k: [String] = []
        if http?.port == p { k.append("HTTP") }
        if https?.port == p { k.append("HTTPS") }
        if socks?.port == p { k.append("SOCKS") }
        return k
    }
    var ports: [UInt16] { [http, https, socks].compactMap { $0?.port } }
}

/// CFNetworkCopySystemProxySettings 的字典：HTTPEnable/HTTPProxy/HTTPPort，HTTPS*、SOCKS* 同理
func parseSystemProxy(_ d: [String: Any]) -> SystemProxyInfo {
    func entry(_ p: String) -> SysProxyEntry? {
        guard (d["\(p)Enable"] as? Int) == 1, let h = d["\(p)Proxy"] as? String,
              let port = d["\(p)Port"] as? Int, (1...65535).contains(port) else { return nil }
        return SysProxyEntry(host: h, port: UInt16(port))
    }
    return SystemProxyInfo(http: entry("HTTP"), https: entry("HTTPS"), socks: entry("SOCKS"), pac: (d["ProxyAutoConfigEnable"] as? Int) == 1)
}

func readSystemProxyInfo() -> SystemProxyInfo {
    guard let d = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return SystemProxyInfo() }
    return parseSystemProxy(d)
}

func parseNameserver(_ resolvConf: String) -> String? {
    for line in resolvConf.split(separator: "\n") {
        let f = line.split(separator: " ")
        if f.count >= 2, f[0] == "nameserver", isIPv4Literal(String(f[1])) { return String(f[1]) }
    }
    return nil
}

func isIPv4Literal(_ s: String) -> Bool {
    var a = in_addr()
    return inet_pton(AF_INET, s, &a) == 1
}

/// 禁止探测的主机（config.json 的 forbiddenHosts）。内置与配置目标都要过这一关。
var probeForbiddenHosts: Set<String> = appConfig.forbiddenHosts
func probeAllowed(_ host: String) -> Bool { !probeForbiddenHosts.contains(host) }

struct NetConfig { var targets: [ProbeSpec] = [] }

let netConfigPath = NSString(string: "~/.config/regressbar/net.json").expandingTildeInPath

/// 配置：{"targets":[{"label":"…","host":"127.0.0.1","port":8000,"kind":"tcp"}]}，kind 可为 tcp/icmp。
/// 只接受 IPv4 字面量（"localhost" 视为 127.0.0.1）；被禁主机、非法项都丢弃并给出警告。
func parseNetConfig(_ data: Data) -> (config: NetConfig, warnings: [String]) {
    var cfg = NetConfig(), warns: [String] = []
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let arr = root["targets"] as? [[String: Any]] else { return (cfg, [tr("net.json 格式不对：需要 {\"targets\": [...]}", "Invalid net.json format: expected {\"targets\": [...]}")]) }
    for (i, t) in arr.enumerated() {
        var host = (t["host"] as? String) ?? ""
        if host == "localhost" { host = "127.0.0.1" }
        let kind = ProbeKind(rawValue: (t["kind"] as? String) ?? "tcp") ?? .tcp
        let port = (t["port"] as? Int) ?? 0
        let label = (t["label"] as? String) ?? "\(host):\(port)"
        if !isIPv4Literal(host) { warns.append(tr("第 \(i + 1) 项：\(host) 不是 IPv4 字面量，已忽略", "Item \(i + 1): \(host) is not an IPv4 literal, ignored")); continue }
        if !probeAllowed(host) { warns.append(tr("第 \(i + 1) 项：\(host) 在禁止探测名单里，已忽略", "Item \(i + 1): \(host) is on the no-probe list, ignored")); continue }
        if kind == .dns || kind == .proxy { warns.append(tr("第 \(i + 1) 项：kind 只支持 tcp/icmp，已忽略", "Item \(i + 1): kind must be tcp or icmp, ignored")); continue }
        if kind == .tcp && !(1...65535).contains(port) { warns.append(tr("第 \(i + 1) 项：端口不合法，已忽略", "Item \(i + 1): invalid port, ignored")); continue }
        cfg.targets.append(ProbeSpec(id: "custom-\(kind.rawValue)-\(host)-\(port)", label: label, kind: kind,
                                     host: host, port: UInt16(clamping: port), direct: false))
    }
    return (cfg, warns)
}

func loadNetConfig() -> (config: NetConfig, warnings: [String]) {
    guard let d = FileManager.default.contents(atPath: netConfigPath) else { return (NetConfig(), []) }
    return parseNetConfig(d)
}

// MARK: - 探测计划（纯函数）

/// 隧道在时分“直连/经隧道”两种路径；没有隧道时只有一种，标签不带路径。
func buildProbePlan(tunnel: Bool, nameserver: String?, custom: [ProbeSpec]) -> [ProbeSpec] {
    var out: [ProbeSpec] = []
    out.append(ProbeSpec(id: "cn-direct", label: tunnel ? tr("国内 · 直连 ICMP", "CN · direct ICMP") : tr("国内 ICMP", "CN ICMP"), kind: .icmp, host: "223.5.5.5", port: 0, direct: tunnel))
    out.append(ProbeSpec(id: "cn-route", label: tunnel ? tr("国内 · 经隧道 TCP", "CN · via tunnel TCP") : tr("国内 TCP 443", "CN TCP 443"), kind: .tcp, host: "223.5.5.5", port: 443, direct: false))
    out.append(ProbeSpec(id: "os-route", label: tunnel ? tr("海外 · 经隧道 TCP", "Overseas · via tunnel TCP") : tr("海外 TCP 443", "Overseas TCP 443"), kind: .tcp, host: "8.8.8.8", port: 443, direct: false))
    if let ns = nameserver { out.append(ProbeSpec(id: "dns", label: tr("DNS 解析", "DNS lookup"), kind: .dns, host: ns, port: 53, direct: false)) }
    out += custom
    return out.filter { probeAllowed($0.host) }
}

// MARK: - 健康度（纯函数）

enum NetHealth: Int { case unknown = 0, ok, degraded, down
    var label: String { [tr("采样中", "Sampling"), tr("正常", "OK"), tr("受影响", "Degraded"), tr("断网", "Offline")][rawValue] }
}

/// 阈值刻意放宽：海外目标经代理本来就抖（实测 99–1448ms），只有“多数失败”才算受影响，免得常驻告警。
func evaluateNetHealth(_ rows: [ProbeRow], wifi: WifiInfo?, proxies: [ProxyRow] = [], minSamples: Int = 3) -> (NetHealth, [String]) {
    let ready = rows.filter { $0.stats.sent >= minSamples }
    guard !ready.isEmpty || proxies.contains(where: { $0.samples >= minSamples }) else { return (.unknown, []) }
    func row(_ id: String) -> ProbeRow? { ready.first { $0.id == id } }
    var why: [String] = []

    let domestic = ["cn-direct", "cn-route"].compactMap(row)
    if !domestic.isEmpty && domestic.allSatisfy({ $0.stats.recentLost >= 3 }) { return (.down, [tr("国内目标连续 3 次都不通", "CN targets failed 3 times in a row")]) }

    if let r = row("cn-direct") {
        if r.stats.lossPct >= 10 { why.append(String(format: tr("国内直连丢包 %.0f%%", "CN direct loss %.0f%%"), r.stats.lossPct)) }
        else if r.stats.avg > 150 { why.append(tr("国内直连延迟 \(fmtMs(r.stats.avg))", "CN direct latency \(fmtMs(r.stats.avg))")) }
    }
    if let r = row("cn-route"), r.stats.lossPct >= 30 || r.stats.recentLost >= 3 { why.append(tr("经隧道访问国内不稳", "Unstable to CN via tunnel")) }
    if let r = row("os-route"), r.stats.lossPct >= 50 { why.append(String(format: tr("海外访问失败 %.0f%%", "Overseas failures %.0f%%"), r.stats.lossPct)) }
    if let r = row("dns") {
        if r.stats.recentLost >= 3 { why.append(tr("DNS 解析失败", "DNS lookup failed")) } else if r.stats.avg > 800 { why.append(tr("DNS 解析慢 \(fmtMs(r.stats.avg))", "DNS lookup slow \(fmtMs(r.stats.avg))")) }
    }
    // 代理端口：单个异常逐条写，2 个以上合并成一条免得刷屏
    let badProxies = proxies.compactMap { r in proxyProblem(r, minSamples: minSamples).map { (r, $0) } }
    if badProxies.count >= 2 {
        why.append(tr("\(badProxies.count) 个代理端口异常（", "\(badProxies.count) proxy ports failing (") + badProxies.map { ":\($0.0.endpoint.port)" }.joined(separator: " ") + tr("）", ")"))
    } else if let (r, msg) = badProxies.first {
        why.append(tr("代理 :\(r.endpoint.port)（\(r.endpoint.owner)）\(msg)", "Proxy :\(r.endpoint.port) (\(r.endpoint.owner)) \(msg)"))
    }
    for r in ready where r.id.hasPrefix("port-") || r.id.hasPrefix("custom-") {
        if r.stats.recentLost >= 3 { why.append(tr("\(r.spec.label) 不通（\(r.note)）", "\(r.spec.label) unreachable (\(r.note))")) }
    }
    if let w = wifi, wifiGrade(rssi: w.rssi, snr: w.snr) == .poor { why.append(tr("Wi-Fi 信号差（\(w.rssi) dBm，SNR \(w.snr)）", "Weak Wi-Fi signal (\(w.rssi) dBm, SNR \(w.snr))")) }
    return (why.isEmpty ? .ok : .degraded, why)
}

// MARK: - 套接字探测（IPv4）

func monotonicMs() -> Double {
    var t = timespec(); clock_gettime(CLOCK_MONOTONIC, &t)
    return Double(t.tv_sec) * 1000 + Double(t.tv_nsec) / 1e6
}

private func bindToInterface(_ fd: Int32, _ ifIndex: UInt32) {
    guard ifIndex != 0 else { return }
    var idx = ifIndex
    setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size))
}

private func ipv4Addr(_ host: String, port: UInt16) -> sockaddr_in? {
    var a = sockaddr_in()
    a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian
    return inet_pton(AF_INET, host, &a.sin_addr) == 1 ? a : nil
}

private func mapErrno(_ e: Int32) -> ProbeOutcome {
    switch e {
    case ECONNREFUSED: return .refused
    case EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ENETDOWN: return .unreachable(e)
    case ETIMEDOUT: return .timeout
    default: return .failed(String(cString: strerror(e)))
    }
}

func icmpChecksum(_ d: [UInt8]) -> UInt16 {
    var sum: UInt32 = 0, i = 0
    while i + 1 < d.count { sum += UInt32(d[i]) << 8 | UInt32(d[i + 1]); i += 2 }
    if i < d.count { sum += UInt32(d[i]) << 8 }
    while sum >> 16 != 0 { sum = (sum & 0xffff) + (sum >> 16) }
    return ~UInt16(sum & 0xffff)
}

/// Echo Request：type 8、id 固定、seq、4 字节随机 token + 标记。内核对 SOCK_DGRAM ICMP 可能改写 id，所以回包只认 seq + token。
func icmpEchoPacket(seq: UInt16, token: UInt32) -> [UInt8] {
    var p: [UInt8] = [8, 0, 0, 0, 0x52, 0x42, UInt8(seq >> 8), UInt8(seq & 0xff)]
    p += [UInt8(token >> 24), UInt8((token >> 16) & 0xff), UInt8((token >> 8) & 0xff), UInt8(token & 0xff)]
    p += Array("regressbar".utf8)
    let c = icmpChecksum(p)
    p[2] = UInt8(c >> 8); p[3] = UInt8(c & 0xff)
    return p
}

func icmpReplyMatches(_ buf: [UInt8], count n: Int, seq: UInt16, token: UInt32) -> Bool {
    var off = 0
    if n > 0 && (buf[0] >> 4) == 4 { off = Int(buf[0] & 0x0f) * 4 }     // macOS 的 ICMP 数据报套接字会带上 IP 头
    guard n >= off + 12, buf[off] == 0 else { return false }              // type 0 = Echo Reply
    let rs = UInt16(buf[off + 6]) << 8 | UInt16(buf[off + 7])
    let rt = UInt32(buf[off + 8]) << 24 | UInt32(buf[off + 9]) << 16 | UInt32(buf[off + 10]) << 8 | UInt32(buf[off + 11])
    return rs == seq && rt == token
}

func icmpPing(_ host: String, ifIndex: UInt32 = 0, timeout: Double = 1.5) -> ProbeOutcome {
    guard var addr = ipv4Addr(host, port: 0) else { return .failed(tr("地址无效", "Invalid address")) }
    let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
    if fd < 0 { return .failed(tr("无法创建 ICMP 套接字", "Cannot create ICMP socket")) }
    defer { close(fd) }
    bindToInterface(fd, ifIndex)
    var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1e6))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    let seq = UInt16.random(in: 1...60000), token = UInt32.random(in: 1...UInt32.max)
    let pkt = icmpEchoPacket(seq: seq, token: token)
    let t0 = monotonicMs()
    let sent = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, pkt, pkt.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    if sent < 0 { return mapErrno(errno) }
    var buf = [UInt8](repeating: 0, count: 512)
    while monotonicMs() - t0 < timeout * 1000 {
        let n = recv(fd, &buf, buf.count, 0)
        if n < 0 { return errno == EAGAIN || errno == EWOULDBLOCK ? .timeout : mapErrno(errno) }
        if icmpReplyMatches(buf, count: n, seq: seq, token: token) { return .ok(monotonicMs() - t0) }
    }
    return .timeout
}

func tcpProbe(_ host: String, _ port: UInt16, ifIndex: UInt32 = 0, timeout: Double = 3.0) -> ProbeOutcome {
    guard var addr = ipv4Addr(host, port: port) else { return .failed(tr("地址无效", "Invalid address")) }
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    if fd < 0 { return .failed(tr("无法创建套接字", "Cannot create socket")) }
    defer { close(fd) }
    bindToInterface(fd, ifIndex)
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    let t0 = monotonicMs()
    let r = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    if r == 0 { return .ok(monotonicMs() - t0) }
    if errno != EINPROGRESS { return mapErrno(errno) }
    var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    if poll(&p, 1, Int32(timeout * 1000)) <= 0 { return .timeout }
    var err: Int32 = 0, len = socklen_t(MemoryLayout<Int32>.size)
    getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
    return err == 0 ? .ok(monotonicMs() - t0) : mapErrno(err)
}

func dnsQueryPacket(id: UInt16, name: String) -> [UInt8] {
    var p: [UInt8] = [UInt8(id >> 8), UInt8(id & 0xff), 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]   // RD=1，1 个问题
    for label in name.split(separator: ".") { p.append(UInt8(label.utf8.count)); p += Array(label.utf8) }
    p += [0, 0, 1, 0, 1]                                                                       // 结尾、A、IN
    return p
}

/// 回包 id 一致、QR=1，且 RCODE 为 0(NOERROR) 或 3(NXDOMAIN)，才算解析链路是通的
func dnsReplyOutcome(_ buf: [UInt8], count n: Int, id: UInt16) -> ProbeOutcome? {
    guard n >= 12, buf[0] == UInt8(id >> 8), buf[1] == UInt8(id & 0xff), buf[2] & 0x80 != 0 else { return nil }
    let rcode = buf[3] & 0x0f
    return rcode == 0 || rcode == 3 ? .ok(0) : .failed(tr("DNS 返回码 \(rcode)", "DNS rcode \(rcode)"))
}

func dnsProbe(server: String, name: String = "www.baidu.com", timeout: Double = 1.5) -> ProbeOutcome {
    guard var addr = ipv4Addr(server, port: 53) else { return .failed(tr("地址无效", "Invalid address")) }
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    if fd < 0 { return .failed(tr("无法创建套接字", "Cannot create socket")) }
    defer { close(fd) }
    var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1e6))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    let id = UInt16.random(in: 1...65535)
    let q = dnsQueryPacket(id: id, name: name)
    let t0 = monotonicMs()
    let sent = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, q, q.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    if sent < 0 { return mapErrno(errno) }
    var buf = [UInt8](repeating: 0, count: 1500)
    while monotonicMs() - t0 < timeout * 1000 {
        let n = recv(fd, &buf, buf.count, 0)
        if n < 0 { return errno == EAGAIN || errno == EWOULDBLOCK ? .timeout : mapErrno(errno) }
        if let r = dnsReplyOutcome(buf, count: n, id: id) {
            if case .ok = r { return .ok(monotonicMs() - t0) }
            return r
        }
    }
    return .timeout
}

func runProbe(_ s: ProbeSpec, ifIndex: UInt32) -> ProbeOutcome {
    switch s.kind {
    case .icmp: return icmpPing(s.host, ifIndex: s.direct ? ifIndex : 0)
    case .tcp: return tcpProbe(s.host, s.port, ifIndex: s.direct ? ifIndex : 0)
    case .dns: return dnsProbe(server: s.host)
    case .proxy: return proxyProbe(port: s.port, proto: s.proxyProto ?? .http)
    }
}

// MARK: - 代理端口：识别协议 + 经代理的端到端探测
//
// 本机常有好几个代理同时在监听（Clash 的混合端口/SOCKS 端口、sail 的 HTTP 端口……），各自线路不同，质量也不同。
// 1. 识别：只对“进程名像代理软件 / 常见代理端口 / 系统代理设置里的端口”做协议探测，不碰别的本机服务。
//    SOCKS5 问候回 0x05 → 支持 SOCKS5；HTTP CONNECT 回 200/403/407/502/503/504 → 支持 HTTP 代理；两个都有 → 混合。
//    控制接口（Clash 的 :9097 回 405）、GUI 本地服务（:33331 回 404）两个都不是，自然被排除。
// 2. 质量：穿过该代理连 8.8.8.8:443 并发一个 TLS ClientHello，量到首字节的时间。
//    不能只量 CONNECT 的回复：实测 mihomo 收到 CONNECT 立刻回 200（0ms），根本没等上游连通，而 sail 要等（43ms）。

func be16(_ n: Int) -> [UInt8] { [UInt8((n >> 8) & 0xff), UInt8(n & 0xff)] }

let socksGreeting: [UInt8] = [5, 1, 0]       // 版本 5，1 种方法：无认证

enum SocksMethodReply: Equatable { case noAuth, needsAuth, other(UInt8), notSocks }

func parseSocksMethodReply(_ b: [UInt8]) -> SocksMethodReply {
    guard b.count >= 2, b[0] == 5 else { return .notSocks }
    return b[1] == 0 ? .noAuth : (b[1] == 0xff || b[1] == 2) ? .needsAuth : .other(b[1])
}

func socksConnectRequest(ipv4 host: String, port: UInt16) -> [UInt8]? {
    var a = in_addr()
    guard inet_pton(AF_INET, host, &a) == 1 else { return nil }
    return [5, 1, 0, 1] + withUnsafeBytes(of: a.s_addr) { Array($0) } + be16(Int(port))
}

func httpConnectRequest(host: String, port: UInt16) -> [UInt8] {
    Array("CONNECT \(host):\(port) HTTP/1.1\r\nHost: \(host):\(port)\r\n\r\n".utf8)
}

func parseHttpStatus(_ b: [UInt8]) -> Int? {
    guard b.count >= 12, Array(b[0..<7]) == Array("HTTP/1.".utf8), b[8] == 0x20,
          let d = String(bytes: b[9..<12], encoding: .ascii), let code = Int(d) else { return nil }
    return code
}

let httpProxyStatuses: Set<Int> = [200, 403, 407, 502, 503, 504]

func classifyProxy(socks: SocksMethodReply, httpStatus: Int?) -> (proto: ProxyProto, needsAuth: Bool)? {
    let socksOK: Bool = { if case .notSocks = socks { return false }; return true }()
    let httpOK = httpStatus.map { httpProxyStatuses.contains($0) } ?? false
    guard socksOK || httpOK else { return nil }
    let needsAuth = httpStatus == 407 || (socks == .needsAuth && !httpOK)
    return (socksOK && httpOK ? .mixed : socksOK ? .socks5 : .http, needsAuth)
}

/// 最小的 TLS 1.2 ClientHello（带 SNI）。服务器回 ServerHello(0x16) 或 Alert(0x15) 都说明线路是通的，只看首字节何时到。
func tlsClientHello(sni: String, random: [UInt8]) -> [UInt8] {
    let host = Array(sni.utf8)
    let sniEntry: [UInt8] = [0] + be16(host.count) + host
    var ext: [UInt8] = [0x00, 0x00] + be16(sniEntry.count + 2) + be16(sniEntry.count) + sniEntry
    let groups: [UInt8] = [0x00, 0x1d, 0x00, 0x17, 0x00, 0x18]
    ext += [0x00, 0x0a] + be16(groups.count + 2) + be16(groups.count) + groups
    ext += [0x00, 0x0b, 0x00, 0x02, 0x01, 0x00]
    let sigs: [UInt8] = [0x04, 0x03, 0x08, 0x04, 0x04, 0x01, 0x05, 0x03, 0x08, 0x05, 0x05, 0x01, 0x08, 0x06, 0x06, 0x01]
    ext += [0x00, 0x0d] + be16(sigs.count + 2) + be16(sigs.count) + sigs
    let ciphers: [UInt8] = [0xc0, 0x2b, 0xc0, 0x2f, 0xc0, 0x2c, 0xc0, 0x30, 0xcc, 0xa9, 0xcc, 0xa8, 0x00, 0x9c, 0x00, 0x9d, 0x00, 0x2f, 0x00, 0x35]
    var body: [UInt8] = [0x03, 0x03]
    body += random
    body.append(0x00)                                   // session id 长度 0
    body += be16(ciphers.count)
    body += ciphers
    body += [0x01, 0x00]                                // 压缩方法：只有 null
    body += be16(ext.count)
    body += ext
    var hs: [UInt8] = [0x01, UInt8((body.count >> 16) & 0xff)]
    hs += be16(body.count & 0xffff)
    hs += body
    var rec: [UInt8] = [0x16, 0x03, 0x01]
    rec += be16(hs.count)
    rec += hs
    return rec
}

func isTLSResponse(_ b: [UInt8]) -> Bool { b.count >= 2 && (b[0] == 0x16 || b[0] == 0x15) && b[1] == 0x03 }

struct Listener: Equatable { let host: String; let port: UInt16; let pid: Int32 }

/// 只要回环或通配地址上的监听（只监听 ::1 的连不上 127.0.0.1，跳过）
func listeners(from conns: [NetConn]) -> [Listener] {
    conns.filter { $0.state == "LISTEN" && $0.localPort != 0 && ["127.0.0.1", "*", "0.0.0.0", "localhost"].contains($0.localHost) }
        .map { Listener(host: $0.localHost, port: $0.localPort, pid: $0.pid) }
}

let proxyProcessRegex = try! NSRegularExpression(
    pattern: "mihomo|clash|verge|sail|v2ray|xray|sing-?box|hysteria|trojan|shadowsocks|sslocal|ss-local|naive|tuic|privoxy|squid|tinyproxy|surge|stash|proxifier",
    options: [.caseInsensitive])
let commonProxyPorts: Set<UInt16> = [1080, 1087, 1089, 7890, 7891, 7897, 7898, 7899, 8118, 10808, 10809, 20170, 20171, 20172]

func looksLikeProxyProcess(_ name: String) -> Bool {
    proxyProcessRegex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
}

struct ProxyCandidate: Equatable { let port: UInt16; let owner: String; let system: [String] }

func proxyCandidates(_ ls: [Listener], names: (Int32) -> String, system: SystemProxyInfo) -> [ProxyCandidate] {
    var seen: [UInt16: ProxyCandidate] = [:]
    for l in ls where seen[l.port] == nil {
        let owner = names(l.pid), sys = system.kinds(forPort: l.port)
        guard looksLikeProxyProcess(owner) || commonProxyPorts.contains(l.port) || !sys.isEmpty else { continue }
        seen[l.port] = ProxyCandidate(port: l.port, owner: owner, system: sys)
    }
    return seen.values.sorted { $0.port < $1.port }
}

struct ProxyEndpoint: Identifiable, Equatable {
    let port: UInt16
    let owner: String
    let proto: ProxyProto
    let needsAuth: Bool
    let system: [String]            // 系统代理设置里用了它的哪几种（HTTP/HTTPS/SOCKS），空 = 不是系统代理
    var id: UInt16 { port }
    var title: String { "\(proto.label) · \(owner)" }       // 协议在前：地方不够时被截断的应该是进程名，不是协议
}

/// 经代理的两条测试路径。不同代理用途不同：Clash 的混合端口国内外都转发，sail 只转发国内（实测对 8.8.8.8 超时，
/// 对 baidu/223.5.5.5 正常），所以每个代理都测国内和海外各一条，分别显示。
struct ProxyTarget { let key: String; let host: String; let port: UInt16; let sni: String }
let proxyTargets: [ProxyTarget] = [
    ProxyTarget(key: "cn", host: "223.5.5.5", port: 443, sni: "dns.alidns.com"),
    ProxyTarget(key: "os", host: "8.8.8.8", port: 443, sni: "dns.google"),
]

struct ProxyPath {
    var stats = ProbeStats()
    var history: [Double?] = []
    var note = ""
}

struct ProxyRow: Identifiable {
    let endpoint: ProxyEndpoint
    var cn = ProxyPath()
    var os = ProxyPath()
    var established = 0             // 这个端口当前的已建立连接数（被动统计）
    var rxRate: Double? = nil
    var txRate: Double? = nil
    var id: UInt16 { endpoint.port }
    var samples: Int { max(cn.stats.sent, os.stats.sent) }
}

/// 什么算“代理出问题”：
///  - 两条路径都连续 3 次不通 → 代理本身不可用；
///  - 某条路径窗口里成功过、现在连续 3 次不通 → 退化了；
///  - 某条路径从来没通过（如 sail 的海外）→ 那是它的用途，不告警。
func proxyProblem(_ r: ProxyRow, minSamples: Int = 3) -> String? {
    guard !r.endpoint.needsAuth, r.samples >= minSamples else { return nil }
    func down(_ p: ProxyPath) -> Bool { p.stats.sent >= minSamples && p.stats.recentLost >= 3 }
    func wasOK(_ p: ProxyPath) -> Bool { p.stats.sent > p.stats.lost }
    if down(r.cn) && down(r.os) { return tr("国内和海外都不通（\(r.os.note)）", "CN and overseas both unreachable (\(r.os.note))") }
    if down(r.os) && wasOK(r.os) { return tr("海外之前通、现在不通（\(r.os.note)）", "Overseas was reachable, now down (\(r.os.note))") }
    if down(r.cn) && wasOK(r.cn) { return tr("国内之前通、现在不通（\(r.cn.note)）", "CN was reachable, now down (\(r.cn.note))") }
    return nil
}

// ---- 套接字小工具（本机回环，阻塞式 + 截止时间）----

private func openLoopbackSocket(_ port: UInt16, timeout: Double) -> Int32? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    if fd < 0 { return nil }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))     // 对端先关闭时写入不能让整个应用收到 SIGPIPE
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    guard var a = ipv4Addr("127.0.0.1", port: port) else { close(fd); return nil }
    let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    if r != 0 {
        guard errno == EINPROGRESS else { close(fd); return nil }
        var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        var err: Int32 = 0, len = socklen_t(MemoryLayout<Int32>.size)
        guard poll(&p, 1, Int32(timeout * 1000)) > 0, getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0, err == 0 else { close(fd); return nil }
    }
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
    return fd
}

private func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
    var sent = 0
    while sent < bytes.count {
        let w = bytes.withUnsafeBytes { send(fd, $0.baseAddress!.advanced(by: sent), bytes.count - sent, 0) }
        if w <= 0 { return false }
        sent += w
    }
    return true
}

/// nil = 到截止时间还没有数据；空数组 = 对端关闭了连接
private func readSome(_ fd: Int32, max n: Int, deadlineMs: Double) -> [UInt8]? {
    let left = deadlineMs - monotonicMs()
    if left <= 0 { return nil }
    var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    if poll(&p, 1, Int32(left.rounded(.up))) <= 0 { return nil }
    var buf = [UInt8](repeating: 0, count: n)
    let r = recv(fd, &buf, n, 0)
    return r <= 0 ? [] : Array(buf[0..<r])
}

private func readExact(_ fd: Int32, _ n: Int, deadlineMs: Double) -> [UInt8]? {
    var acc: [UInt8] = []
    while acc.count < n {
        guard let r = readSome(fd, max: n - acc.count, deadlineMs: deadlineMs) else { return nil }
        if r.isEmpty { return acc }
        acc += r
    }
    return acc
}

func detectProxyProto(port: UInt16) -> (proto: ProxyProto, needsAuth: Bool)? {
    var socks = SocksMethodReply.notSocks
    if let fd = openLoopbackSocket(port, timeout: 1.0) {
        defer { close(fd) }
        if writeAll(fd, socksGreeting), let r = readSome(fd, max: 16, deadlineMs: monotonicMs() + 800) { socks = parseSocksMethodReply(r) }   // 真 SOCKS 立刻回；HTTP 代理会一直等，最多等 0.8s
    }
    var status: Int? = nil
    if let fd = openLoopbackSocket(port, timeout: 1.0) {
        defer { close(fd) }
        if writeAll(fd, httpConnectRequest(host: "8.8.8.8", port: 443)), let r = readSome(fd, max: 256, deadlineMs: monotonicMs() + 2000) { status = parseHttpStatus(r) }
    }
    return classifyProxy(socks: socks, httpStatus: status)
}

/// 经本机代理端口连 target 并发 TLS ClientHello，返回从开始到收到首字节的毫秒数。
func proxyProbe(port: UInt16, proto: ProxyProto, target: (host: String, port: UInt16) = ("8.8.8.8", 443),
                sni: String = "dns.google", timeout: Double = 4.0) -> ProbeOutcome {
    let t0 = monotonicMs(), deadline = t0 + timeout * 1000
    guard let fd = openLoopbackSocket(port, timeout: 1.0) else { return .refused }
    defer { close(fd) }

    if proto == .http {
        guard writeAll(fd, httpConnectRequest(host: target.host, port: target.port)) else { return .failed(tr("写入失败", "Write failed")) }
        var acc: [UInt8] = []
        let end = Array("\r\n\r\n".utf8)
        while !(acc.count >= 4 && (0...(acc.count - 4)).contains { Array(acc[$0..<$0 + 4]) == end }) {
            guard let r = readSome(fd, max: 512, deadlineMs: deadline) else { return .timeout }
            if r.isEmpty { return .failed(tr("代理关闭了连接", "Proxy closed the connection")) }
            acc += r
            if acc.count > 4096 { return .failed(tr("HTTP 回复过长", "HTTP reply too long")) }
        }
        guard let code = parseHttpStatus(acc) else { return .failed(tr("HTTP 回复无法解析", "Cannot parse HTTP reply")) }
        guard code == 200 else { return .failed(code == 407 ? tr("需要认证", "Auth required") : "HTTP \(code)") }
    } else {                                                   // socks5 / mixed 都走 SOCKS5
        guard writeAll(fd, socksGreeting) else { return .failed(tr("写入失败", "Write failed")) }
        guard let g = readExact(fd, 2, deadlineMs: deadline) else { return .timeout }
        switch parseSocksMethodReply(g) {
        case .noAuth: break
        case .needsAuth: return .failed(tr("需要认证", "Auth required"))
        default: return .failed(tr("不是 SOCKS5", "Not SOCKS5"))
        }
        guard let req = socksConnectRequest(ipv4: target.host, port: target.port), writeAll(fd, req) else { return .failed(tr("写入失败", "Write failed")) }
        guard let h = readExact(fd, 4, deadlineMs: deadline) else { return .timeout }
        guard h.count == 4, h[0] == 5 else { return .failed(tr("SOCKS 回复异常", "Bad SOCKS reply")) }
        guard h[1] == 0 else { return .failed(tr("SOCKS 拒绝(\(h[1]))", "SOCKS rejected (\(h[1]))")) }
        var rest = 0
        switch h[3] {
        case 1: rest = 6
        case 4: rest = 18
        case 3: guard let l = readExact(fd, 1, deadlineMs: deadline), l.count == 1 else { return .timeout }; rest = Int(l[0]) + 2
        default: return .failed(tr("SOCKS 回复异常", "Bad SOCKS reply"))
        }
        guard let tail = readExact(fd, rest, deadlineMs: deadline), tail.count == rest else { return .timeout }
    }

    let hello = tlsClientHello(sni: sni, random: (0..<32).map { _ in UInt8.random(in: 0...255) })
    guard writeAll(fd, hello) else { return .failed(tr("写入失败", "Write failed")) }
    guard let first = readSome(fd, max: 64, deadlineMs: deadline) else { return .timeout }
    if first.isEmpty { return .failed(tr("目标关闭了连接", "Target closed the connection")) }
    return isTLSResponse(first) ? .ok(monotonicMs() - t0) : .failed(tr("目标回复不是 TLS", "Target reply is not TLS"))
}

// MARK: - 按端口的被动统计（netstat -anv）

struct NetConn: Equatable {
    var proto: String
    var recvQ: UInt64, sendQ: UInt64
    var localHost: String, localPort: UInt16
    var foreignHost: String, foreignPort: UInt16
    var state: String
    var rx: UInt64, tx: UInt64
    var pid: Int32
}

/// netstat 的地址写法是 “主机.端口”（IPv4 与 IPv6 都是最后一个点分隔），通配符是 `*.*` / `*.8021`
func splitNetstatAddr(_ s: String) -> (host: String, port: UInt16) {
    guard let dot = s.lastIndex(of: ".") else { return (s, 0) }
    let port = String(s[s.index(after: dot)...])
    return (String(s[..<dot]), UInt16(port) ?? 0)
}

/// pid 列：旧版 netstat 是纯数字；新版（macOS 26 实测）是 “进程名:pid”，进程名里可能带空格（被拆成多个字段），取第一个以 “:数字” 结尾的字段。
func netstatPid(_ f: [Substring]) -> Int32? {
    if let p = Int32(f[10]) { return p }
    for i in 10..<min(f.count, 16) {
        if let colon = f[i].lastIndex(of: ":"), let p = Int32(f[i][f[i].index(after: colon)...]) { return p }
    }
    return nil
}

/// 列：proto recvq sendq local foreign state rxbytes txbytes rhiwat shiwat pid（新版为 进程名:pid）…
func parseNetstatAnv(_ text: String) -> [NetConn] {
    var out: [NetConn] = []
    for line in text.split(separator: "\n") {
        let f = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard f.count >= 12, f[0].hasPrefix("tcp"),
              let rq = UInt64(f[1]), let sq = UInt64(f[2]),
              let rx = UInt64(f[6]), let tx = UInt64(f[7]), let pid = netstatPid(f) else { continue }
        let l = splitNetstatAddr(String(f[3])), r = splitNetstatAddr(String(f[4]))
        out.append(NetConn(proto: String(f[0]), recvQ: rq, sendQ: sq, localHost: l.host, localPort: l.port,
                           foreignHost: r.host, foreignPort: r.port, state: String(f[5]), rx: rx, tx: tx, pid: pid))
    }
    return out
}

func isLoopbackHost(_ h: String) -> Bool { h == "::1" || h == "localhost" || h.hasPrefix("127.") }

var wellKnownPorts: [UInt16: String] { [
    22: "SSH", 53: "DNS", 80: "HTTP", 443: "HTTPS", 465: "SMTP", 587: "SMTP", 993: "IMAP",
    3306: "MySQL", 5432: "PostgreSQL", 6379: "Redis", 9200: "Elasticsearch", 27017: "MongoDB", 5223: tr("Apple 推送", "Apple Push"),
] }

enum PortRole: String { case server = "监听", client = "外连" }

struct PortRow: Identifiable, Equatable {
    var port: UInt16
    var role: PortRole
    var label: String = ""
    var procs: [String] = []          // 连接数最多的前 2 个进程名
    var established = 0
    var stalled = 0                   // SYN_SENT：握手发出去了没回应
    var closeWait = 0                 // 对端已关闭、本机还没关
    var remotes = 0                   // 不同的对端地址数（外连才有意义）
    var backlog: UInt64 = 0           // 收/发队列里积压的字节
    var rxRate: Double? = nil         // 本机收到，B/s
    var txRate: Double? = nil
    var id: String { "\(role.rawValue)-\(port)" }
    var rate: Double { (rxRate ?? 0) + (txRate ?? 0) }
}

struct TCPStates: Equatable {
    var established = 0, synSent = 0, closeWait = 0, finWait2 = 0, timeWait = 0, listen = 0
}

typealias BytePair = (rx: UInt64, tx: UInt64)

/// 归并规则：
///  - 本机端口在监听 → “监听”行，按本地端口归并（服务端那一端的 socket）。
///  - 回环连接的客户端那一端（对端是本机监听端口）→ 跳过，避免一条连接被算两次。
///  - 其余 → “外连”行，按对端端口归并（:443 就是所有 HTTPS）。
///  速率只看 ESTABLISHED；一条连接在上次采样里没出现，说明它是这段时间里新建的，增量就是它的全部字节。
///  已经在两次采样之间关闭的连接，它最后那点字节拿不到（会略微低估）。
///  rxScale：`netstat -v` 的 rxbytes 在 macOS 15 上是真实接收量的 2 倍（见 measureRxFactor），这里乘上校准系数（0.5）。
func aggregatePorts(prev: [String: BytePair]?, conns: [NetConn], dt: Double,
                    procName: (Int32) -> String, labels: [UInt16: String] = [:],
                    rxScale: Double = 1.0) -> (rows: [PortRow], cur: [String: BytePair], states: TCPStates) {
    struct Acc { var row: PortRow; var names: [String: Int] = [:]; var remotes = Set<String>(); var rx: UInt64 = 0; var tx: UInt64 = 0 }
    var states = TCPStates()
    var listen: [UInt16: Int32] = [:]
    for c in conns where c.state == "LISTEN" { states.listen += 1; if listen[c.localPort] == nil { listen[c.localPort] = c.pid } }

    var acc: [String: Acc] = [:]
    var cur: [String: BytePair] = [:]
    for c in conns where c.state != "LISTEN" {
        switch c.state {
        case "ESTABLISHED": states.established += 1
        case "SYN_SENT": states.synSent += 1
        case "CLOSE_WAIT": states.closeWait += 1
        case "FIN_WAIT_2": states.finWait2 += 1
        case "TIME_WAIT": states.timeWait += 1
        default: break
        }
        let role: PortRole, port: UInt16, owner: Int32
        if let lp = listen[c.localPort] { role = .server; port = c.localPort; owner = lp }
        else if isLoopbackHost(c.foreignHost) && listen[c.foreignPort] != nil { continue }
        else { role = .client; port = c.foreignPort; owner = c.pid }
        guard port != 0 else { continue }

        let key = "\(role.rawValue)-\(port)"
        var a = acc[key] ?? Acc(row: PortRow(port: port, role: role, label: labels[port] ?? wellKnownPorts[port] ?? ""))
        switch c.state {
        case "ESTABLISHED":
            a.row.established += 1
            a.row.backlog += c.recvQ + c.sendQ
            a.names[procName(owner), default: 0] += 1
            a.remotes.insert(c.foreignHost)
            let ck = "\(c.proto)|\(c.localHost):\(c.localPort)|\(c.foreignHost):\(c.foreignPort)"
            cur[ck] = (c.rx, c.tx)
            if prev != nil {
                let p = prev?[ck] ?? (0, 0)
                a.rx += c.rx >= p.rx ? c.rx - p.rx : c.rx      // 计数器回退按新连接处理
                a.tx += c.tx >= p.tx ? c.tx - p.tx : c.tx
            }
        case "SYN_SENT": a.row.stalled += 1; a.names[procName(owner), default: 0] += 1
        case "CLOSE_WAIT": a.row.closeWait += 1
        default: break
        }
        acc[key] = a
    }

    var rows: [PortRow] = []
    for (_, var a) in acc where a.row.established > 0 || a.row.stalled > 0 {
        a.row.procs = a.names.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(2).map { $0.key }
        a.row.remotes = a.remotes.count
        if prev != nil && dt > 0 { a.row.rxRate = Double(a.rx) * rxScale / dt; a.row.txRate = Double(a.tx) / dt }
        rows.append(a.row)
    }
    rows.sort { $0.rate != $1.rate ? $0.rate > $1.rate : $0.established != $1.established ? $0.established > $1.established : $0.port < $1.port }
    return (rows, cur, states)
}

/// 一对本机回环连接：客户端 → 服务端发 n 字节，服务端收满才返回。用来实测 netstat 的 rxbytes 与真实字节数的比例。
final class LoopbackPair {
    private(set) var listenPort: UInt16 = 0
    private(set) var clientPort: UInt16 = 0
    private var l: Int32 = -1, c: Int32 = -1, s: Int32 = -1

    init?() {
        var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        func port(_ fd: Int32) -> UInt16 {
            var b = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &b) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
            return UInt16(bigEndian: b.sin_port)
        }
        l = socket(AF_INET, SOCK_STREAM, 0)
        let bound = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(l, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard l >= 0, bound == 0, listen(l, 1) == 0 else { close(l); return nil }
        listenPort = port(l)
        var dst = a; dst.sin_port = listenPort.bigEndian
        c = socket(AF_INET, SOCK_STREAM, 0)
        let conn = withUnsafePointer(to: &dst) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(c, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard c >= 0, conn == 0 else { close(l); close(c); return nil }
        clientPort = port(c)
        s = accept(l, nil, nil)
        guard s >= 0 else { close(l); close(c); return nil }
    }

    deinit { for fd in [l, c, s] where fd >= 0 { close(fd) } }

    func send(_ n: Int) -> Bool {
        let rfd = s
        var got = 0
        let g = DispatchGroup(); g.enter()
        DispatchQueue.global().async {
            var buf = [UInt8](repeating: 0, count: 65536)
            while got < n { let r = recv(rfd, &buf, buf.count, 0); if r <= 0 { break }; got += r }
            g.leave()
        }
        let chunk = [UInt8](repeating: 0x78, count: 16384)
        var sent = 0
        while sent < n { let w = Foundation.send(c, chunk, min(chunk.count, n - sent), 0); if w <= 0 { break }; sent += w }
        _ = g.wait(timeout: .now() + 5)
        return sent == n && got == n
    }
}

/// netstat -v 的 rxbytes 在这台机器（macOS 15 / Darwin 24.6）上是真实接收量的 2 倍，txbytes 是准的：
///   实测：不限速下载 16,000,000 字节，抓到的最大 rxbytes 是 32,030,472 / 32,095,000；txbytes=121 恰好是 HTTP 请求大小；
///   回环上同样（server rx 12.1MB vs client tx 6.0MB）。别的系统版本可能不同，所以不写死，启动时用一对回环连接实测一次。
/// 返回 1 或 2；比例不接近整数（±10%）或套接字建不起来就返回 nil（调用方按 1 处理并在界面标注）。
func measureRxFactor(bytes: Int = 262_144) -> Double? {
    guard let pair = LoopbackPair(), pair.send(bytes),
          let text = runCapture("/usr/sbin/netstat", ["-anv", "-p", "tcp"]),
          let c = parseNetstatAnv(text).first(where: { $0.state == "ESTABLISHED" && $0.localPort == pair.listenPort && $0.foreignPort == pair.clientPort })
    else { return nil }
    let ratio = Double(c.rx) / Double(bytes)
    for f in [1.0, 2.0] where abs(ratio - f) <= 0.1 * f { return f }
    return nil
}

/// 同用户的进程 proc_name 直接可读；root 进程（Clash 的 mihomo、腾讯电脑管家等）读不出来，改用 `ps` 的命令名。
/// ps 只在碰到读不出的 pid 时才跑一次（约 20ms），结果缓存；pid 对应不上时显示 “pid N”。
final class ProcNameCache {
    private var cache: [Int32: String] = [:]
    private var psAt = Date.distantPast
    private var psNames: [Int32: String] = [:]

    func name(_ pid: Int32) -> String {
        if let n = cache[pid] { return n }
        var buf = [CChar](repeating: 0, count: 256)
        proc_name(pid, &buf, 256)
        var n = String(cString: buf)
        if n.isEmpty {
            if psNames[pid] == nil && Date().timeIntervalSince(psAt) > 30 { loadPs() }
            n = psNames[pid] ?? ""
        }
        if n.isEmpty { return "pid \(pid)" }       // 可能是刚退出的进程，不缓存，下次再试
        cache[pid] = n
        return n
    }

    private func loadPs() {
        psAt = Date()
        guard let t = runCapture("/bin/ps", ["-axo", "pid=,comm="]) else { return }
        psNames = parsePsComm(t)
    }
}

/// `ps -axo pid=,comm=` → pid → 命令名（comm 是完整路径，可能带空格，取最后一段）
func parsePsComm(_ text: String) -> [Int32: String] {
    var out: [Int32: String] = [:]
    for line in text.split(separator: "\n") {
        let t = line.drop(while: { $0 == " " })
        guard let sp = t.firstIndex(of: " "), let pid = Int32(t[..<sp]) else { continue }
        let comm = t[t.index(after: sp)...].trimmingCharacters(in: .whitespaces)
        if let base = comm.split(separator: "/").last { out[pid] = String(base) }
    }
    return out
}

// MARK: - 展示用的判断规则（纯函数，侧栏的颜色/文案都从这里来）

enum QualityLevel: Equatable { case good, warn, bad, unknown }

/// 延迟档位：< good 为好，< warn 为一般，其余为差；没有读数 = unknown
func latencyLevel(_ ms: Double?, good: Double, warn: Double) -> QualityLevel {
    guard let ms else { return .unknown }
    return ms < good ? .good : ms < warn ? .warn : .bad
}

/// 各探测行的档位阈值（毫秒）。经隧道的 TCP 握手要等代理链路，本来就比直连 ICMP 慢得多，所以阈值不同。
func probeThresholds(for id: String) -> (good: Double, warn: Double) {
    switch id {
    case "cn-direct": return (60, 150)
    case "cn-route", "os-route": return (150, 500)
    case "dns": return (50, 300)
    default: return (100, 300)
    }
}

/// 一行探测的档位：连续 3 次不通 = 差；丢包 ≥10% 最多算一般；否则看最近一次的延迟
func probeLevel(_ r: ProbeRow) -> QualityLevel {
    if r.stats.sent == 0 { return .unknown }
    if r.stats.recentLost >= 3 { return .bad }
    let t = probeThresholds(for: r.id)
    let l = latencyLevel(r.stats.last, good: t.good, warn: t.warn)
    if r.stats.lossPct >= 10 && l == .good { return .warn }
    return l == .unknown ? .warn : l          // 最近一次丢了：至少是“一般”
}

/// 代理的一条路径（国内或海外）此刻该怎么显示
enum ProxyPathState: Equatable {
    case sampling              // 还没有足够样本
    case ok(Double)            // 最近一次的首字节延迟
    case lastLost              // 之前通，最近一次丢了
    case broken                // 之前通，现在连续 3 次不通 → 红色告警
    case neverWorked           // 窗口里从来没通过（如 sail 的海外）→ 不是故障，写“不转发”
}

func proxyPathState(_ p: ProxyPath) -> ProxyPathState {
    let st = p.stats
    if st.sent == 0 { return .sampling }
    if st.lost == st.sent { return st.sent >= 3 ? .neverWorked : .sampling }
    if st.recentLost >= 3 { return .broken }
    if let l = st.last { return .ok(l) }
    return .lastLost
}

/// 代理首字节延迟的档位：经代理要走完整条链路，正常就是几百毫秒到一两秒
func proxyLatencyLevel(_ ms: Double) -> QualityLevel { latencyLevel(ms, good: 1500, warn: 3000) }

/// 把毫秒拆成大数字和单位：23 / ms，1448 → 1.4 / s
func splitMs(_ v: Double) -> (String, String) { v >= 1000 ? (String(format: "%.1f", v / 1000), "s") : (String(format: "%.0f", v), "ms") }

/// 条形图的长度比例：不超过 1，没有最大值时为 0
func barFraction(_ v: Double, max m: Double) -> Double { m > 0 ? Swift.min(Swift.max(v / m, 0), 1) : 0 }

// MARK: - 菜单栏读数（纯函数）

/// 菜单栏上网络那一段显示什么：延迟（默认，国内直连 ICMP 的往返时间）/ 实时速率 / 不显示
enum NetBarMode: String, CaseIterable {
    case latency, latencyText, rate, off
    var label: String {
        switch self {
        case .latency: return tr("延迟 + 走势", "Latency + trend")
        case .latencyText: return tr("延迟（仅数字，最省地方）", "Latency (number only, compact)")
        case .rate: return tr("速率", "Rate")
        case .off: return tr("不显示", "Hidden")
        }
    }
}

struct NetBarReading: Equatable {
    var text: String                 // 走势线右边的数字：23ms / ↓1.2M ↑35K / 断网
    var health: NetHealth
    var values: [Double?]            // 走势线数据；延迟模式里 nil = 这次丢了；速率模式里是总速率 B/s
    var isRate: Bool
    var showSpark = true             // false = 只显示数字，不画走势线（最省菜单栏地方）
}

/// 最短的延迟写法：23ms、8ms、1.4s
func fmtMsShort(_ v: Double) -> String { v >= 1000 ? String(format: "%.1fs", v / 1000) : String(format: "%.0fms", v) }

/// 最短的速率写法：1.2M、345K、0K
func fmtRateShort(_ b: Double) -> String {
    let mb = b / 1_048_576
    return mb >= 1 ? String(format: "%.1fM", mb) : String(format: "%.0fK", b / 1024)
}

/// 总体网络状况只看一个数：国内直连 ICMP（走物理网卡，不受隧道/代理影响），没有就用经隧道的国内 TCP。
/// 断网时直接写“断网”；这次丢包写“丢包”；还没样本写“…”。health 决定颜色（受影响 = 橙、断网 = 红）。
func netBarReading(mode: NetBarMode, net: NetworkStatus, rates: [Double]) -> NetBarReading? {
    switch mode {
    case .off:
        return nil
    case .latency, .latencyText:
        let spark = mode == .latency
        let row = net.probes.first { $0.id == "cn-direct" } ?? net.probes.first { $0.id == "cn-route" }
        guard let r = row, r.stats.sent > 0 else { return NetBarReading(text: "…", health: .unknown, values: [], isRate: false, showSpark: spark) }
        let text = net.health == .down ? tr("断网", "Offline") : (r.stats.last.map(fmtMsShort) ?? tr("丢包", "Loss"))
        return NetBarReading(text: text, health: net.health, values: r.history, isRate: false, showSpark: spark)
    case .rate:
        guard let p = net.ifaces.first(where: { $0.role == "物理" }) ?? net.ifaces.first, let rx = p.rx, let tx = p.tx else {
            return NetBarReading(text: "…", health: net.health, values: rates.map { Optional($0) }, isRate: true)
        }
        let text = net.health == .down ? tr("断网", "Offline") : "↓\(fmtRateShort(rx)) ↑\(fmtRateShort(tx))"
        return NetBarReading(text: text, health: net.health, values: rates.map { Optional($0) }, isRate: true)
    }
}

// MARK: - 子进程

func runCapture(_ path: String, _ args: [String]) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return nil }
    let d = pipe.fileHandleForReading.readDataToEndOfFile()     // 先读完再等退出，输出超过管道缓冲（64KB）时不会死锁
    p.waitUntilExit()
    return String(data: d, encoding: .utf8)
}

// MARK: - 状态与采样器

struct NetworkStatus {
    var wifi: WifiInfo? = nil
    var defaultIface = ""
    var physical: String? = nil
    var tunnel = false
    var ifaces: [IfaceRate] = []
    var probes: [ProbeRow] = []
    var proxies: [ProxyRow] = []
    var ports: [PortRow] = []
    var states = TCPStates()
    var health: NetHealth = .unknown
    var reasons: [String] = []
    var configWarnings: [String] = []
    var rxFactor: Double? = nil        // netstat rxbytes 的实测倍数（本机为 2）
    var updated: Date? = nil
}

/// 调用方保证同一时刻只有一个 cycle 在跑（AppDelegate 里有 netBusy 闸门）；cycle 会阻塞最多约 3 秒，要放后台队列。
final class NetworkSampler {
    private var windows: [String: ProbeWindow] = [:]
    private var specs: [String: ProbeSpec] = [:]
    private var order: [String] = []
    private var prevIf: [String: IfCounters] = [:]
    private var prevIfT: Date? = nil
    private var prevConn: [String: BytePair]? = nil
    private var prevConnT: Date? = nil
    private var routes: [RouteEntry] = []
    private var routesAt = Date.distantPast
    private let procNames = ProcNameCache()
    private var rxScale: Double? = nil         // 1 / measureRxFactor()；还没校准为 nil
    private var proxyEndpoints: [ProxyEndpoint] = []
    private var proxyWindows: [UInt16: [String: ProbeWindow]] = [:]
    private var proxiesAt = Date.distantPast
    private var serverRows: [UInt16: PortRow] = [:]
    private var config: NetConfig
    private(set) var last = NetworkStatus()

    init() {
        let (c, w) = loadNetConfig()
        config = c; last.configWarnings = w
    }

    private func refreshRoutes(_ now: Date) {
        guard now.timeIntervalSince(routesAt) >= 30 else { return }
        routesAt = now
        if let t = runCapture("/usr/sbin/netstat", ["-rn", "-f", "inet"]) { routes = parseDefaultRoutes(t) }
    }

    /// proxyProbes 缺省等于 probes；代理探测会真的经代理连到 8.8.8.8:443，频率由调用方单独控制（比全局探测更稀）
    func cycle(probes: Bool, ports: Bool, proxyProbes: Bool? = nil, now: Date = Date()) -> NetworkStatus {
        refreshRoutes(now)
        var st = last
        st.defaultIface = routes.first?.iface ?? ""
        st.tunnel = isTunnelIface(st.defaultIface)
        st.physical = physicalIface(routes)
        st.wifi = readWifi()

        // 网卡速率：物理出口 + 隧道（如果默认路由走隧道）
        let cur = readIfCounters()
        let dt = prevIfT.map { now.timeIntervalSince($0) } ?? 0
        var names: [(String, String)] = []
        if let p = st.physical { names.append((p, "物理")) }
        if st.tunnel { names.append((st.defaultIface, "隧道")) }
        st.ifaces = names.map { (n: String, role: String) -> IfaceRate in
            guard dt > 0, dt < 120, let a = prevIf[n], let b = cur[n] else { return IfaceRate(name: n, role: role, rx: nil, tx: nil) }
            return IfaceRate(name: n, role: role, rx: Double(counterDelta(prev: a.rx, cur: b.rx)) / dt,
                             tx: Double(counterDelta(prev: a.tx, cur: b.tx)) / dt)
        }
        prevIf = cur; prevIfT = now

        if probes { runProbes(&st) }
        if proxyProbes ?? probes { refreshProxies(now); runProxyProbes() }
        if ports { samplePorts(&st, now: now) }

        let rows = order.compactMap { id -> ProbeRow? in
            guard let w = windows[id], let s = specs[id] else { return nil }
            return ProbeRow(spec: s, stats: w.stats(), history: Array(w.samples.suffix(30)), note: w.lastNote)
        }
        st.probes = rows
        st.proxies = proxyEndpoints.map { e in
            func path(_ key: String) -> ProxyPath {
                let w = proxyWindows[e.port]?[key] ?? ProbeWindow()
                return ProxyPath(stats: w.stats(), history: Array(w.samples.suffix(30)), note: w.lastNote)
            }
            var r = ProxyRow(endpoint: e, cn: path("cn"), os: path("os"))
            if let pr = serverRows[e.port] { r.established = pr.established; r.rxRate = pr.rxRate; r.txRate = pr.txRate }
            return r
        }
        (st.health, st.reasons) = evaluateNetHealth(rows, wifi: st.wifi, proxies: st.proxies)
        st.updated = now
        last = st
        return st
    }

    private func runProbes(_ st: inout NetworkStatus) {
        let plan = buildProbePlan(tunnel: st.tunnel, nameserver: readResolvConfNameserver(), custom: config.targets)
        let ifIndex = st.physical.map { if_nametoindex($0) } ?? 0
        var results = [String: ProbeOutcome]()
        let lock = NSLock(), group = DispatchGroup()
        for s in plan {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                let r = runProbe(s, ifIndex: ifIndex)
                lock.lock(); results[s.id] = r; lock.unlock()
                group.leave()
            }
        }
        group.wait()
        order = plan.map { $0.id }
        for s in plan {
            specs[s.id] = s
            windows[s.id, default: ProbeWindow()].add(results[s.id] ?? .failed(tr("无结果", "No result")))
        }
    }

    /// 每 60s（或第一次）重新发现一遍：监听表 → 候选 → 逐个识别协议（并发，最慢约 2s）
    private func refreshProxies(_ now: Date) {
        guard now.timeIntervalSince(proxiesAt) >= 60 else { return }
        proxiesAt = now
        guard let text = runCapture("/usr/sbin/netstat", ["-anv", "-p", "tcp"]) else { return }
        let sys = readSystemProxyInfo()
        let cands = proxyCandidates(listeners(from: parseNetstatAnv(text)), names: procNames.name, system: sys)
        var found: [UInt16: (ProxyProto, Bool)] = [:]
        let lock = NSLock(), group = DispatchGroup()
        for c in cands {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                if let d = detectProxyProto(port: c.port) { lock.lock(); found[c.port] = (d.proto, d.needsAuth); lock.unlock() }
                group.leave()
            }
        }
        group.wait()
        proxyEndpoints = cands.compactMap { c in
            found[c.port].map { ProxyEndpoint(port: c.port, owner: c.owner, proto: $0.0, needsAuth: $0.1, system: c.system) }
        }.sorted { ($0.system.isEmpty ? 1 : 0, $0.port) < ($1.system.isEmpty ? 1 : 0, $1.port) }
        let alive = Set(proxyEndpoints.map { $0.port })
        proxyWindows = proxyWindows.filter { alive.contains($0.key) }
    }

    private func runProxyProbes() {
        var results = [String: ProbeOutcome]()          // "端口|目标"
        let lock = NSLock(), group = DispatchGroup()
        for e in proxyEndpoints where !e.needsAuth {
            for t in proxyTargets {
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    let r = proxyProbe(port: e.port, proto: e.proto, target: (t.host, t.port), sni: t.sni)
                    lock.lock(); results["\(e.port)|\(t.key)"] = r; lock.unlock()
                    group.leave()
                }
            }
        }
        group.wait()
        for e in proxyEndpoints {
            for t in proxyTargets {
                if let r = results["\(e.port)|\(t.key)"] { proxyWindows[e.port, default: [:]][t.key, default: ProbeWindow()].add(r) }
            }
        }
    }

    private func readResolvConfNameserver() -> String? {
        (try? String(contentsOfFile: "/etc/resolv.conf", encoding: .utf8)).flatMap(parseNameserver)
    }

    private func samplePorts(_ st: inout NetworkStatus, now: Date) {
        func read() -> [NetConn]? { runCapture("/usr/sbin/netstat", ["-anv", "-p", "tcp"]).map(parseNetstatAnv) }
        var proxyLabel: [UInt16: String] = [:]
        for e in proxyEndpoints { proxyLabel[e.port] = (e.system.isEmpty ? tr("代理", "Proxy") : tr("系统代理", "System proxy")) + " · " + e.proto.label }
        if rxScale == nil {                              // 第一次：实测 rxbytes 的倍数；失败就按 1 并在界面标注
            if let f = measureRxFactor() { rxScale = 1 / f; st.rxFactor = f }
            else { rxScale = 1; st.rxFactor = nil; st.configWarnings.append(tr("rx 校准失败，下行速率可能偏高", "rx calibration failed; download rate may read high")) }
        }
        if prevConn == nil, let first = read() {         // 第一次没有基线：先采一次，隔 1 秒再采
            prevConn = aggregatePorts(prev: nil, conns: first, dt: 0, procName: procNames.name).cur
            prevConnT = Date()
            Thread.sleep(forTimeInterval: 1.0)
        }
        guard let conns = read() else { return }
        let t = Date()
        let dt = prevConnT.map { t.timeIntervalSince($0) } ?? 0
        let r = aggregatePorts(prev: prevConn, conns: conns, dt: dt, procName: procNames.name, labels: proxyLabel, rxScale: rxScale ?? 1)
        prevConn = r.cur; prevConnT = t
        st.ports = Array(r.rows.prefix(8)); st.states = r.states
        serverRows = Dictionary(r.rows.filter { $0.role == .server }.map { ($0.port, $0) }, uniquingKeysWith: { a, _ in a })
    }
}

// MARK: - 自测用的假代理服务器（真实回环套接字）

final class FakeProxyServer {
    enum Mode { case mixed, httpOnly, socksOnly, notProxy }
    let mode: Mode
    let latencyMs: Int
    private(set) var port: UInt16 = 0
    private var lfd: Int32 = -1

    init?(mode: Mode, latencyMs: Int) {
        self.mode = mode; self.latencyMs = latencyMs
        lfd = socket(AF_INET, SOCK_STREAM, 0)
        guard lfd >= 0, var a = ipv4Addr("127.0.0.1", port: 0) else { return nil }
        let bound = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(lfd, 16) == 0 else { close(lfd); return nil }
        var b = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &b) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(lfd, $0, &len) } }
        port = UInt16(bigEndian: b.sin_port)
        let fd = lfd
        DispatchQueue.global().async { [self] in
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { break }
                DispatchQueue.global().async { self.handle(c) }
            }
        }
    }

    func stop() { shutdown(lfd, SHUT_RDWR); close(lfd) }

    private func handle(_ c: Int32) {
        defer { close(c) }
        var on: Int32 = 1
        setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var buf = [UInt8](repeating: 0, count: 4096)
        guard recv(c, &buf, 1, 0) == 1 else { return }
        let first = buf[0]
        func skip(_ k: Int) { var got = 0; while got < k { let r = recv(c, &buf, k - got, 0); if r <= 0 { return }; got += r } }
        func reply(_ b: [UInt8]) { _ = send(c, b, b.count, 0) }
        func fakeServerHello() {
            if recv(c, &buf, buf.count, 0) <= 0 { return }          // 客户端的 ClientHello
            if latencyMs > 0 { usleep(UInt32(latencyMs) * 1000) }    // 模拟上游链路的耗时
            reply([0x16, 0x03, 0x03, 0x00, 0x02, 0x02, 0x00])
        }
        switch (mode, first) {
        case (.mixed, 5), (.socksOnly, 5):
            skip(2); reply([5, 0]); skip(10); reply([5, 0, 0, 1, 0, 0, 0, 0, 0, 0]); fakeServerHello()
        case (.mixed, 0x43), (.httpOnly, 0x43):                      // "C"ONNECT
            var acc = [first]
            while !(acc.count >= 4 && Array(acc.suffix(4)) == Array("\r\n\r\n".utf8)) {
                let r = recv(c, &buf, 1, 0); if r <= 0 { return }; acc.append(buf[0])
            }
            reply(Array("HTTP/1.1 200 Connection established\r\n\r\n".utf8)); fakeServerHello()
        case (.notProxy, _):
            _ = recv(c, &buf, buf.count, 0)
            reply(Array("HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\n\r\n".utf8))
        default: return                                              // 不认的协议：直接关闭，和只支持一种协议的真实代理一样
        }
    }
}

// MARK: - 自测

func runNetworkSelfTest() -> Bool {
    var ok = true
    func check(_ name: String, _ cond: Bool) { if !cond { print("FAIL  \(name)"); ok = false } else { print("ok    \(name)") } }

    // 探测窗口统计
    var w = ProbeWindow(capacity: 5)
    [ProbeOutcome.ok(10), .ok(20), .timeout, .ok(30), .ok(100)].forEach { w.add($0) }
    var s = w.stats()
    check("窗口：丢包率 1/5 = 20%", s.sent == 5 && s.lost == 1 && abs(s.lossPct - 20) < 0.001)
    check("窗口：平均 40ms，最近一次 100ms", abs(s.avg - 40) < 0.001 && s.last == 100)
    check("窗口：抖动 = 相邻成功样本差的平均 (10+10+70)/3", abs(s.jitter - 30) < 0.001)
    check("窗口：p95 取最大的那个样本", s.p95 == 100)
    w.add(.timeout); w.add(.timeout); w.add(.timeout)
    s = w.stats()
    check("窗口：容量 5，最近 3 次全丢", s.sent == 5 && s.recentLost == 3 && s.last == nil)
    check("窗口：最近一次失败原因保留", w.lastNote == "超时")
    check("窗口：空窗口不崩", ProbeWindow().stats().sent == 0)

    // 路由
    let routeText = """
    Routing tables

    Internet:
    Destination        Gateway            Flags               Netif Expire
    default            utun5              UScg                utun5
    default            192.168.1.1     UGScIg                en0
    192.168.1/24      link#11            UCS                   en0      !
    """
    let routes = parseDefaultRoutes(routeText)
    check("路由：解析出 2 条 default，第一条是隧道", routes.count == 2 && routes[0].iface == "utun5" && !routes[0].scoped)
    check("路由：第二条带 ifscope，网关 192.168.1.1", routes[1].iface == "en0" && routes[1].scoped && routes[1].gateway == "192.168.1.1")
    check("路由：物理出口是 en0，utun 判为隧道", physicalIface(routes) == "en0" && isTunnelIface("utun5") && !isTunnelIface("en0"))
    check("路由：没有隧道时物理出口就是默认路由", physicalIface([RouteEntry(iface: "en1", gateway: "1.1.1.1", scoped: false)]) == "en1")

    // 网卡计数器回绕
    check("计数器：正常增量", counterDelta(prev: 100, cur: 600) == 500)
    check("计数器：32 位回绕", counterDelta(prev: 0xFFFF_FFF0, cur: 0x10) == 0x20)

    // Wi-Fi
    check("Wi-Fi：-37dBm/SNR58 优", wifiGrade(rssi: -37, snr: 58) == .good)
    check("Wi-Fi：-68dBm/SNR25 良", wifiGrade(rssi: -68, snr: 25) == .fair)
    check("Wi-Fi：-80dBm 差；信号尚可但 SNR 低也差", wifiGrade(rssi: -80, snr: 15) == .poor && wifiGrade(rssi: -55, snr: 12) == .poor)

    // netstat 解析与端口归并
    let ns = """
    Active Internet connections (including servers)
    Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)          rxbytes      txbytes  rhiwat  shiwat    pid   epid state  options           gencnt    flags   flags1 usecnt rtncnt fltrs
    tcp4       0      0  127.0.0.1.8000         *.*                    LISTEN                 0            0  131072  131072    700      0 00180 00000000 0000000000000001 00000000 04000900      1      0 000000
    tcp4       0      0  127.0.0.1.8000         127.0.0.1.51185        ESTABLISHED         5000         9000  131072  131072    700      0 00102 00000000 0000000000000002 00000000 04000900      1      0 000000
    tcp4       0      0  127.0.0.1.51185        127.0.0.1.8000         ESTABLISHED         9000         5000  131072  131072    801      0 00102 00000000 0000000000000003 00000000 04000900      1      0 000000
    tcp4       0     80  192.168.255.10.52575   101.126.13.31.443      ESTABLISHED       400000        20000  131072  131072    900      0 00102 00000000 0000000000000004 00000000 04000900      1      0 000000
    tcp4       0      0  192.168.255.10.52576   101.126.13.32.443      ESTABLISHED       100000        10000  131072  131072    900      0 00102 00000000 0000000000000005 00000000 04000900      1      0 000000
    tcp4       0      0  192.168.255.10.52578   38.209.68.205.443      SYN_SENT               0            0  131072  131072    900      0 00184 00000000 0000000000000006 00000000 04000900      2      0 000000
    tcp6       0      0  ::1.6379               *.*                    LISTEN                 0            0  131072  131072    710      0 00180 00000000 0000000000000007 00000000 04000900      1      0 000000
    tcp4       6   4096  127.0.0.1.9097         127.0.0.1.52210        CLOSE_WAIT        100000       200000  131072  131072    900      0 00102 00000000 0000000000000008 00000000 04000900      1      0 000000
    tcp4       0      0  10.0.0.2.60001         10.9.9.9.5432          ESTABLISHED         1000         2000  131072  131072    900      0 00102 00000000 0000000000000009 00000000 04000900      1      0 000000
    tcp4       0      0  10.0.0.2.60002         10.9.9.9.5432          TIME_WAIT              0            0  131072  131072      0      0 00102 00000000 000000000000000a 00000000 04000900      1      0 000000
    garbage line that is not netstat
    """
    let conns = parseNetstatAnv(ns)
    check("netstat：解析 10 行，丢弃表头和垃圾行", conns.count == 10)
    check("netstat：地址拆分（IPv4 / IPv6 / 通配符）", splitNetstatAddr("127.0.0.1.8000") == ("127.0.0.1", 8000) && splitNetstatAddr("::1.6379") == ("::1", 6379) && splitNetstatAddr("*.*") == ("*", 0))
    check("netstat：字段对位（rx/tx/pid/队列）", conns[3].rx == 400000 && conns[3].tx == 20000 && conns[3].pid == 900 && conns[3].sendQ == 80)
    let newFmt = parseNetstatAnv("""
    tcp4       0      0  127.0.0.1.54528        127.0.0.1.54529        ESTABLISHED       525172            0  702376  146988       python3.13:31866  00002 00000000 00000000002c6b06 00000080 01000800      2      0 000000
    tcp4       0      0  10.0.0.2.50000         17.1.2.3.443           ESTABLISHED          100           50  131072  131072  Google Chrome H:4242  00102 00000000 00000000002c6b07 00000080 01000800      2      0 000000
    """)
    check("netstat：新版 “进程名:pid” 列（名字带空格也行）", newFmt.count == 2 && newFmt[0].pid == 31866 && newFmt[0].rx == 525172 && newFmt[1].pid == 4242)
    let names: (Int32) -> String = { ["700": "uvicorn", "801": "curl", "900": "Google Chrome", "710": "redis"]["\($0)"] ?? "pid \($0)" }
    let first = aggregatePorts(prev: nil, conns: conns, dt: 0, procName: names)
    check("归并：没有基线时速率为 nil", first.rows.allSatisfy { $0.rxRate == nil })
    check("连接状态计数", first.states == TCPStates(established: 5, synSent: 1, closeWait: 1, finWait2: 0, timeWait: 1, listen: 2))
    let server = first.rows.first { $0.role == .server && $0.port == 8000 }
    check("归并：8000 是监听行，只数服务端那一端（客户端那一端不重复计）", server?.established == 1 && server?.procs == ["uvicorn"])
    check("归并：回环客户端的临时端口 51185 不单独成行", !first.rows.contains { $0.port == 51185 })
    let https = first.rows.first { $0.role == .client && $0.port == 443 }
    check("归并：:443 外连 2 条已建立 + 1 条握手卡住，标签 HTTPS，2 个远端", https?.established == 2 && https?.stalled == 1 && https?.label == "HTTPS" && https?.remotes == 2)
    check("归并：队列积压字节计入", https?.backlog == 80)
    check("归并：:5432 标签 PostgreSQL", first.rows.first { $0.port == 5432 }?.label == "PostgreSQL")
    check("归并：只有 CLOSE_WAIT 的端口不出现在表里（但计入状态）", !first.rows.contains { $0.port == 9097 } && !first.rows.contains { $0.port == 52210 })

    // 速率：两次采样间隔 2 秒，8000 的服务端 socket rx 5000→7000、tx 9000→13000；:443 的 400000→404000 / 100000→100000，新连接 52579 全额计
    var later = conns
    later[1].rx = 7000; later[1].tx = 13000
    later[3].rx = 404_000
    later.append(NetConn(proto: "tcp4", recvQ: 0, sendQ: 0, localHost: "192.168.255.10", localPort: 52579, foreignHost: "101.126.13.33", foreignPort: 443,
                         state: "ESTABLISHED", rx: 6000, tx: 0, pid: 900))
    let second = aggregatePorts(prev: first.cur, conns: later, dt: 2, procName: names)
    let s8000 = second.rows.first { $0.port == 8000 }
    check("速率：8000 rx 1000 B/s、tx 2000 B/s", s8000?.rxRate == 1000 && s8000?.txRate == 2000)
    let s443 = second.rows.first { $0.port == 443 }
    check("速率：:443 外连 rx (4000+6000)/2=5000 B/s，新连接按全额", s443?.rxRate == 5000 && s443?.txRate == 0)
    check("排序：速率高的在前", second.rows.first?.port == 443)
    var reset = conns; reset[3].rx = 10
    let third = aggregatePorts(prev: first.cur, conns: reset, dt: 1, procName: names)
    check("速率：计数器回退按新连接处理，不出现负数/溢出", (third.rows.first { $0.port == 443 }?.rxRate ?? -1) >= 0)

    // 健康度
    func row(_ id: String, _ outcomes: [ProbeOutcome]) -> ProbeRow {
        var win = ProbeWindow(); outcomes.forEach { win.add($0) }
        return ProbeRow(spec: ProbeSpec(id: id, label: id, kind: .tcp, host: "1.1.1.1", port: 1, direct: false), stats: win.stats(), history: [], note: win.lastNote)
    }
    let good = [ProbeOutcome.ok(25), .ok(30), .ok(22), .ok(27)]
    let bad = [ProbeOutcome.timeout, .timeout, .timeout, .timeout]
    let wifiGood = WifiInfo(iface: "en0", rssi: -37, noise: -95, txRate: 866, channel: 149)
    check("健康：样本不足 → 采样中", evaluateNetHealth([row("cn-direct", [.ok(20)])], wifi: nil).0 == .unknown)
    check("健康：全部正常 → 正常", evaluateNetHealth([row("cn-direct", good), row("cn-route", good), row("os-route", good)], wifi: wifiGood).0 == .ok)
    check("健康：国内两路都连续不通 → 断网", evaluateNetHealth([row("cn-direct", bad), row("cn-route", bad), row("os-route", good)], wifi: wifiGood).0 == .down)
    check("健康：海外偶尔慢不告警（实测 99–1448ms 本来就抖）", evaluateNetHealth([row("cn-direct", good), row("os-route", [.ok(1448), .ok(99), .ok(510), .ok(1034)])], wifi: wifiGood).0 == .ok)
    check("健康：海外多数失败 → 受影响", evaluateNetHealth([row("cn-direct", good), row("os-route", [.timeout, .timeout, .ok(100), .timeout])], wifi: wifiGood).0 == .degraded)
    check("健康：国内直连丢包 25% → 受影响并写明原因", { let r = evaluateNetHealth([row("cn-direct", [.ok(20), .timeout, .ok(20), .ok(20)])], wifi: wifiGood); return r.0 == .degraded && r.1.first?.contains("丢包") == true }())
    check("健康：代理端口不通 → 受影响并带失败原因", { let r = evaluateNetHealth([row("cn-direct", good), row("port-7898", [.refused, .refused, .refused])], wifi: wifiGood); return r.0 == .degraded && r.1.first?.contains("拒绝连接") == true }())
    check("健康：Wi-Fi 信号差 → 受影响", evaluateNetHealth([row("cn-direct", good)], wifi: WifiInfo(iface: "en0", rssi: -82, noise: -90, txRate: 20, channel: 6)).0 == .degraded)
    check("健康：DNS 解析慢 → 受影响", evaluateNetHealth([row("cn-direct", good), row("dns", [.ok(900), .ok(950), .ok(1000)])], wifi: wifiGood).0 == .degraded)

    // 探测计划与禁止名单
    let plan = buildProbePlan(tunnel: true, nameserver: "127.0.0.1", custom: [])
    check("计划：隧道在时 4 项（代理端口另有一整块），国内直连绑定物理网卡", plan.map { $0.id } == ["cn-direct", "cn-route", "os-route", "dns"] && plan[0].direct)
    check("计划：没有隧道时标签不带路径", buildProbePlan(tunnel: false, nameserver: nil, custom: []).first?.label == "国内 ICMP")
    probeForbiddenHosts.insert("192.0.2.1")
    check("禁止名单：192.0.2.1 不允许探测", !probeAllowed("192.0.2.1") && probeAllowed("223.5.5.5"))
    let forbiddenSpec = ProbeSpec(id: "x", label: "x", kind: .tcp, host: "192.0.2.1", port: 5432, direct: false)
    check("计划：即使被塞进 custom，禁止主机也会被过滤", buildProbePlan(tunnel: false, nameserver: nil, custom: [forbiddenSpec]).allSatisfy { $0.host != "192.0.2.1" })

    // 代理：纯函数
    check("SOCKS：问候回 05 00 = 无认证，05 FF = 要认证，非 05 开头 = 不是 SOCKS", parseSocksMethodReply([5, 0]) == .noAuth && parseSocksMethodReply([5, 0xff]) == .needsAuth && parseSocksMethodReply([0x48, 0x54]) == .notSocks && parseSocksMethodReply([5]) == .notSocks)
    check("SOCKS：CONNECT 8.8.8.8:443 的请求字节", socksConnectRequest(ipv4: "8.8.8.8", port: 443) == [5, 1, 0, 1, 8, 8, 8, 8, 0x01, 0xBB] && socksConnectRequest(ipv4: "dns.google", port: 443) == nil)
    check("HTTP：状态码解析", parseHttpStatus(Array("HTTP/1.1 200 Connection established\r\n\r\n".utf8)) == 200 && parseHttpStatus(Array("HTTP/1.1 405 Method Not Allowed\r\n".utf8)) == 405 && parseHttpStatus(Array("garbage".utf8)) == nil && parseHttpStatus([]) == nil)
    check("识别：SOCKS + HTTP 都认 = 混合；只认 SOCKS = socks5；只认 HTTP = http", classifyProxy(socks: .noAuth, httpStatus: 200)?.proto == .mixed && classifyProxy(socks: .noAuth, httpStatus: nil)?.proto == .socks5 && classifyProxy(socks: .notSocks, httpStatus: 200)?.proto == .http)
    check("识别：控制接口(405)、GUI 本地服务(404 + 回 HTTP 文本)都不是代理", classifyProxy(socks: .notSocks, httpStatus: 405) == nil && classifyProxy(socks: .notSocks, httpStatus: 404) == nil && classifyProxy(socks: .notSocks, httpStatus: nil) == nil)
    check("识别：502 也算 HTTP 代理（代理在，只是上游不通）；407 标记需要认证", classifyProxy(socks: .notSocks, httpStatus: 502)?.proto == .http && classifyProxy(socks: .notSocks, httpStatus: 407)?.needsAuth == true)
    let hello = tlsClientHello(sni: "dns.google", random: [UInt8](repeating: 7, count: 32))
    let recLen = Int(hello[3]) << 8 | Int(hello[4]), hsLen = Int(hello[6]) << 16 | Int(hello[7]) << 8 | Int(hello[8])
    check("TLS：ClientHello 的记录长度/握手长度自洽，类型 0x16/0x01，带 SNI", hello[0] == 0x16 && hello[5] == 0x01 && recLen == hello.count - 5 && hsLen == hello.count - 9 && String(bytes: hello, encoding: .isoLatin1)?.contains("dns.google") == true)
    check("TLS：ServerHello(0x16) 和 Alert(0x15) 都算有回应，别的不算", isTLSResponse([0x16, 0x03, 0x03]) && isTLSResponse([0x15, 0x03, 0x03]) && !isTLSResponse(Array("HTTP/1.1".utf8)) && !isTLSResponse([]))
    let sysInfo = parseSystemProxy(["HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": 7898, "SOCKSEnable": 0, "SOCKSProxy": "127.0.0.1", "SOCKSPort": 7897, "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 7898])
    check("系统代理：只认 Enable=1 的；同一端口可以同时是 HTTP 和 HTTPS", sysInfo.http?.port == 7898 && sysInfo.socks == nil && sysInfo.kinds(forPort: 7898) == ["HTTP", "HTTPS"] && sysInfo.kinds(forPort: 7897).isEmpty)
    check("监听表：只取回环/通配的 IPv4 监听（只听 ::1 的连不上 127.0.0.1）", listeners(from: conns) == [Listener(host: "127.0.0.1", port: 8000, pid: 700)])
    let listenFix = [Listener(host: "127.0.0.1", port: 7898, pid: 927), Listener(host: "127.0.0.1", port: 7897, pid: 927), Listener(host: "127.0.0.1", port: 9097, pid: 927),
                     Listener(host: "127.0.0.1", port: 33331, pid: 650), Listener(host: "127.0.0.1", port: 19529, pid: 27992), Listener(host: "127.0.0.1", port: 4040, pid: 39656),
                     Listener(host: "127.0.0.1", port: 53, pid: 35104), Listener(host: "127.0.0.1", port: 8000, pid: 701), Listener(host: "*", port: 1080, pid: 999),
                     Listener(host: "127.0.0.1", port: 6152, pid: 998), Listener(host: "127.0.0.1", port: 7898, pid: 927)]
    let nameFix: [Int32: String] = [927: "verge-mihomo", 650: "clash-verge", 27992: "sail", 39656: "cpolar: worker process", 35104: "ztsmngn", 701: "python3.12", 999: "unknown", 998: "FooApp"]
    let cands = proxyCandidates(listenFix, names: { nameFix[$0] ?? "?" }, system: parseSystemProxy(["SOCKSEnable": 1, "SOCKSProxy": "127.0.0.1", "SOCKSPort": 6152]))
    check("候选：进程名像代理 / 常见代理端口 / 系统代理端口才进候选；python、cpolar、DNS 不碰；同端口去重", cands.map { $0.port } == [1080, 6152, 7897, 7898, 9097, 19529, 33331])
    check("候选：系统代理端口带上它的类型", cands.first { $0.port == 6152 }?.system == ["SOCKS"] && cands.first { $0.port == 7898 }?.owner == "verge-mihomo")
    check("进程名规则：mihomo/clash/sail 是代理软件，cpolar/python/QQPCMgr 不是", looksLikeProxyProcess("verge-mihomo") && looksLikeProxyProcess("clash-verge") && looksLikeProxyProcess("sail") && !looksLikeProxyProcess("cpolar: worker process") && !looksLikeProxyProcess("QQPCMgrDaemon") && !looksLikeProxyProcess("python3.12"))

    // 代理：真实回环套接字上的假代理服务器（混合 / 只 HTTP / 只 SOCKS5 / 不是代理 / 无人监听）
    if let mixed = FakeProxyServer(mode: .mixed, latencyMs: 40), let httpOnly = FakeProxyServer(mode: .httpOnly, latencyMs: 0),
       let socksOnly = FakeProxyServer(mode: .socksOnly, latencyMs: 0), let notProxy = FakeProxyServer(mode: .notProxy, latencyMs: 0),
       let gone = FakeProxyServer(mode: .mixed, latencyMs: 0) {
        let gonePort = gone.port; gone.stop()
        check("代理识别（真实套接字）：混合端口 → 混合", detectProxyProto(port: mixed.port)?.proto == .mixed)
        check("代理识别（真实套接字）：只收 HTTP CONNECT → http", detectProxyProto(port: httpOnly.port)?.proto == .http)
        check("代理识别（真实套接字）：只收 SOCKS5 → socks5", detectProxyProto(port: socksOnly.port)?.proto == .socks5)
        check("代理识别（真实套接字）：普通 HTTP 服务回 404 → 不是代理", detectProxyProto(port: notProxy.port) == nil)
        check("代理识别（真实套接字）：没人监听 → 不是代理", detectProxyProto(port: gonePort) == nil)
        let viaSocks = proxyProbe(port: mixed.port, proto: .mixed)
        check("经代理探测（SOCKS5 路径）：量的是到 TLS 首字节，必须包含服务端那 40ms", { if case .ok(let ms) = viaSocks { return ms >= 40 && ms < 1500 }; return false }())
        let viaHTTP = proxyProbe(port: httpOnly.port, proto: .http)
        check("经代理探测（HTTP CONNECT 路径）：成功", { if case .ok(let ms) = viaHTTP { return ms < 1500 }; return false }())
        check("经代理探测：对着非代理服务走 HTTP 路径 → 失败并说明 HTTP 404", proxyProbe(port: notProxy.port, proto: .http) == .failed("HTTP 404"))
        check("经代理探测：对着只收 HTTP 的端口走 SOCKS5 → 失败，不挂死", { if case .failed = proxyProbe(port: httpOnly.port, proto: .socks5, timeout: 1.5) { return true }; if case .timeout = proxyProbe(port: httpOnly.port, proto: .socks5, timeout: 1.5) { return true }; return false }())
        check("经代理探测：端口没人监听 → 拒绝连接", proxyProbe(port: gonePort, proto: .http) == .refused)
        [mixed, httpOnly, socksOnly, notProxy].forEach { $0.stop() }
    } else { check("代理：假代理服务器能建立", false) }

    // 健康度里的代理行
    func path(_ outcomes: [ProbeOutcome]) -> ProxyPath {
        var win = ProbeWindow(); outcomes.forEach { win.add($0) }
        return ProxyPath(stats: win.stats(), history: [], note: win.lastNote)
    }
    func pRow(_ port: UInt16, cn: [ProbeOutcome], os: [ProbeOutcome], auth: Bool = false) -> ProxyRow {
        ProxyRow(endpoint: ProxyEndpoint(port: port, owner: "verge-mihomo", proto: .mixed, needsAuth: auth, system: []), cn: path(cn), os: path(os))
    }
    let up = [ProbeOutcome.ok(80), .ok(90), .ok(85)], dead = [ProbeOutcome.timeout, .timeout, .timeout]
    let cnGood = row("cn-direct", good)
    check("代理问题：国内通、海外从来没通过（sail 那种国内专用代理）→ 不告警", proxyProblem(pRow(19529, cn: up, os: dead)) == nil)
    check("代理问题：海外之前通、现在连续 3 次不通 → 告警", proxyProblem(pRow(7897, cn: up, os: [.ok(900), .ok(950), .timeout, .timeout, .timeout]))?.contains("海外之前通") == true)
    check("代理问题：两条路径都不通 → 告警", proxyProblem(pRow(7990, cn: dead, os: dead))?.contains("都不通") == true)
    check("代理问题：样本不足（<3）不下结论；需认证的不算", proxyProblem(pRow(7897, cn: [.timeout], os: [.timeout])) == nil && proxyProblem(pRow(7897, cn: dead, os: dead, auth: true)) == nil)
    let h1 = evaluateNetHealth([cnGood], wifi: wifiGood, proxies: [pRow(7897, cn: dead, os: dead), pRow(7898, cn: up, os: up), pRow(19529, cn: up, os: dead)])
    check("健康：一个代理异常 → 受影响，点名端口和原因；国内专用代理的海外不通不拖累", h1.0 == .degraded && h1.1.count == 1 && h1.1[0].contains(":7897") && !h1.1[0].contains("19529"))
    let h2 = evaluateNetHealth([cnGood], wifi: wifiGood, proxies: [pRow(7897, cn: dead, os: dead), pRow(7898, cn: dead, os: dead), pRow(19529, cn: up, os: dead)])
    check("健康：两个以上代理异常合并成一条，不刷屏", h2.1.count == 1 && h2.1[0].contains("2 个代理端口异常"))
    check("健康：全部代理正常、sail 海外不通 → 正常", evaluateNetHealth([cnGood], wifi: wifiGood, proxies: [pRow(7898, cn: up, os: up), pRow(19529, cn: up, os: dead)]).0 == .ok)
    check("健康：只有代理有样本时也能给出结论（不是“采样中”）", evaluateNetHealth([], wifi: nil, proxies: [pRow(7897, cn: up, os: up)]).0 == .ok)

    // 菜单栏读数
    func probeRowFor(_ id: String, _ outcomes: [ProbeOutcome]) -> ProbeRow {      // 与 row() 不同：带上走势历史
        var win = ProbeWindow(); outcomes.forEach { win.add($0) }
        return ProbeRow(spec: ProbeSpec(id: id, label: id, kind: .icmp, host: "223.5.5.5", port: 0, direct: false), stats: win.stats(), history: win.samples, note: win.lastNote)
    }
    var barNet = NetworkStatus()
    barNet.probes = [probeRowFor("cn-direct", [.ok(21.4), .ok(25.0), .ok(23.3)]), probeRowFor("cn-route", [.ok(500), .ok(500), .ok(500)])]
    barNet.health = .ok
    let bar1 = netBarReading(mode: .latency, net: barNet, rates: [])
    check("菜单栏：延迟模式显示国内直连的最近一次 → 23ms，走势带 3 个点", bar1?.text == "23ms" && bar1?.values.count == 3 && bar1?.health == .ok && bar1?.isRate == false)
    barNet.probes = [probeRowFor("cn-direct", [.ok(21), .ok(25), .timeout])]
    check("菜单栏：最近一次丢包 → 丢包（走势里是缺口）", netBarReading(mode: .latency, net: barNet, rates: [])?.text == "丢包" && netBarReading(mode: .latency, net: barNet, rates: [])?.values.last == .some(nil))
    barNet.health = .down
    check("菜单栏：断网 → 断网，颜色等级跟着变", netBarReading(mode: .latency, net: barNet, rates: [])?.text == "断网" && netBarReading(mode: .latency, net: barNet, rates: [])?.health == .down)
    barNet.probes = [probeRowFor("cn-route", [.ok(104), .ok(90), .ok(110)])]; barNet.health = .degraded
    check("菜单栏：没有直连行时退用经隧道的国内 TCP，受影响 → 橙色等级", netBarReading(mode: .latency, net: barNet, rates: [])?.text == "110ms" && netBarReading(mode: .latency, net: barNet, rates: [])?.health == .degraded)
    check("菜单栏：还没有任何样本 → …", netBarReading(mode: .latency, net: NetworkStatus(), rates: [])?.text == "…")
    var rateNet = NetworkStatus()
    rateNet.ifaces = [IfaceRate(name: "utun5", role: "隧道", rx: 9_999_999, tx: 9_999_999), IfaceRate(name: "en0", role: "物理", rx: 1.2 * 1_048_576, tx: 35 * 1024)]
    rateNet.health = .ok
    let bar2 = netBarReading(mode: .rate, net: rateNet, rates: [100, 2000, 3000])
    check("菜单栏：速率模式取物理网卡（不是隧道），↓1.2M ↑35K，走势是总速率", bar2?.text == "↓1.2M ↑35K" && bar2?.isRate == true && bar2?.values.count == 3)
    rateNet.ifaces = [IfaceRate(name: "en0", role: "物理", rx: nil, tx: nil)]
    check("菜单栏：速率还没有基线 → …", netBarReading(mode: .rate, net: rateNet, rates: [])?.text == "…")
    var textNet = NetworkStatus(); textNet.probes = [probeRowFor("cn-direct", [.ok(30), .ok(31), .ok(30)])]; textNet.health = .ok
    let barText = netBarReading(mode: .latencyText, net: textNet, rates: [])
    check("菜单栏：仅数字模式文字和走势模式一致，但不画走势线", barText?.text == "30ms" && barText?.showSpark == false && netBarReading(mode: .latency, net: textNet, rates: [])?.showSpark == true && netBarReading(mode: .rate, net: rateNet, rates: [1])?.showSpark == true)
    check("菜单栏：选“不显示”→ 没有读数", netBarReading(mode: .off, net: barNet, rates: []) == nil)
    check("菜单栏：数字写法（延迟/速率）", fmtMsShort(23.3) == "23ms" && fmtMsShort(8.4) == "8ms" && fmtMsShort(1448) == "1.4s" && fmtRateShort(1.2 * 1_048_576) == "1.2M" && fmtRateShort(35 * 1024) == "35K" && fmtRateShort(0) == "0K")
    check("菜单栏：模式的取值与显示名", NetBarMode(rawValue: "rate") == .rate && NetBarMode(rawValue: "x") == nil && NetBarMode.allCases.map { $0.rawValue } == ["latency", "latencyText", "rate", "off"] && NetBarMode.latency.label == "延迟 + 走势")

    // 展示规则
    check("档位：延迟 <good 好、<warn 一般、其余差、没读数未知", latencyLevel(23, good: 60, warn: 150) == .good && latencyLevel(100, good: 60, warn: 150) == .warn && latencyLevel(400, good: 60, warn: 150) == .bad && latencyLevel(nil, good: 60, warn: 150) == .unknown)
    check("档位：国内直连 ICMP 的阈值比经隧道 TCP 严得多", probeThresholds(for: "cn-direct").good < probeThresholds(for: "cn-route").good && probeThresholds(for: "dns").good == 50)
    check("探测档位：正常 → 好；连续 3 次丢 → 差；丢包 25% 但延迟好 → 一般；最近一次丢了 → 至少一般", probeLevel(probeRowFor("cn-direct", [.ok(20), .ok(22), .ok(21)])) == .good && probeLevel(probeRowFor("cn-direct", [.timeout, .timeout, .timeout])) == .bad && probeLevel(probeRowFor("cn-direct", [.ok(20), .timeout, .ok(22), .ok(21)])) == .warn && probeLevel(probeRowFor("cn-direct", [.ok(20), .ok(22), .timeout])) == .warn && probeLevel(probeRowFor("cn-direct", [])) == .unknown)
    check("代理路径：样本不足显示采样中；通 → ok(最近延迟)；之前通现在连丢 3 次 → broken", proxyPathState(path([])) == .sampling && proxyPathState(path([.ok(900), .ok(950)])) == .ok(950) && proxyPathState(path([.ok(900), .timeout, .timeout, .timeout])) == .broken)
    check("代理路径：整个窗口从没通过 → 不转发（不是故障）；只丢了 1~2 次还没定论 → 采样中", proxyPathState(path([.timeout, .timeout, .timeout, .timeout])) == .neverWorked && proxyPathState(path([.timeout, .timeout])) == .sampling)
    check("代理路径：之前通、最近一次丢了 → lastLost", proxyPathState(path([.ok(900), .ok(950), .timeout])) == .lastLost)
    check("代理延迟档位：1.2s 好、2.2s 一般、4s 差", proxyLatencyLevel(1200) == .good && proxyLatencyLevel(2200) == .warn && proxyLatencyLevel(4000) == .bad)
    check("大数字拆分与条形比例", splitMs(23.3) == ("23", "ms") && splitMs(1448) == ("1.4", "s") && barFraction(1500, max: 3000) == 0.5 && barFraction(9000, max: 3000) == 1 && barFraction(5, max: 0) == 0)

    // 配置
    let cfgJSON = """
    {"targets":[{"label":"AI Team OS","host":"localhost","port":8000},
                {"label":"库","host":"192.0.2.1","port":5432},
                {"label":"域名","host":"example.com","port":443},
                {"label":"坏端口","host":"127.0.0.1","port":0},
                {"label":"本机 ICMP","host":"127.0.0.1","kind":"icmp"}]}
    """
    let parsed = parseNetConfig(Data(cfgJSON.utf8))
    check("配置：保留合法项（localhost→127.0.0.1、ICMP 不要端口）", parsed.config.targets.map { $0.host } == ["127.0.0.1", "127.0.0.1"] && parsed.config.targets.last?.kind == .icmp)
    check("配置：禁止主机/域名/坏端口各给一条警告并丢弃", parsed.warnings.count == 3 && parsed.warnings.contains { $0.contains("禁止探测") })
    check("配置：格式不对给警告而不崩", !parseNetConfig(Data("[]".utf8)).warnings.isEmpty)

    // DNS
    check("DNS：解析 resolv.conf 的第一个 IPv4 nameserver", parseNameserver("# x\nnameserver 127.0.0.1\nnameserver 8.8.8.8\n") == "127.0.0.1" && parseNameserver("nameserver ::1\n") == nil)
    let q = dnsQueryPacket(id: 0x1234, name: "www.baidu.com")
    check("DNS：请求包结构（id、RD、1 个问题、QNAME 长度前缀）", q[0] == 0x12 && q[1] == 0x34 && q[2] == 0x01 && q[5] == 1 && q[12] == 3 && q.count == 12 + 1 + 3 + 1 + 5 + 1 + 3 + 1 + 4)
    var reply = q; reply[2] = 0x81; reply[3] = 0x80
    check("DNS：NOERROR 回包算通", { if case .ok = dnsReplyOutcome(reply, count: reply.count, id: 0x1234) ?? .timeout { return true }; return false }())
    reply[3] = 0x82
    check("DNS：SERVFAIL 算失败", { if case .failed = dnsReplyOutcome(reply, count: reply.count, id: 0x1234) ?? .timeout { return true }; return false }())
    check("DNS：id 不符的回包忽略", dnsReplyOutcome(reply, count: reply.count, id: 0x9999) == nil)

    // ICMP 报文
    let echo = icmpEchoPacket(seq: 7, token: 0xA1B2C3D4)
    check("ICMP：请求包的校验和自洽（含校验和字段再算应为 0）", icmpChecksum(echo) == 0 && echo[0] == 8)
    var rep = [UInt8](repeating: 0, count: 20) + echo      // 20 字节 IP 头 + ICMP
    rep[0] = 0x45; rep[20] = 0
    check("ICMP：带 IP 头的 Echo Reply 能按 seq+token 认出", icmpReplyMatches(rep, count: rep.count, seq: 7, token: 0xA1B2C3D4))
    check("ICMP：seq 或 token 不符都不认", !icmpReplyMatches(rep, count: rep.count, seq: 8, token: 0xA1B2C3D4) && !icmpReplyMatches(rep, count: rep.count, seq: 7, token: 1))
    check("ICMP：请求包本身（type 8）不会被当成回包", !icmpReplyMatches([0x45] + [UInt8](repeating: 0, count: 19) + echo, count: 20 + echo.count, seq: 7, token: 0xA1B2C3D4))

    // 真实套接字（只碰本机回环，不出网）
    let lfd = socket(AF_INET, SOCK_STREAM, 0)
    var la = sockaddr_in(); la.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); la.sin_family = sa_family_t(AF_INET); la.sin_addr.s_addr = inet_addr("127.0.0.1")
    _ = withUnsafePointer(to: &la) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    listen(lfd, 4)
    var bound = sockaddr_in(); var blen = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(lfd, $0, &blen) } }
    let livePort = UInt16(bigEndian: bound.sin_port)
    let live = tcpProbe("127.0.0.1", livePort, timeout: 1)
    check("真实 TCP：连本机监听端口成功且 <50ms", { if case .ok(let ms) = live { return ms < 50 }; return false }())
    close(lfd)
    check("真实 TCP：监听关掉后同一端口 → 拒绝连接", tcpProbe("127.0.0.1", livePort, timeout: 1) == .refused)
    let icmp = icmpPing("127.0.0.1", timeout: 1)
    if case .failed(let why) = icmp { print("skip  真实 ICMP：\(why)（本环境不允许 ICMP 套接字）") }
    else { check("真实 ICMP：ping 127.0.0.1 成功且 <50ms", { if case .ok(let ms) = icmp { return ms < 50 }; return false }()) }
    let tDNS = monotonicMs()
    _ = dnsProbe(server: "127.0.0.1", timeout: 0.3)
    check("真实 DNS 探测：不管本机有没有 DNS 服务，都在超时内返回（不挂）", monotonicMs() - tDNS < 1000)

    // 校准 + 端到端：本机回环发 512KB，真实 netstat 前后各采一次；校准后的接收量必须约等于真实发送量（这正是上面 2 倍问题的回归测试）
    let factor = measureRxFactor()
    check("校准：netstat 的 rx 倍数能测出来，且是 1 或 2", factor == 1 || factor == 2)
    if let f = factor, let pair = LoopbackPair() {
        func snap() -> [NetConn] { parseNetstatAnv(runCapture("/usr/sbin/netstat", ["-anv", "-p", "tcp"]) ?? "") }
        let cache = ProcNameCache()
        let base = aggregatePorts(prev: nil, conns: snap(), dt: 0, procName: cache.name, rxScale: 1 / f)
        let sentOK = pair.send(524_288)
        let after = aggregatePorts(prev: base.cur, conns: snap(), dt: 1, procName: cache.name, rxScale: 1 / f)
        let row = after.rows.first { $0.role == .server && $0.port == pair.listenPort }
        let rxBytes = (row?.rxRate ?? 0), txBytes = (row?.txRate ?? -1)
        check("端到端：回环发 524288 字节，校准后的监听端口接收量在 ±10% 内", sentOK && abs(rxBytes - 524_288) <= 52_429)
        check("端到端：服务端没发数据，tx 为 0；客户端临时端口不单独成行", txBytes == 0 && !after.rows.contains { $0.port == pair.clientPort })
        check("端到端：不校准就会多算一倍（证明校准有意义）", f != 2 || abs(aggregatePorts(prev: base.cur, conns: snap(), dt: 1, procName: cache.name, rxScale: 1).rows.first { $0.port == pair.listenPort }?.rxRate ?? 0) >= 524_288 * 1.9)
    } else { check("端到端：回环套接字能建立", false) }

    // ps 命令名（root 进程 proc_name 读不出时的退路）
    let psText = """
       927 /Applications/Clash Verge.app/Contents/MacOS/verge-mihomo
     35104 /Applications/QQPCMgr.localized/QQPCMgr.app/Contents/TPN/ztsmngn
       701 python3.12
    bad line
    """
    let pm = parsePsComm(psText)
    check("ps：路径取最后一段，路径里的空格不影响", pm[927] == "verge-mihomo" && pm[35104] == "ztsmngn" && pm[701] == "python3.12" && pm.count == 3)
    check("进程名：本进程能直接读到名字", ProcNameCache().name(getpid()).isEmpty == false && !ProcNameCache().name(getpid()).hasPrefix("pid "))

    // 格式化
    check("格式化：延迟", fmtMs(nil) == "—" && fmtMs(8.24) == "8.2 ms" && fmtMs(239.4) == "239 ms" && fmtMs(1448) == "1.4 s")
    return ok
}
