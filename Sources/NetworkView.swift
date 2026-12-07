// RegressBar — 网络侧栏（面板第三栏）
//
// 设计取向（按 dataviz 规范）：
//   - 一个主角：延迟大数字 + 面积图，和左栏 CPU 同一套语言；其余是配角，层次靠字号和灰度，不靠颜色堆砌。
//   - 状态 = 图标 + 文字，颜色只是辅助（不单靠红/绿）。数字用文字色，颜色留给线、条、点这些“标记”。
//   - 标记要细：线 2pt、面积 10% 透明度、网格是几乎看不见的细线、条形 4pt 圆头；轨道是同色系更浅的一档。
//   - 每个区块一张浅色卡片，小图标 + 小标题；同一种信息始终出现在同一列，方便扫读。
//   - 全部用系统色（浅色/深色自动适配），只有一个强调色（系统强调色）用于流量条；不引入没验证过的分类色板。
// 判断规则（好/一般/差、路径状态）都在 NetworkMetrics.swift 的纯函数里，有自测；这里只负责画。

import SwiftUI
import Charts

// MARK: - 颜色与图标

extension QualityLevel {
    var color: Color {
        switch self {
        case .good: return .green
        case .warn: return .orange
        case .bad: return .red
        case .unknown: return .secondary
        }
    }
}

func netHealthColor(_ h: NetHealth) -> Color { h == .down ? .red : h == .degraded ? .orange : h == .ok ? .green : .secondary }
func netHealthIcon(_ h: NetHealth) -> String {
    switch h {
    case .ok: return "checkmark.circle.fill"
    case .degraded: return "exclamationmark.triangle.fill"
    case .down: return "wifi.slash"
    case .unknown: return "circle.dotted"
    }
}

// MARK: - 通用小件

/// 浅色卡片：小图标 + 小标题（+ 灰色提示），内容自己排
struct NetCard<Content: View>: View {
    let icon: String
    let title: String
    var hint: String? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                if let hint { Text(hint).font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1) }
                Spacer(minLength: 0)
            }
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.045)))
    }
}

/// 状态：图标 + 文字（颜色只是辅助），圆角底
struct NetStatusChip: View {
    let health: NetHealth
    var body: some View {
        let c = netHealthColor(health)
        Label(health.label, systemImage: netHealthIcon(health))
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(c)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(c.opacity(0.14)))
    }
}

/// 细条：轨道是同色系更浅的一档，填充按档位着色；4pt 圆头
struct NetBar: View {
    let fraction: Double
    let color: Color
    var height: CGFloat = 4
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(color.opacity(0.16))
                Capsule().fill(color).frame(width: max(height, g.size.width * CGFloat(min(max(fraction, 0), 1))))
            }
        }.frame(height: height)
    }
}

/// 一行里的迷你走势：灰色细线，最近一点用档位色圆点，丢掉的那次画红色细竖线
struct MiniSpark: View {
    let values: [Double?]
    let color: Color
    var body: some View {
        GeometryReader { g in
            let slots = 30
            let vs = Array(values.suffix(slots)), pad = slots - vs.count
            let ok = vs.compactMap { $0 }
            let hi = max(40.0, (ok.max() ?? 40) * 1.15)
            let w = g.size.width, h = g.size.height
            let dx = w / CGFloat(slots - 1)
            ZStack {
                Path { p in
                    var open = false
                    for (i, v) in vs.enumerated() {
                        guard let v else { open = false; continue }
                        let pt = CGPoint(x: CGFloat(i + pad) * dx, y: h - 2 - CGFloat(v / hi) * (h - 4))
                        if open { p.addLine(to: pt) } else { p.move(to: pt); open = true }
                    }
                }.stroke(Color.secondary.opacity(0.75), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                Path { p in
                    for (i, v) in vs.enumerated() where v == nil {
                        p.move(to: CGPoint(x: CGFloat(i + pad) * dx, y: 1)); p.addLine(to: CGPoint(x: CGFloat(i + pad) * dx, y: h - 1))
                    }
                }.stroke(Color.red, lineWidth: 1.4)
                if let last = vs.last ?? nil {
                    Circle().fill(color).frame(width: 5, height: 5)
                        .position(x: CGFloat(slots - 1) * dx - 1, y: h - 2 - CGFloat(last / hi) * (h - 4))
                }
            }
        }
    }
}

// MARK: - 主角：延迟大数字 + 面积图

/// 面积图：2pt 线、10% 面积、两条几乎看不见的细网格、最近一点带 2pt 表面色描边的圆点；丢掉的那次画红色短竖线
struct LatencyChart: View {
    let values: [Double?]
    let color: Color

