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
        errorText = nil
        do {
            statusText = "先检测当前线路…"
            let ip = try await IPService.currentIP()
            let info = try await IPService.lookup(ip)
            checkResult = info
            let domestic = info.country.contains("China") || info.country.contains("CN") || info.country.contains("中国")
            let result = try await SpeedService.run(domestic: domestic, country: info.country, isp: info.isp, region: info.country) { [weak self] text in
                Task { @MainActor in self?.statusText = text }
            }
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
    @State private var webSpeedResult = ""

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
            bgGradient.ignoresSafeArea()
            Circle().fill(Color.cyan.opacity(0.18)).frame(width: 320, height: 320)
                .blur(radius: 90).offset(x: 140, y: -320)
            Circle().fill(Color.purple.opacity(0.16)).frame(width: 280, height: 280)
                .blur(radius: 90).offset(x: -150, y: 360)

            if showWebSpeed {
                SpeedWebView(result: $webSpeedResult)
                    .frame(width: 390, height: 700)
                    .opacity(0.01)
                    .offset(x: -1000, y: -1000)
                    .allowsHitTesting(false)
            }
            ScrollView {
                VStack(spacing: 18) {
                    header
                    localCard
                    if let result = vm.checkResult { resultCard(result) }
                    if let speed = vm.speedResult { speedCard(speed) }
                    actionCard
                    if vm.batchResults.count > 1 { batchCard }
                    if !vm.history.isEmpty { historyCard }
                }
                .padding(20)
            }
        }
        .preferredColorScheme(.dark)
        .onChange(of: webSpeedResult) { newValue in
            if newValue.hasPrefix("测速网结果") { showWebSpeed = false }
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
            HStack {
                sectionTitle("手机本地 IP", "iphone")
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

    private func speedCard(_ speed: SpeedResult) -> some View {
        card {
            sectionTitle("测速结果", "speedometer")
            Text(speed.serverLabel).font(.footnote).foregroundColor(.white.opacity(0.6))
            ForEach(speed.sourceLines, id: \.self) { line in
                Text(line).font(.subheadline).foregroundColor(.white.opacity(0.9))
            }
            HStack(spacing: 12) {
                metric("下载", String(format: "%.1f", speed.downloadMbps), "Mbps", "arrow.down.circle.fill", .cyan)
                metric("上传", String(format: "%.1f", speed.uploadMbps), "Mbps", "arrow.up.circle.fill", .purple)
            }
            HStack(spacing: 12) {
                metric("延迟", String(format: "%.0f", speed.latencyMs), "ms", "timer", .green)
                metric("抖动", String(format: "%.0f", speed.jitterMs), "ms", "waveform.path", .orange)
            }
        }
    }

    private func metric(_ title: String, _ value: String, _ unit: String, _ icon: String, _ tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundColor(tint)
                Text(title).font(.footnote).foregroundColor(.white.opacity(0.6))
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).font(.system(size: 26, weight: .bold, design: .rounded)).foregroundColor(.white)
                Text(unit).font(.caption).foregroundColor(.white.opacity(0.5))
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
                Task { await vm.runSpeedTest() }
            } label: {
                Label("一键测速", systemImage: "speedometer")
                    .font(.headline).foregroundColor(.white)
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                    .background(Color.white.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Color.white.opacity(0.16), lineWidth: 1))
            }
            .disabled(vm.isTesting)
            .opacity(vm.isTesting ? 0.6 : 1)
            Button {
                webSpeedResult = ""
                showWebSpeed = true
            } label: {
                Label("测速网测速（自动）", systemImage: "globe")
                    .font(.headline).foregroundColor(.white)
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                    .background(Color.white.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Color.white.opacity(0.16), lineWidth: 1))
            }
            if showWebSpeed && webSpeedResult.isEmpty {
                Text("测速中 · 正在连接测速网节点…")
                    .font(.subheadline).foregroundColor(.cyan)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !webSpeedResult.isEmpty {
                Text(webSpeedResult)
                    .font(.subheadline).foregroundColor(.cyan)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if vm.isChecking || vm.isTesting {
                HStack(spacing: 10) {
                    ProgressView().tint(.cyan)
                    Text(vm.statusText).foregroundColor(.white.opacity(0.65))
                }
            }
            if let error = vm.errorText {
                Text(error).foregroundColor(.red.opacity(0.9)).font(.footnote)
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
            HStack {
                sectionTitle("历史记录", "clock.arrow.circlepath")
                Button("清空") { vm.clearHistory() }
                    .font(.footnote).foregroundColor(.red.opacity(0.85))
            }
            ForEach(vm.history) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(.subheadline).bold().foregroundColor(.white)
                    Text(item.detail).font(.footnote).foregroundColor(.white.opacity(0.55))
                    Text(item.date, style: .time)
                        .font(.caption2).foregroundColor(.white.opacity(0.4))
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

// MARK: - 测速网网页自动测速（App 内打开网站，自动点测速并回传结果）
struct SpeedWebView: UIViewRepresentable {
    @Binding var result: String
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(context.coordinator, name: "speedResult")
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        webView.navigationDelegate = context.coordinator
        if let url = URL(string: "https://www.speedtest.cn/") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: SpeedWebView
        var clicked = false
        init(_ parent: SpeedWebView) { self.parent = parent }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            let js = """
            (function(){
              if (window.__autoSpeed) return;
              window.__autoSpeed = true;
              var tries = 0;
              var timer = setInterval(function(){
                tries++;
                if (tries <= 12) {
                var els = Array.prototype.slice.call(document.querySelectorAll('button, a, div, span'));
                var candidates = els.filter(function(el){
                  var t = (el.innerText || '').trim();
                  return t === '测速' || t === '开始测速' || t === '重新测速';
                });
                candidates.sort(function(a,b){
                  var ra = a.getBoundingClientRect(), rb = b.getBoundingClientRect();
                  return (rb.width*rb.height) - (ra.width*ra.height);
                });
                if (candidates.length > 0) {
                  var el = candidates[0];
                  ['touchstart','touchend','mousedown','mouseup','click'].forEach(function(type){
                    el.dispatchEvent(new Event(type, {bubbles:true, cancelable:true}));
                  });
                  if (el.click) el.click();
                }
                }
                var text = document.body ? document.body.innerText : '';
                window.webkit.messageHandlers.speedResult.postMessage(text);
                if (tries > 90) clearInterval(timer);
              }, 1000);
            })();
            """
            webView.evaluateJavaScript(js, completionHandler: nil)
        }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard let text = message.body as? String else { return }
            func grab(_ keywords: [String], unit: String) -> String? {
                for keyword in keywords {
                    if let range = text.range(of: keyword) {
                        let tail = String(text[range.upperBound...].prefix(40))
                        let numbers = tail.components(separatedBy: CharacterSet(charactersIn: "0123456789.").inverted)
                            .filter { !$0.isEmpty && $0 != "." }
                        if let first = numbers.first, let value = Double(first), value > 0 {
                            return "\(keyword) \(first) \(unit)"
                        }
                    }
                }
                return nil
            }
            var parts: [String] = []
            if let regex = try? NSRegularExpression(pattern: "([0-9]+([.][0-9]+)?)[ ]*Mbps") {
                let nsText = text as NSString
                let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
                for (index, match) in matches.prefix(2).enumerated() {
                    let value = nsText.substring(with: match.range(at: 1))
                    if let number = Double(value), number > 0 {
                        parts.append(index == 0 ? "下载 \(value) Mbps" : "上传 \(value) Mbps")
                    }
                }
            }
            if parts.isEmpty, let down = grab(["下载", "下行"], unit: "Mbps") { parts.append(down) }
            if parts.count < 2, let up = grab(["上传", "上行"], unit: "Mbps") { parts.append(up) }
            if let ping = grab(["延迟", "Ping", "ping"], unit: "ms") { parts.append(ping) }
            var node = ""
            if let regex = try? NSRegularExpression(pattern: "[一-龥]{2,6}(移动|电信|联通)") {
                let nsText = text as NSString
                if let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: nsText.length)) {
                    node = nsText.substring(with: match.range)
                }
            }
            if parts.count >= 3 {
                parent.result = "测速网结果" + (node.isEmpty ? "" : "（\(node)）") + "：" + parts.joined(separator: " · ")
            } else if !parts.isEmpty || !node.isEmpty {
                parent.result = "测速中" + (node.isEmpty ? "" : " · 节点 \(node)") + (parts.isEmpty ? "" : " · " + parts.joined(separator: " · "))
            }
        }
    }
}

struct SpeedWebSheet: View {
    @Binding var result: String
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("测速网自动测速中…").font(.headline)
                Spacer()
                Button("关闭") { dismiss() }
            }
            .padding()
            if !result.isEmpty {
                Text(result).font(.subheadline).foregroundColor(.cyan)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
            }
            SpeedWebView(result: $result)
                .frame(height: 1)
                .opacity(0.01)
            Spacer()
            if result.isEmpty {
                ProgressView()
                Text("正在内部自动测速，请稍等…").foregroundColor(.secondary)
                Spacer()
            }
        }
        .onChange(of: result) { newValue in
            if newValue.hasPrefix("测速网结果") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { dismiss() }
            }
        }
    }
}
