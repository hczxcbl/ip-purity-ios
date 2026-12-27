import SwiftUI
import WebKit

@MainActor
final class ViewModel: ObservableObject {
    @Published var checkResult: IPCheckResult?
    @Published var batchResults: [IPCheckResult] = []
    @Published var localIPs: [String] = []

    func refreshLocalIPs() {
        localIPs = LocalIPService.addresses()
    }
    @Published var speedResult: SpeedResult?
    @Published var liveExit: [String: Double] = [:]
    @Published var history: [HistoryItem] = HistoryStore.load()
    @Published var inputIP = ""
    @Published var isChecking = false
    @Published var isTesting = false
    @Published var statusText = ""
    @Published var errorText: String?

    func checkCurrent() async {
        isChecking = true
        errorText = nil
        statusText = "检测当前出口 IP…"
        do {
            let ip = try await IPService.currentIP()
            let result = try await IPService.lookup(ip)
            checkResult = result
            addHistory(title: "检测 \(result.ip)",
                       detail: "\(result.classification) · 纯净度 \(result.purity)% · \(result.country) · \(result.isp)")
        } catch {
            errorText = error.localizedDescription
        }
        statusText = ""
        isChecking = false
    }

    func checkInput() async {
        isChecking = true
        errorText = nil
        // 支持一次粘贴多个 IP（空格/逗号/换行分隔），国内国外都能查
        let tokens = inputIP
            .components(separatedBy: CharacterSet(charactersIn: " \t\n\r,，;；"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else {
            isChecking = false
            return
        }
        batchResults = []
        var failures: [String] = []
        for (index, token) in tokens.enumerated() {
            statusText = "查询中 \(index + 1)/\(tokens.count)：\(token)"
            do {
                let result = try await IPService.lookup(token)
                batchResults.append(result)
                checkResult = result
                addHistory(title: "查询 \(result.ip)",
                           detail: "\(result.classification) · 纯净度 \(result.purity)% · \(result.country) · \(result.isp)")
            } catch {
                failures.append("\(token)：\(error.localizedDescription)")
            }
        }
        if !failures.isEmpty {
            errorText = failures.joined(separator: "\n")
        }
        statusText = ""
        isChecking = false
    }

    func runSpeedTest() async {
        isTesting = true
        liveExit = [:]
        errorText = nil
        do {
            statusText = "先检测当前线路…"
            let ip = try await IPService.currentIP()
            let info = try await IPService.lookup(ip)
            checkResult = info
            let domestic = info.country.contains("China") || info.country.contains("CN") || info.country.contains("中国")
            let result = try await SpeedService.run(domestic: domestic, country: info.country, isp: info.isp, region: info.country, progress: { [weak self] text in
                Task { @MainActor in self?.statusText = text }
            }, live: { [weak self] key, value in
                Task { @MainActor in self?.liveExit[key] = value }
            })
            speedResult = result
            addHistory(title: "测速",
                       detail: String(format: "下载 %.1f Mbps · 上传 %.1f Mbps · 延迟 %.0f ms",
                                      result.downloadMbps, result.uploadMbps, result.latencyMs))
        } catch {
            errorText = error.localizedDescription
        }
        statusText = ""
        isTesting = false
    }

    func deleteHistory(at offsets: IndexSet) {
        history.remove(atOffsets: offsets)
        HistoryStore.save(history)
    }

    func clearHistory() {
        history.removeAll()
        HistoryStore.save(history)
    }

    private func addHistory(title: String, detail: String) {
        history.insert(HistoryItem(date: Date(), title: title, detail: detail), at: 0)
        if history.count > 100 {
            history = Array(history.prefix(100))
        }
        HistoryStore.save(history)
    }
}

struct ContentView: View {
    @StateObject private var vm = ViewModel()
    @State private var showWebSpeed = false
    @State private var showGauge = false
    @State private var gaugeSamples: [Double] = []
    @State private var gaugeUploadSamples: [Double] = []
    @State private var gaugeFinished = false
    @State private var webSpeedResult = ""
    @State private var speedPhase = ""
    @State private var showLocalIP = false
    @State private var showHistory = false
    @State private var showDetail = false
    @State private var pingIPResult = ""
    @State private var showPingIP = false
    @State private var pingIPForIP = ""

    private let bgGradient = LinearGradient(
        colors: [Color(red: 0.03, green: 0.05, blue: 0.13),
                 Color(red: 0.05, green: 0.10, blue: 0.24),
                 Color(red: 0.02, green: 0.03, blue: 0.08)],
        startPoint: .topLeading, endPoint: .bottomTrailing)
    private let accentGradient = LinearGradient(
        colors: [Color(red: 0.20, green: 0.85, blue: 0.95),
                 Color(red: 0.35, green: 0.45, blue: 1.00)],
        startPoint: .leading, endPoint: .trailing)

    var body: some View {
        ZStack {
            if showWebSpeed {
                SpeedWebView(result: $webSpeedResult)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
            if showPingIP {
                PingIPWebView(ip: pingIPForIP, result: $pingIPResult)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
            bgGradient.ignoresSafeArea()
            Circle().fill(Color.cyan.opacity(0.18)).frame(width: 320, height: 320)
                .blur(radius: 90).offset(x: 140, y: -320)
            Circle().fill(Color.purple.opacity(0.16)).frame(width: 280, height: 280)
                .blur(radius: 90).offset(x: -150, y: 360)

            ScrollView {
                VStack(spacing: 18) {
                    header
                    localCard
                    if let result = vm.checkResult { resultCard(result) }
                    speedCard(vm.speedResult)
                    actionCard
                    if vm.batchResults.count > 1 { batchCard }
                    if !vm.history.isEmpty { historyCard }
                }
                .padding(20)
            }
        }
        .preferredColorScheme(.dark)
        .onChange(of: vm.checkResult?.ip) { newIP in
                if let newIP = newIP, newIP != pingIPForIP {
                    pingIPForIP = newIP
                    pingIPResult = ""
                    showPingIP = true
                }
            }
            .onChange(of: pingIPResult) { value in
                if !value.isEmpty && value != "查询中…" { showPingIP = false }
            }
            .onChange(of: webSpeedResult) { newValue in
            if let value = Double(webValue("下载") ?? ""), value > 0 {
                gaugeSamples.append(value)
                if gaugeSamples.count > 80 { gaugeSamples.removeFirst() }
            }
            if let value = Double(webValue("上传") ?? ""), value > 0 {
                gaugeUploadSamples.append(value)
                if gaugeUploadSamples.count > 80 { gaugeUploadSamples.removeFirst() }
            }
            if newValue.hasPrefix("国内直连结果") || newValue.hasPrefix("测速网测速失败") {
                showWebSpeed = false
                // 测完停留 3 秒看清结果，然后自动关闭测速表
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { gaugeFinished = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { showGauge = false }
            }
        }
        .task {
            vm.refreshLocalIPs()
            if vm.checkResult == nil {
                await vm.checkCurrent()
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(accentGradient)
                Text("IP 纯净度与测速")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
            }
            Text("国内直连 · 国外出口 · 本地 IP，一键全测")
                .font(.subheadline).foregroundColor(.white.opacity(0.55))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 8)
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .background(Color.white.opacity(0.07))
            .background(.ultraThinMaterial.opacity(0.35))
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 1))
            .shadow(color: .black.opacity(0.35), radius: 18, x: 0, y: 10)
    }

    private func sectionTitle(_ title: String, _ icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(accentGradient)
            Text(title).font(.headline).foregroundColor(.white)
            Spacer()
        }
    }

    private var localCard: some View {
        card {
            Button {
                withAnimation { showLocalIP.toggle() }
            } label: {
                HStack {
                    sectionTitle("手机本地 IP", "iphone")
                    Image(systemName: showLocalIP ? "chevron.up" : "chevron.down")
                        .foregroundColor(.cyan)
                }
            }
            if showLocalIP {
                HStack {
                    Spacer()
                    Button {
                        vm.refreshLocalIPs()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .foregroundColor(.cyan)
                            .padding(8)
                            .background(Color.white.opacity(0.08))
                            .clipShape(Circle())
                    }
                }
                if vm.localIPs.isEmpty {
                    Text("未检测到本地 IP").foregroundColor(.white.opacity(0.5))
                } else {
                    ForEach(vm.localIPs, id: \.self) { line in
                        Text(line)
                            .font(.system(.body, design: .monospaced))
                            .foregroundColor(.white.opacity(0.92))
                    }
                }
            }
        }
    }

    private func resultCard(_ result: IPCheckResult) -> some View {
        card {
            sectionTitle("检测结果", "checkmark.shield")
            HStack(alignment: .center, spacing: 18) {
                ZStack {
                    Circle().stroke(Color.white.opacity(0.10), lineWidth: 10)
                    Circle()
                        .trim(from: 0, to: CGFloat(result.purity) / 100)
                        .stroke(purityColor(result.purity),
                                style: StrokeStyle(lineWidth: 10, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    VStack(spacing: 0) {
                        Text("\(result.purity)%")
                            .font(.system(size: 26, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                        Text("纯净度").font(.caption2).foregroundColor(.white.opacity(0.55))
                    }
                }
                .frame(width: 104, height: 104)

                VStack(alignment: .leading, spacing: 8) {
                    Text(result.ip)
                        .font(.system(size: 20, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                    HStack(spacing: 8) {
                        badge(result.classification, color(for: result.classification))
                        badge(isDomestic(result) ? "国内直连" : "国外出口", .cyan)
                    }
                    Text("\(result.country) · \(result.isp)")
                        .font(.footnote).foregroundColor(.white.opacity(0.6))
                }
                Spacer()
            }
            Divider().background(Color.white.opacity(0.12))
            Button {
                withAnimation { showDetail.toggle() }
            } label: {
                HStack {
                    Text("详细信息").font(.subheadline).foregroundColor(.white.opacity(0.7))
                    Spacer()
                    Image(systemName: showDetail ? "chevron.up" : "chevron.down")
                        .foregroundColor(.cyan)
                }
            }
            if showDetail {
            pingIPRow
            row("位置", result.country)
            row("运营商", result.isp)
            row("ASN", result.asn)
            row("机房", result.isHosting)
            row("代理", result.isProxy)
            row("移动网络", result.isMobile)
            ForEach(result.scoreItems) { item in
                HStack {
                    Text(item.label).font(.footnote).foregroundColor(.white.opacity(0.5))
                    Spacer()
                    Text(item.delta == 0 ? "±0" : "\(item.delta)")
                        .font(.footnote)
                        .foregroundColor(item.delta == 0 ? .white.opacity(0.5) : .orange)
                }
            }
            Text("纯净度为按公开信号透明估算，非付费风控库权威分。")
                .font(.caption2).foregroundColor(.white.opacity(0.4))
            }
        }
    }

    private var gaugeNode: String {
        if let range = webSpeedResult.range(of: "节点 ") {
            let tail = webSpeedResult[range.upperBound...]
            return String(tail.prefix(while: { $0 != " " && $0 != "·" }))
        }
        if let start = webSpeedResult.range(of: "测速网 · "),
           let end = webSpeedResult.range(of: "）", range: start.upperBound..<webSpeedResult.endIndex) {
            return String(webSpeedResult[start.upperBound..<end.lowerBound])
        }
        return ""
    }

    private func runWebSpeedAndWait() async {
        webSpeedResult = "国内直连测速中 · 正在连接测速网节点…"
        gaugeSamples = []
        gaugeUploadSamples = []
        gaugeFinished = false
        showGauge = true
        showWebSpeed = true
        var waited = 0
        while showWebSpeed && waited < 220 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            waited += 1
        }
        // 第二方案：测速网节点不可用时，自动用国内镜像测，数值合并进国内直连方格
        if webSpeedResult.hasPrefix("测速网测速失败") {
            webSpeedResult = "测速网节点不可用，启用第二方案：国内镜像测速中…"
            let fallback = await SpeedService.mirrorFallback { name, liveMbps in
                Task { @MainActor in
                    webSpeedResult = name == "Cloudflare 上传"
                        ? String(format: "第二方案测速中 · Cloudflare 平台 · 上传 %.1f Mbps", liveMbps)
                        : String(format: "第二方案测速中 · %@ · 下载 %.1f Mbps", name, liveMbps)
                }
            }
            if let fallback = fallback {
                webSpeedResult = String(format: "国内直连结果（第二方案 · %@，上传 Cloudflare）：下载 %.1f Mbps · 上传 %.1f Mbps · 时延 %.0f ms",
                                        fallback.name, fallback.download, fallback.upload, fallback.latency)
            } else {
                webSpeedResult = "国内直连测速失败：测速网与国内镜像均不可用"
            }
        }
    }

    private func runSequencedSpeed() async {
        vm.speedResult = nil
        vm.liveExit = [:]
        vm.errorText = nil
        webSpeedResult = ""
        speedPhase = "正在检测当前 IP…"
        await vm.checkCurrent()
        let country = vm.checkResult?.country ?? ""
        let isDomestic = country.hasPrefix("China") || country.contains("中国")
        if isDomestic {
            // 国内直连 IP：只测国内直连，不测出口（出口就是本机宽带，重复测没意义）
            speedPhase = "国内直连测速中…"
            await runWebSpeedAndWait()
        } else {
            speedPhase = "第 1 步 / 共 2 步：出口测速中…"
            await vm.runSpeedTest()
            speedPhase = "第 2 步 / 共 2 步：国内直连测速中…"
            await runWebSpeedAndWait()
        }
        speedPhase = "测速完成"
    }

    private func speedCard(_ speed: SpeedResult?) -> some View {
        card {
            sectionTitle("测速结果", "speedometer")
            if !speedPhase.isEmpty {
                HStack(spacing: 10) {
                    if speedPhase != "测速完成" { ProgressView().tint(.cyan) }
                    Text(speedPhase).font(.subheadline).foregroundColor(.white.opacity(0.8))
                }
                if vm.isTesting && !vm.statusText.isEmpty {
                    Text(vm.statusText).font(.footnote).foregroundColor(.cyan.opacity(0.85))
                }
            }
            if let speed = speed {
                Text(speed.serverLabel).font(.footnote).foregroundColor(.white.opacity(0.6))
                ForEach(speed.sourceLines, id: \.self) { line in
                    Text(line).font(.subheadline).foregroundColor(.white.opacity(0.9))
                }
            }
            if !webSpeedResult.isEmpty && !showGauge {
                Text(webSpeedResult)
                    .font(.subheadline).foregroundColor(.cyan)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if showGauge {
                SpeedGaugeView(
                    phase: gaugeFinished ? "完成" : ((Double(webValue("上传") ?? "") ?? 0) > 0 ? "上传" : "下载"),
                    current: gaugeFinished ? 0 : ((Double(webValue("上传") ?? "") ?? 0) > 0 ? (Double(webValue("上传") ?? "") ?? 0) : (Double(webValue("下载") ?? "") ?? 0)),
                    download: Double(webValue("下载") ?? "") ?? 0,
                    upload: Double(webValue("上传") ?? "") ?? 0,
                    latency: Double(webValue("时延") ?? "") ?? 0,
                    jitter: Double(webValue("抖动") ?? "") ?? 0,
                    ip: vm.checkResult?.ip ?? "",
                    carrier: vm.checkResult?.isp ?? "",
                    node: gaugeNode,
                    status: webSpeedResult.isEmpty ? "国内直连测速中…" : webSpeedResult,
                    samples: gaugeSamples,
                    uploadSamples: gaugeUploadSamples,
                    onClose: { showGauge = false })
            }
            if !showGauge {
            HStack(spacing: 12) {
                metric("下载", exitText(speed?.downloadMbps, "download"), "Mbps", "arrow.down.circle.fill", .cyan, webValue("下载"))
                metric("上传", exitText(speed?.uploadMbps, "upload"), "Mbps", "arrow.up.circle.fill", .purple, webValue("上传"))
            }
            HStack(spacing: 12) {
                metric("延迟", exitText(speed?.latencyMs, "latency"), "ms", "timer", .green, webValue("时延"))
                metric("抖动", exitText(speed?.jitterMs, "jitter"), "ms", "waveform.path", .orange, webValue("抖动"))
            }
            }
            Text("白色为出口 IP 测速，青色为国内直连测速（测速网）")
                .font(.caption2).foregroundColor(.white.opacity(0.4))
        }
    }

    private func exitText(_ final: Double?, _ key: String) -> String {
        if let final = final { return String(format: key == "download" || key == "upload" ? "%.1f" : "%.0f", final) }
        if let live = vm.liveExit[key] { return String(format: key == "download" || key == "upload" ? "%.1f" : "%.0f", live) }
        return "0"
    }

    private func webValue(_ keyword: String) -> String? {
        let pattern = keyword + "\\s*([0-9]+(\\.[0-9]+)?)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = webSpeedResult as NSString
        guard let m = regex.firstMatch(in: webSpeedResult, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1 else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    private func metric(_ title: String, _ value: String, _ unit: String, _ icon: String, _ tint: Color, _ web: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundColor(tint)
                Text(title).font(.footnote).foregroundColor(.white.opacity(0.6))
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("出口").font(.caption2).foregroundColor(.white.opacity(0.45))
                    .frame(width: 44, alignment: .leading)
                Text(value).font(.system(size: 22, weight: .bold, design: .rounded)).foregroundColor(.white)
                    .lineLimit(1).minimumScaleFactor(0.6)
                Text(unit).font(.caption).foregroundColor(.white.opacity(0.5))
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("国内直连").font(.caption2).foregroundColor(.cyan.opacity(0.8))
                    .frame(width: 44, alignment: .leading)
                Text(web ?? "0").font(.system(size: 22, weight: .bold, design: .rounded)).foregroundColor(.cyan)
                    .lineLimit(1).minimumScaleFactor(0.6)
                Text(unit).font(.caption).foregroundColor(.cyan.opacity(0.6))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var actionCard: some View {
        card {
            Button {
                Task { await vm.checkCurrent() }
            } label: {
                Label("检测当前 IP", systemImage: "location.fill")
                    .font(.headline).foregroundColor(.white)
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                    .background(accentGradient)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(color: .cyan.opacity(0.35), radius: 12, x: 0, y: 6)
            }
            .disabled(vm.isChecking)
            .opacity(vm.isChecking ? 0.6 : 1)

            HStack(spacing: 10) {
                TextField("输入任意 IP，多个用空格隔开", text: $vm.inputIP)
                    .keyboardType(.numbersAndPunctuation)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .foregroundColor(.white)
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .background(Color.white.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.white.opacity(0.12), lineWidth: 1))
                Button("查询") {
                    Task { await vm.checkInput() }
                }
                .font(.headline).foregroundColor(.cyan)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(Color.cyan.opacity(0.15))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .disabled(vm.isChecking || vm.inputIP.isEmpty)
            }

            Button {
                Task { await runSequencedSpeed() }
            } label: {
                Label("一键测速", systemImage: "speedometer")
                    .font(.headline).foregroundColor(.white)
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                    .background(Color.white.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Color.white.opacity(0.16), lineWidth: 1))
            }
            .disabled(vm.isTesting || showWebSpeed)
            .opacity((vm.isTesting || showWebSpeed) ? 0.6 : 1)

            if let error = vm.errorText {
                Text(error.contains("TLS") || error.contains("secure connection")
                 ? "出口上传连接中断（TLS），已自动重试，仍失败可再测一次"
                 : error)
                .foregroundColor(.red.opacity(0.9)).font(.footnote)
            }
        }
    }

    private var batchCard: some View {
        card {
            sectionTitle("批量检测结果（\(vm.batchResults.count) 个）", "list.bullet.rectangle")
            ForEach(vm.batchResults) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.ip).font(.subheadline).bold().foregroundColor(.white)
                        Text("\(item.country) · \(item.isp)")
                            .font(.footnote).foregroundColor(.white.opacity(0.55))
                    }
                    Spacer()
                    badge("\(item.classification) · \(item.purity)%", purityColor(item.purity))
                }
            }
        }
    }

    private var historyCard: some View {
        card {
            Button {
                withAnimation { showHistory.toggle() }
            } label: {
                HStack {
                    sectionTitle("历史记录", "clock.arrow.circlepath")
                    Image(systemName: showHistory ? "chevron.up" : "chevron.down")
                        .foregroundColor(.cyan)
                }
            }
            if showHistory {
                HStack {
                    Spacer()
                    Button("清空") { vm.clearHistory() }
                        .font(.footnote).foregroundColor(.red.opacity(0.85))
                }
                ForEach(vm.history.prefix(15)) { item in
                    HStack(spacing: 8) {
                        Text(item.title).font(.footnote).foregroundColor(.white)
                            .lineLimit(1)
                        Text(item.detail).font(.caption).foregroundColor(.white.opacity(0.5))
                            .lineLimit(1).truncationMode(.tail)
                        Spacer()
                        Text(item.date, style: .time)
                            .font(.caption2).foregroundColor(.white.opacity(0.4))
                    }
                }
            }
        }
    }

    private func badge(_ text: String, _ tint: Color) -> some View {
        Text(text)
            .font(.caption).bold().foregroundColor(tint)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(tint.opacity(0.16))
            .clipShape(Capsule())
    }

    // pingip.cn 行：风险换算成纯净度（100-风险），圆环显示，绿色部分=可用程度，红色部分=风险
    private var pingIPRow: some View {
        HStack(spacing: 12) {
            Text("pingip.cn").foregroundColor(.white.opacity(0.55))
            Spacer()
            if pingIPResult.isEmpty {
                Text("查询中…").foregroundColor(.white.opacity(0.92))
            } else {
                Text(pingIPResult.replacingOccurrences(of: " · 风险", with: ""))
                    .foregroundColor(.white.opacity(0.92))
                    .multilineTextAlignment(.trailing)
                if let risk = pingIPRisk {
                    ZStack {
                        Circle().stroke(Color.red.opacity(0.85), lineWidth: 6)
                        Circle().trim(from: 0, to: CGFloat(max(0, min(100, 100 - risk))) / 100)
                            .stroke(Color.green, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        VStack(spacing: 0) {
                            Text("\(100 - risk)%").font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                            Text("纯净度").font(.system(size: 9)).foregroundColor(.white.opacity(0.55))
                        }
                    }
                    .frame(width: 52, height: 52)
                }
            }
        }
        .font(.subheadline)
    }

    private var pingIPRisk: Int? {
        guard let range = pingIPResult.range(of: "风险"),
              let pct = pingIPResult[range.upperBound...].firstIndex(of: "%") else { return nil }
        let digits = pingIPResult[range.upperBound..<pct].filter { $0.isNumber }
        return Int(digits)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundColor(.white.opacity(0.55))
            Spacer()
            Text(value).foregroundColor(.white.opacity(0.92))
                .multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }

    private func isDomestic(_ result: IPCheckResult) -> Bool {
        result.country.contains("China") || result.country.contains("CN") || result.country.contains("中国")
    }

    private func color(for classification: String) -> Color {
        switch classification {
        case "住宅宽带": return .green
        case "住宅宽带（有分歧）": return .yellow
        case "机房": return .red
        case "移动网络": return .blue
        default: return .orange
        }
    }

    private func purityColor(_ purity: Int) -> Color {
        if purity >= 80 { return .green }
        if purity >= 50 { return .orange }
        return .red
    }
}


// MARK: - 测速网网页自动测速（App 内隐藏打开移动版网站，自动点测速并回传节点与实时速度）
struct SpeedWebView: UIViewRepresentable {
    @Binding var result: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(context.coordinator, name: "speedResult")
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        webView.navigationDelegate = context.coordinator
        context.coordinator.webView = webView
        if let url = URL(string: "https://m.speedtest.cn/") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: SpeedWebView
        var startedAt = Date()
        var finished = false
        var lastDown: String?
        var lastPing: String?
        var lastJitter: String?
        weak var webView: WKWebView?
        var nodeRetries = 0
        init(_ parent: SpeedWebView) { self.parent = parent }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            startedAt = Date()
            // 关弹窗（安装APP广告/引导提示）→ 点大圆测速按钮（class 已实测）→ 每 0.1 秒回传页面文字
            let js = """
            (function(){
              if (window.__autoSpeed) return;
              window.__autoSpeed = true;
              var tick = 0;
              var testRunning = false;
              var timer = setInterval(function(){
                tick++;
                var popup = false;
                var els = [];
                if (!testRunning) {
                  els = Array.prototype.slice.call(document.querySelectorAll('button, a, div, span, i'));
                  els.forEach(function(el){
                    var t = (el.innerText || '').trim();
                    if (t === '我知道了' || t === '暂不安装' || t === '以后再说' || t === '×' || t === '✕' || t === '╳') {
                      popup = true;
                      if (el.click) el.click();
                    }
                  });
                }
                var text = document.body ? document.body.innerText : '';
                if (!testRunning) {
                  var speedLines = text.split(String.fromCharCode(10));
                  var hasLiveSpeed = false;
                  for (var li = 1; li < speedLines.length; li++) {
                    var prevLine = speedLines[li - 1].trim();
                    if (speedLines[li].trim() === 'Mbps' && prevLine !== '' && !isNaN(Number(prevLine)) && Number(prevLine) > 0) { hasLiveSpeed = true; break; }
                  }
                  if (text.indexOf('使用流量') >= 0 || ((text.indexOf('正在连接测速节点') >= 0 || text.indexOf('下载 / Mbps') >= 0 || text.indexOf('下载/Mbps') >= 0) && hasLiveSpeed)) {
                    testRunning = true;
                  }
                }
                var alreadyStarted = text.indexOf('正在连接测速节点') >= 0 || text.indexOf('下载 / Mbps') >= 0 || text.indexOf('下载/Mbps') >= 0;
                if (!testRunning && !alreadyStarted) {
                  var closers = document.querySelectorAll('[class*="close"], [class*="Close"]');
                  Array.prototype.forEach.call(closers, function(el){
                    var r = el.getBoundingClientRect();
                    if (r.width > 0 && r.width < 80 && r.height > 0 && r.height < 80 && el.click) el.click();
                  });
                }
                var started = text.indexOf('正在连接测速节点') >= 0 || text.indexOf('下载 / Mbps') >= 0 || text.indexOf('下载/Mbps') >= 0;
                // 每 2 秒点一次测速大圆，直到真正开始（最多点约 60 秒）
                if (!started && !popup && tick % 20 === 0) {
                  var targets = [];
                  var byClass = document.querySelector('.start-speed-circle') || document.querySelector('.start-circle');
                  if (byClass) targets.push(byClass);
                  els.forEach(function(el){
                    var t = (el.innerText || '').trim();
                    if (t === '测速') {
                      var r = el.getBoundingClientRect();
                      if (r.width >= 60 && r.height >= 40) targets.push(el);
                    }
                  });
                  targets.forEach(function(btn){
                    var node = btn;
                    for (var depth = 0; depth < 4 && node; depth++) {
                      var r = node.getBoundingClientRect();
                      var cx = r.left + r.width / 2, cy = r.top + r.height / 2;
                      ['touchstart','touchend','mousedown','mouseup','click'].forEach(function(type){
                        var ev;
                        try { ev = new MouseEvent(type, {bubbles:true, cancelable:true, clientX:cx, clientY:cy}); }
                        catch(e) { ev = new Event(type, {bubbles:true, cancelable:true}); }
                        node.dispatchEvent(ev);
                      });
                      if (node.click) node.click();
                      node = node.parentElement;
                    }
                  });
                }
                window.webkit.messageHandlers.speedResult.postMessage(text);
              }, 100);
              setTimeout(function(){ clearInterval(timer); }, 150000);
            })();
            """
            webView.evaluateJavaScript(js, completionHandler: nil)
        }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard !finished, let text = message.body as? String else { return }
            let lines = text.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }

            func capture(_ pattern: String) -> String? {
                guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
                let ns = text as NSString
                guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
                      m.numberOfRanges > 1 else { return nil }
                return ns.substring(with: m.range(at: 1))
            }

            // 节点名：如「西安移动」，排除本机运营商「中国移动」
            var node = ""
            for line in lines {
                let name = line.replacingOccurrences(of: ">", with: "").trimmingCharacters(in: .whitespaces)
                if name.range(of: "^[\\u4e00-\\u9fa5]{2,8}(移动|电信|联通)$", options: .regularExpression) != nil,
                   !name.hasPrefix("中国") {
                    node = name
                    break
                }
            }

            // 最终结果：下载 / Mbps 使用流量xxM 145.89
            let downFinal = capture("下载\\s*/\\s*Mbps\\s*使用流量\\s*[0-9.]+M\\s*([0-9]+(\\.[0-9]+)?)")
            let upFinal = capture("上传\\s*/\\s*Mbps\\s*使用流量\\s*[0-9.]+M\\s*([0-9]+(\\.[0-9]+)?)")
            // 浏览器版测速网常常测不了上传（页面明说「上传速度无法测试」），
            // 这时下载测完就是最终结果，不能一直等一个永远不会出现的上传数值，
            // 否则界面会停在下载爬升途中的中间值，看起来比网站单独测慢很多。
            let uploadUnavailable = text.contains("上传速度无法测试") || text.contains("由于浏览器限制")
            if let down = downFinal, upFinal != nil || uploadUnavailable {
                finished = true
                var parts = ["下载 \(down) Mbps"]
                if let up = upFinal {
                    parts.append("上传 \(up) Mbps")
                } else {
                    parts.append("上传 0 Mbps（测速网浏览器版无法测上传）")
                }
                if let ping = capture("时延\\s*/\\s*ms\\s*([0-9]+)") {
                    parts.append("时延 \(ping) ms")
                }
                if let jitter = capture("抖动\\s*/\\s*ms\\s*([0-9]+(\\.[0-9]+)?)") {
                    parts.append("抖动 \(jitter) ms")
                }
                parent.result = "国内直连结果（测速网" + (node.isEmpty ? "）" : " · \(node)）") + "：" + parts.joined(separator: " · ")
                return
            }

            // 实时速度：中央大数字单独一行，下一行是 Mbps
            var live: String?
            for i in lines.indices where lines[i] == "Mbps" && i > 0 {
                if Double(lines[i - 1]) != nil { live = lines[i - 1] }
            }
            // 测好的参数立刻保留显示，不等全部测完
            if let downFinal = downFinal { lastDown = downFinal }
            if let ping = capture("时延\\s*/\\s*ms\\s*([0-9]+)") { lastPing = ping }
            if let jitter = capture("抖动\\s*/\\s*ms\\s*([0-9]+(\\.[0-9]+)?)") { lastJitter = jitter }
            var liveParts: [String] = []
            if let lastDown = lastDown { liveParts.append("下载 \(lastDown) Mbps") }
            let stage = downFinal == nil ? "下载" : "上传"
            if let live = live, let value = Double(live), value > 0 {
                if stage == "上传" || lastDown == nil {
                    liveParts.append("\(stage) \(live) Mbps")
                }
            }
            if let lastPing = lastPing { liveParts.append("时延 \(lastPing) ms") }
            if let lastJitter = lastJitter { liveParts.append("抖动 \(lastJitter) ms") }
            if !liveParts.isEmpty {
                parent.result = "测速中" + (node.isEmpty ? "" : " · 节点 \(node)") + " · " + liveParts.joined(separator: " · ")
            } else if !node.isEmpty {
                parent.result = "测速中 · 节点 \(node) · 正在连接…"
            }

            if text.contains("ip获取失败") || text.contains("IP获取失败") {
                finished = true
                parent.result = "测速网测速失败：测速网没识别到当前 IP，请关节点后重试"
                return
            }
            if Date().timeIntervalSince(startedAt) > 100 {
                finished = true
                parent.result = "测速网测速失败：节点没连上，请再点一次"
            }
        }
    }
}
// MARK: - pingip.cn 自动查询（隐藏网页，自动填入检测到的 IP）
struct PingIPWebView: UIViewRepresentable {
    let ip: String
    @Binding var result: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(context.coordinator, name: "pingIPResult")
        let script = WKUserScript(source: Coordinator.pollJS, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        config.userContentController.addUserScript(script)
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        webView.navigationDelegate = context.coordinator
        if let url = URL(string: "https://pingip.cn/?ip=\(ip)") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: PingIPWebView
        var finished = false
        init(_ parent: PingIPWebView) { self.parent = parent }

        static let pollJS = """
        (function(){
          if (window.__pingIP) return;
          window.__pingIP = true;
          var tick = 0;
          var timer = setInterval(function(){
            tick++;
            var text = document.body ? document.body.innerText : '';
            var ready = /风险[^0-9]{0,10}[0-9]+%/.test(text) && (text.indexOf('家庭宽带') >= 0 || text.indexOf('IP 类型') >= 0 || text.indexOf('IP类型') >= 0);
            if (ready) {
              window.webkit.messageHandlers.pingIPResult.postMessage(text);
              clearInterval(timer);
            } else if (tick > 70) {
              window.webkit.messageHandlers.pingIPResult.postMessage('TIMEOUT');
              clearInterval(timer);
            }
          }, 500);
        })();
        """

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            webView.evaluateJavaScript(Coordinator.pollJS)
        }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard !finished, let text = message.body as? String else { return }
            finished = true
            if text == "TIMEOUT" {
                parent.result = "查询超时"
                return
            }
            var parts: [String] = []
            if text.contains("家庭宽带") { parts.append("家庭宽带IP") }
            if text.contains("机房") && text.contains("未检测到") == false && parts.isEmpty { parts.append("机房IP") }
            if text.contains("广播 IP") || text.contains("广播IP") { parts.append("广播IP") }
            if text.contains("原生 IP") || text.contains("原生IP") { parts.append("原生IP") }
            if let range = text.range(of: "风险[^0-9]{0,10}([0-9]+)%", options: .regularExpression) {
                let matched = String(text[range])
                if let numRange = matched.range(of: "[0-9]+", options: .regularExpression) {
                    parts.append("风险\(matched[numRange])%")
                }
            }
            parent.result = parts.isEmpty ? "已查询（未解析到类型）" : parts.joined(separator: " · ")
        }
    }
}