    struct P: Identifiable { let id: Int; let v: Double; let seg: Int }

    static func prepare(_ values: [Double?], slots: Int) -> (pts: [P], lost: [Int], hi: Double) {
        let vs = Array(values.suffix(slots)), pad = slots - vs.count
        var pts: [P] = [], lost: [Int] = []
        var seg = 0, prevNil = false
        for (i, v) in vs.enumerated() {
            if let v { if prevNil { seg += 1 }; pts.append(P(id: i + pad, v: v, seg: seg)); prevNil = false }
            else { lost.append(i + pad); prevNil = true }
        }
        let top = (pts.map { $0.v }.max() ?? 0) * 1.2
        let hi = max(60.0, (top / 20).rounded(.up) * 20)       // 纵轴取整到 20 的倍数，至少 60ms，免得 1ms 的抖动被放大成山
        return (pts, lost, hi)
    }

    var body: some View {
        let slots = 30
        let d = Self.prepare(values, slots: slots)
        Chart {
            ForEach(d.pts) { p in
                AreaMark(x: .value("t", p.id), y: .value("ms", p.v), series: .value("seg", p.seg), stacking: .unstacked)
                    .foregroundStyle(color.opacity(0.10))
                LineMark(x: .value("t", p.id), y: .value("ms", p.v), series: .value("seg", p.seg))
                    .foregroundStyle(color)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
            ForEach(d.lost, id: \.self) { i in
                RuleMark(x: .value("t", i), yStart: .value("a", 0), yEnd: .value("b", d.hi * 0.35))
                    .foregroundStyle(Color.red).lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
            }
            if let last = d.pts.last {
                PointMark(x: .value("t", last.id), y: .value("ms", last.v)).symbolSize(120)
                    .foregroundStyle(Color(nsColor: .windowBackgroundColor))          // 2pt 表面色描边
                PointMark(x: .value("t", last.id), y: .value("ms", last.v)).symbolSize(48).foregroundStyle(color)
            }
        }
        .chartXScale(domain: 0...Double(slots))              // 右侧多留一格：最近一点的圆点不压住纵轴标签
        .chartYScale(domain: 0...d.hi)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(position: .trailing, values: [0, d.hi / 2, d.hi]) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.secondary.opacity(0.22))
                AxisValueLabel().font(.system(size: 9)).foregroundStyle(Color.secondary.opacity(0.7))
            }
        }
    }
}

struct NetHeroCard: View {
    let n: NetworkStatus

    var body: some View {
        let row = n.probes.first { $0.id == "cn-direct" } ?? n.probes.first { $0.id == "cn-route" }
        let hc = netHealthColor(n.health)
        let big: (String, String) = n.health == .down ? (tr("断网", "Offline"), "")
            : (row?.stats.last.map(splitMs) ?? (row == nil ? ("…", "") : (tr("丢包", "Loss"), "")))
        let route = n.defaultIface.isEmpty ? "" : (n.tunnel ? tr("出口 \(n.physical ?? "?") · 经隧道 \(n.defaultIface)", "Exit \(n.physical ?? "?") · via tunnel \(n.defaultIface)") : tr("出口 \(n.defaultIface)", "Exit \(n.defaultIface)"))
        let have = (row?.stats.sent ?? 0) > 0
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(n.tunnel ? tr("网络延迟 · 国内直连", "Latency · China direct") : tr("网络延迟 · 国内", "Latency · China")).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(verbatim: big.0).font(.system(size: 32, weight: .semibold, design: .rounded))       // 大数字用比例数字，不用等宽
                        if !big.1.isEmpty { Text(verbatim: big.1).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary) }
                    }
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 3) {
                    NetStatusChip(health: n.health)
                    Text(verbatim: route).font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1)
                    if have {
                        let lp = row?.stats.lossPct ?? 0
                        (Text(verbatim: tr("平均 ", "Avg ") + fmtMs(row?.stats.avg) + tr("  抖动 ", "  Jitter ") + fmtMs(row?.stats.jitter)).foregroundColor(.secondary)
                            + Text(verbatim: tr("  丢包 ", "  Loss ") + String(format: "%.0f%%", lp)).foregroundColor(lp >= 10 ? .orange : Color.secondary))
                            .font(.system(size: 10)).monospacedDigit().lineLimit(1)
                    }
                }.padding(.top, 2)
            }
            if !n.reasons.isEmpty {
                Text(verbatim: n.reasons.joined(separator: "；")).font(.system(size: 11)).foregroundStyle(hc)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LatencyChart(values: row?.history ?? [], color: hc).frame(height: 44).padding(.top, 4)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.045)))
    }
}

