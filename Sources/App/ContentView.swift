import SwiftUI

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
            let result = try await SpeedService.run { [weak self] text in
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

    var body: some View {
        NavigationStack {
            List {
                Section("手机本地 IP") {
                    if vm.localIPs.isEmpty {
                        Text("未检测到本地 IP").foregroundColor(.secondary)
                    } else {
                        ForEach(vm.localIPs, id: \.self) { line in
                            Text(line)
                        }
                    }
                    Button {
                        vm.refreshLocalIPs()
                    } label: {
                        Label("重新检测本地 IP", systemImage: "iphone")
                    }
                }

                if let result = vm.checkResult {
                    Section("检测结果") {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(result.ip).font(.title3).bold()
                                Text(result.classification)
                                    .font(.headline)
                                    .foregroundColor(color(for: result.classification))
                            }
                            Spacer()
                            VStack {
                                Text("\(result.purity)%")
                                    .font(.system(size: 36, weight: .bold))
                                    .foregroundColor(purityColor(result.purity))
                                Text("纯净度").font(.caption).foregroundColor(.secondary)
                            }
                        }
                        row("位置", result.country)
                        row("运营商", result.isp)
                        row("ASN", result.asn)
                        row("机房", result.isHosting)
                        row("代理", result.isProxy)
                        row("移动网络", result.isMobile)
                        ForEach(result.scoreItems) { item in
                            HStack {
                                Text(item.label).font(.footnote).foregroundColor(.secondary)
                                Spacer()
                                Text(item.delta == 0 ? "±0" : "\(item.delta)")
                                    .font(.footnote)
                                    .foregroundColor(item.delta == 0 ? .secondary : .orange)
                            }
                        }
                        Text("纯净度为按 ipwho.is 公开信号透明估算，非付费风控库权威分。")
                            .font(.caption2).foregroundColor(.secondary)
                    }
                }

                if let speed = vm.speedResult {
                    Section("测速结果（Cloudflare）") {
                        row("下载", String(format: "%.1f Mbps", speed.downloadMbps))
                        row("上传", String(format: "%.1f Mbps", speed.uploadMbps))
                        row("延迟", String(format: "%.0f ms", speed.latencyMs))
                        row("抖动", String(format: "%.0f ms", speed.jitterMs))
                    }
                }

                Section {
                    Button {
                        Task { await vm.checkCurrent() }
                    } label: {
                        Label("检测当前出口 IP", systemImage: "location")
                    }
                    .disabled(vm.isChecking)

                    HStack {
                        TextField("输入任意 IP，多个用空格隔开", text: $vm.inputIP)
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        Button("查询") {
                            Task { await vm.checkInput() }
                        }
                        .disabled(vm.isChecking || vm.inputIP.isEmpty)
                    }

                    Button {
                        Task { await vm.runSpeedTest() }
                    } label: {
                        Label("一键测速（下载/上传/延迟）", systemImage: "speedometer")
                    }
                    .disabled(vm.isTesting)

                    if vm.isChecking || vm.isTesting {
                        HStack {
                            ProgressView()
                            Text(vm.statusText).foregroundColor(.secondary)
                        }
                    }
                    if let error = vm.errorText {
                        Text(error).foregroundColor(.red).font(.footnote)
                    }
                }

                if vm.batchResults.count > 1 {
                    Section("批量检测结果（\(vm.batchResults.count) 个）") {
                        ForEach(vm.batchResults) { item in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(item.ip).font(.subheadline).bold()
                                    Spacer()
                                    Text("\(item.classification) · \(item.purity)%")
                                        .font(.subheadline)
                                        .foregroundColor(purityColor(item.purity))
                                }
                                Text("\(item.country) · \(item.isp) · \(item.asn)")
                                    .font(.footnote).foregroundColor(.secondary)
                            }
                        }
                    }
                }

                if !vm.history.isEmpty {
                    Section("历史记录") {
                        ForEach(vm.history) { item in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title).font(.subheadline).bold()
                                Text(item.detail).font(.footnote).foregroundColor(.secondary)
                                Text(item.date, style: .time)
                                    .font(.caption2).foregroundColor(.secondary)
                            }
                        }
                        .onDelete { vm.deleteHistory(at: $0) }
                        Button("清空历史", role: .destructive) {
                            vm.clearHistory()
                        }
                    }
                }
            }
            .navigationTitle("IP纯净度与测速")
            .task {
                vm.refreshLocalIPs()
                if vm.checkResult == nil {
                    await vm.checkCurrent()
                }
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundColor(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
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