// MARK: - 国内直连测速表（按测速网表盘样式移植，数据来自内部测速网测速）
struct SpeedGaugeView: View {
    let phase: String
    let current: Double
    let download: Double
    let upload: Double
    let latency: Double
    let jitter: Double
    let ip: String
    let carrier: String
    let node: String
    let status: String
    let samples: [Double]
    let uploadSamples: [Double]
    let onClose: () -> Void

    private let ticks: [Double] = [0, 5, 10, 25, 50, 100, 150, 300, 500]

    private func fraction(_ value: Double) -> Double {
        let clamped = min(max(value, 0), 500)
        return log10(1 + clamped) / log10(501)
    }

    var body: some View {
        VStack(spacing: 10) {
                    HStack {
                        Text("国内直连测速").font(.headline).foregroundColor(.white)
                        Spacer()
                        Button("关闭") { onClose() }.foregroundColor(.cyan)
                    }

                    ZStack {
                        Circle()
                            .trim(from: 0, to: 0.75)
                            .stroke(Color.white.opacity(0.18), style: StrokeStyle(lineWidth: 16, lineCap: .round))
                            .rotationEffect(.degrees(135))
                        Circle()
                            .trim(from: 0, to: 0.75 * fraction(current))
                            .stroke(Color(red: 0.05, green: 0.95, blue: 0.85),
                                    style: StrokeStyle(lineWidth: 16, lineCap: .round))
                            .rotationEffect(.degrees(135))
                            .animation(.easeOut(duration: 0.1), value: current)
                        ForEach(ticks, id: \.self) { tick in
                            let angle = (135 + 270 * fraction(tick)) * Double.pi / 180
                            Text("\(Int(tick))")
                                .font(.subheadline)
                                .foregroundColor(tick <= current ? Color(red: 0.05, green: 0.95, blue: 0.85) : .white.opacity(0.85))
                                .offset(x: cos(angle) * 80, y: sin(angle) * 80)
                        }
                        Rectangle()
                            .fill(Color(red: 0.05, green: 0.95, blue: 0.85))
                            .frame(width: 5, height: 46)
                            .offset(y: -52)
                            .rotationEffect(.degrees(-135 + 270 * fraction(current)))
                            .animation(.easeOut(duration: 0.1), value: current)
                        VStack(spacing: 2) {
                            Text(phase).font(.headline.bold())
                                .foregroundColor(phase == "上传" ? .purple : Color(red: 0.05, green: 0.95, blue: 0.85))
                            Text(current    ==             0            ?    "0"    :    String(format:"%.2f",current))
                                .font(.system(size: 34, weight: .bold, design: .rounded))
                                .foregroundColor(.white)
                            Text("Mbps").font(.title3).foregroundColor(.white.opacity(0.85))
                        }
                        .offset(y: 34)
                    }
                    .frame(width: 204, height: 204)

                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Text("下载 / Mbps").font(.footnote).foregroundColor(.white.opacity(0.6))
                            Spacer()
                            Text(String(format: "%.2f", download)).foregroundColor(Color(red: 0.05, green: 0.95, blue: 0.85))
                                .font(.headline.bold())
                        }
                        curve
                        HStack {
                            Text("上传 / Mbps").font(.footnote).foregroundColor(.white.opacity(0.6))
                            Spacer()
                            Text(upload > 0 ? String(format: "%.2f", upload) : "-")
                                .foregroundColor(.white).font(.headline.bold())
                        }
                        uploadCurve
                        HStack {
                            Text("下载带宽").font(.footnote).foregroundColor(.white.opacity(0.6))
                            Text(String(format: "%.2f Mbps", download)).font(.headline.bold())
                                .foregroundColor(Color(red: 0.05, green: 0.95, blue: 0.85))
                            Spacer()
                            Text("上传带宽").font(.footnote).foregroundColor(.white.opacity(0.6))
                            Text(String(format: "%.2f Mbps", upload)).font(.headline.bold()).foregroundColor(.purple)
                        }
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("时延 / ms").font(.footnote).foregroundColor(.white.opacity(0.6))
                                Text(latency > 0 ? "\(Int(latency))" : "-").foregroundColor(.white).font(.headline.bold())
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 4) {
                                Text("抖动 / ms").font(.footnote).foregroundColor(.white.opacity(0.6))
                                Text(jitter > 0 ? String(format: "%.2f", jitter) : "-").foregroundColor(.white).font(.headline.bold())
                            }
                        }
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(ip.isEmpty ? "-" : ip).foregroundColor(.white).font(.headline)
                                Text(carrier.isEmpty ? "国内直连" : carrier).foregroundColor(.white.opacity(0.7))
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 4) {
                                Text(node.isEmpty ? "正在连接节点…" : node).foregroundColor(.cyan).font(.headline)
                                Text("测速网节点").foregroundColor(.white.opacity(0.7))
                            }
                        }
                    }
                }
        .frame(maxWidth: .infinity)
        .padding(10)
        .background(Color(red: 0.02, green: 0.03, blue: 0.09))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var curve: some View {
        GeometryReader { geo in
            Path { path in
                guard samples.count > 1 else { return }
                let maxValue = max(samples.max() ?? 1, 1)
                for (index, value) in samples.enumerated() {
                    let x = geo.size.width * CGFloat(index) / CGFloat(samples.count - 1)
                    let y = geo.size.height - geo.size.height * CGFloat(value / maxValue) * 0.9 - 2
                    if index == 0 { path.move(to: CGPoint(x: x, y: y)) }
                    else { path.addLine(to: CGPoint(x: x, y: y)) }
                }
            }
            .stroke(Color(red: 0.05, green: 0.95, blue: 0.85), lineWidth: 2)
        }
        .frame(height: 48)
        .background(Color.white.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var uploadCurve: some View {
        GeometryReader { geo in
            Path { path in
                guard uploadSamples.count > 1 else { return }
                let maxValue = max(uploadSamples.max() ?? 1, 1)
                for (index, value) in uploadSamples.enumerated() {
                    let x = geo.size.width * CGFloat(index) / CGFloat(uploadSamples.count - 1)
                    let y = geo.size.height - geo.size.height * CGFloat(value / maxValue) * 0.9 - 2
                    if index == 0 { path.move(to: CGPoint(x: x, y: y)) }
                    else { path.addLine(to: CGPoint(x: x, y: y)) }
                }
            }
            .stroke(Color.purple, lineWidth: 2)
        }
        .frame(height: 48)
        .background(Color.white.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}