// MARK: - 链路、速率与路径延迟（一张卡）

struct NetLinkCard: View {
    let n: NetworkStatus

    var body: some View {
        // 国内直连已经是顶部的大数字，这里只放“经当前默认路由”的几条
        let paths = n.probes.filter { $0.id != "cn-direct" }
        NetCard(icon: "wifi", title: tr("链路与速率", "Link & speed"), hint: n.wifi.map { "Wi-Fi \($0.iface)" }) {
            if let w = n.wifi {
                let g = wifiGrade(rssi: w.rssi, snr: w.snr)
                let gc: Color = g == .good ? .green : g == .fair ? .orange : .red
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: "wifi", variableValue: g == .good ? 1 : g == .fair ? 0.6 : 0.3).font(.system(size: 12, weight: .semibold)).foregroundStyle(gc)
                        Text(tr("信号\(g.label)", "Signal \(g.label)")).font(.system(size: 12, weight: .semibold))
                        Spacer(minLength: 0)
                        Text(verbatim: "\(w.rssi) dBm · SNR \(w.snr) · \(Int(w.txRate)) Mbps · \(tr("信道", "Ch")) \(w.channel)").font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()
                    }
                    NetBar(fraction: Double(w.snr) / 50, color: gc, height: 3)       // 信噪比满格 = 50
                }
            }
            HStack(spacing: 12) {
                let phys = n.ifaces.first { $0.role == "物理" }
                tile("arrow.down", tr("下行", "Down"), phys?.rx)
                tile("arrow.up", tr("上行", "Up"), phys?.tx)
                Spacer(minLength: 0)
                if let t = n.ifaces.first(where: { $0.role == "隧道" }), let rx = t.rx, let tx = t.tx {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(tr("隧道 \(t.name)", "Tunnel \(t.name)")).font(.system(size: 9)).foregroundStyle(.tertiary)
                        Text(verbatim: "↓\(fmtRateShort(rx)) ↑\(fmtRateShort(tx))").font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
            Divider().opacity(0.5)
            if paths.isEmpty { Text(tr("探测中…", "Probing…")).font(.system(size: 11)).foregroundStyle(.secondary) }
            else {
                HStack(alignment: .top, spacing: 8) {                                   // 三条路径：一行三个小格，点 = 档位
                    ForEach(paths) { r in pathTile(r) }
                }
            }
        }
    }

    func tile(_ icon: String, _ label: String, _ v: Double?) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 10, weight: .bold)).foregroundStyle(Color.accentColor)
                .frame(width: 20, height: 20).background(Circle().fill(Color.accentColor.opacity(0.14)))
            VStack(alignment: .leading, spacing: 0) {
                Text(label).font(.system(size: 9)).foregroundStyle(.tertiary)
                Text(verbatim: v.map { fmtRate($0) } ?? "—").font(.system(size: 13, weight: .semibold)).monospacedDigit()
            }
        }
    }

    func pathTile(_ r: ProbeRow) -> some View {
        let lv = probeLevel(r)
        let failing = r.stats.recentLost >= 3
        let value = r.stats.last.map { fmtMs($0) } ?? (r.stats.sent == 0 ? "…" : (failing ? r.note : tr("丢包", "Loss")))
        let short = r.spec.label.replacingOccurrences(of: " TCP", with: "").replacingOccurrences(of: " ICMP", with: "")
        return VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Circle().fill(lv.color).frame(width: 6, height: 6)
                Text(verbatim: short).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(verbatim: value).font(.system(size: 13, weight: .semibold)).monospacedDigit().foregroundStyle(failing ? Color.red : .primary)
                if r.stats.lossPct >= 1 { Text(verbatim: tr("丢", "Loss ") + String(format: "%.0f%%", r.stats.lossPct)).font(.system(size: 9)).foregroundStyle(Color.orange) }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 代理端口

struct NetProxyCard: View {
    let n: NetworkStatus
    static let scale: Double = 3000          // 条形图满格 = 3 秒
    // 列宽：行和列头共用，保证对齐
    static let wBadge: CGFloat = 30, wPort: CGFloat = 42, wInfo: CGFloat = 118, wCell: CGFloat = 60

    var body: some View {
        NetCard(icon: "arrow.triangle.branch", title: tr("代理端口", "Proxy ports"), hint: tr("经此端口的 TLS 首字节", "TLS first byte via this port")) {
            if n.proxies.isEmpty { Text(n.updated == nil ? tr("探测中…", "Probing…") : tr("未发现代理端口", "No proxy ports found")).font(.system(size: 11)).foregroundStyle(.secondary) }
            else {
                HStack(spacing: 6) {                         // 列头只写一次，行里就不用重复“国内/海外”
                    Color.clear.frame(width: Self.wBadge, height: 1)
                    Color.clear.frame(width: Self.wPort, height: 1)
                    Color.clear.frame(width: Self.wInfo, height: 1)
                    Text(tr("国内", "China")).font(.system(size: 10)).foregroundStyle(.tertiary).frame(width: Self.wCell, alignment: .leading)
                    Text(tr("海外", "Overseas")).font(.system(size: 10)).foregroundStyle(.tertiary).frame(width: Self.wCell, alignment: .leading)
                }
                VStack(spacing: 4) {
                    ForEach(Array(n.proxies.prefix(6))) { r in row(r) }
                }
                if n.proxies.count > 6 { Text(tr("另有 \(n.proxies.count - 6) 个代理端口未显示", "\(n.proxies.count - 6) more proxy ports hidden")).font(.system(size: 10)).foregroundStyle(.tertiary) }
            }
        }
    }

    func row(_ r: ProxyRow) -> some View {
        let e = r.endpoint
        return HStack(spacing: 6) {
            Group {
                if e.system.isEmpty { Text(" ").font(.system(size: 9)) }
                else { Text(tr("系统", "System")).font(.system(size: 9, weight: .semibold)).foregroundStyle(Color.accentColor).padding(.horizontal, 4).padding(.vertical, 1)
                    .background(Capsule().fill(Color.accentColor.opacity(0.14))) }
            }.frame(width: Self.wBadge, alignment: .leading)
            Text(verbatim: String(e.port)).font(.system(size: 12, weight: .semibold, design: .monospaced)).frame(width: Self.wPort, alignment: .leading)
            (Text(verbatim: e.proto.label).font(.system(size: 11, weight: .medium)).foregroundColor(.secondary)
                + Text(verbatim: " · " + e.owner).font(.system(size: 9)).foregroundColor(Color.secondary.opacity(0.7)))
                .lineLimit(1).frame(width: Self.wInfo, alignment: .leading)
            cell(r.cn, auth: e.needsAuth)
            cell(r.os, auth: e.needsAuth)
        }
    }

    /// 数字在上、细条在下；条长 = 延迟 / 3s，颜色 = 档位。没通过的路径不画条，写明原因
    func cell(_ p: ProxyPath, auth: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            switch auth ? ProxyPathState.sampling : proxyPathState(p) {
            case .ok(let ms):
                Text(verbatim: fmtMs(ms)).font(.system(size: 11, weight: .medium)).monospacedDigit()
                NetBar(fraction: barFraction(ms, max: Self.scale), color: proxyLatencyLevel(ms).color, height: 3)
            case .lastLost:
                Text(tr("丢包", "Loss")).font(.system(size: 11)).foregroundStyle(.secondary)
                NetBar(fraction: 0, color: .orange, height: 3)
            case .broken:
                Label(tr("不通", "Unreachable"), systemImage: "xmark.circle.fill").font(.system(size: 11, weight: .semibold)).foregroundStyle(.red)
                NetBar(fraction: 1, color: .red, height: 3)
            case .neverWorked:
                Text(tr("不转发", "Not forwarding")).font(.system(size: 11)).foregroundStyle(.tertiary)
                Color.clear.frame(height: 3)
            case .sampling:
                Text(auth ? tr("需认证", "Auth required") : "…").font(.system(size: 11)).foregroundStyle(.tertiary)
                Color.clear.frame(height: 3)
            }
        }.frame(width: Self.wCell, alignment: .leading)
    }
}

// MARK: - 端口流量

struct NetPortsCard: View {
    let n: NetworkStatus

    var body: some View {
        let rows = Array(n.ports.prefix(4))
        let maxRate = rows.map { $0.rate }.max() ?? 0
        let st = n.states
        let hint = st.established + st.synSent > 0 ? tr("\(st.established) 已建立 · \(st.synSent) 握手卡住 · \(st.closeWait) 对端已关", "\(st.established) established · \(st.synSent) handshake stuck · \(st.closeWait) closed by peer") : tr("本机视角 ↓收 ↑发", "This Mac: ↓ in ↑ out")
        NetCard(icon: "network", title: tr("端口流量", "Port traffic"), hint: hint) {
            if rows.isEmpty { Text(tr("采样中…", "Sampling…")).font(.system(size: 11)).foregroundStyle(.secondary) }
            VStack(spacing: 5) {
                ForEach(rows) { r in row(r, maxRate: maxRate) }
            }
            if !n.configWarnings.isEmpty {
                Text(verbatim: "net.json：" + n.configWarnings.joined(separator: "；")).font(.system(size: 10)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    func row(_ r: PortRow, maxRate: Double) -> some View {
        let who = r.procs.joined(separator: "、")
        return HStack(spacing: 6) {
            Image(systemName: r.role == .server ? "arrow.down.left" : "arrow.up.right")
                .font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary).frame(width: 12)
                .help(r.role == .server ? tr("监听：别人连进来", "Listening: inbound connections") : tr("外连：本机连出去", "Outbound: this Mac connecting out"))
            Text(verbatim: String(r.port)).font(.system(size: 12, weight: .semibold, design: .monospaced)).frame(width: 46, alignment: .leading)
            (Text(verbatim: r.label.isEmpty ? (who.isEmpty ? "—" : who) : r.label).font(.system(size: 11, weight: .medium))
                + Text(verbatim: r.label.isEmpty || who.isEmpty ? "" : " · " + who).font(.system(size: 9)).foregroundColor(Color.secondary.opacity(0.7)))
                .lineLimit(1)
            Spacer(minLength: 2)
            if r.stalled > 0 {
                Text(verbatim: tr("卡\(r.stalled)", "Stuck \(r.stalled)")).font(.system(size: 9, weight: .semibold)).foregroundStyle(Color.orange)
                    .padding(.horizontal, 4).padding(.vertical, 1).background(Capsule().fill(Color.orange.opacity(0.15)))
            }
            Text(verbatim: "×\(r.established)").font(.system(size: 10)).foregroundStyle(.tertiary).monospacedDigit()
            VStack(alignment: .trailing, spacing: 2) {
                Text(verbatim: r.rxRate == nil ? "—" : "↓\(fmtRateShort(r.rxRate ?? 0)) ↑\(fmtRateShort(r.txRate ?? 0))")
                    .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                NetBar(fraction: barFraction(r.rate, max: maxRate), color: .accentColor, height: 3).frame(width: 64)
            }.frame(width: 70, alignment: .trailing)
        }
    }
}

// MARK: - 整个侧栏

struct NetworkSidebar: View {
    @ObservedObject var m: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            NetHeroCard(n: m.net)
            NetLinkCard(n: m.net)
            NetProxyCard(n: m.net)
            NetPortsCard(n: m.net)
        }
    }
}
