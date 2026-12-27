import Foundation
import Darwin

enum ServiceError: LocalizedError {
    case badURL
    case badResponse(String)
    case invalidIP

    var errorDescription: String? {
        switch self {
        case .badURL: return "接口地址错误"
        case .badResponse(let message): return message
        case .invalidIP: return "IP 格式不对，请输入如 8.8.8.8"
        }
    }
}

enum Network {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    static func get(_ urlString: String) async throws -> Data {
        guard let url = URL(string: urlString) else { throw ServiceError.badURL }
        var lastError: Error?
        for attempt in 0..<2 {
            do {
                var request = URLRequest(url: url)
                request.cachePolicy = .reloadIgnoringLocalCacheData
                let (data, response) = try await session.data(for: request)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    throw ServiceError.badResponse("接口返回 HTTP \(http.statusCode)")
                }
                return data
            } catch let error as URLError {
                lastError = error
                if attempt < 1 {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }
        }
        throw ServiceError.badResponse("连不上检测服务器，检查节点连接后重试（\(lastError?.localizedDescription ?? "网络错误")）")
    }
}

enum IPService {
    /// 当前出口 IP：ipify 优先，失败自动换 ipwho.is、Cloudflare 备用源。
    static func currentIP() async throws -> String {
        struct Ipify: Decodable { let ip: String }
        if let data = try? await Network.get("https://api.ipify.org?format=json"),
           let decoded = try? JSONDecoder().decode(Ipify.self, from: data) {
            return decoded.ip
        }
        if let data = try? await Network.get("https://ipwho.is/"),
           let decoded = try? JSONDecoder().decode(IPWhoResponse.self, from: data),
           decoded.success {
            return decoded.ip
        }
        // 国内可直连的备用源（不开节点时也能测）
        if let data = try? await Network.get("https://myip.ipip.net"),
           let text = String(data: data, encoding: .utf8) {
            for token in text.components(separatedBy: CharacterSet(charactersIn: " ：:，,\n")) {
                let parts = token.split(separator: ".")
                if parts.count == 4, parts.allSatisfy({ Int($0) != nil }) {
                    return token
                }
            }
        }
        if let data = try? await Network.get("https://ip.3322.net"),
           let text = String(data: data, encoding: .utf8) {
            let ip = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if ip.split(separator: ".").count == 4 { return ip }
        }
        struct IPSB: Decodable { let ip: String }
        if let data = try? await Network.get("https://api.ip.sb/geoip"),
           let decoded = try? JSONDecoder().decode(IPSB.self, from: data) {
            return decoded.ip
        }
        let data = try await Network.get("https://www.cloudflare.com/cdn-cgi/trace")
        let text = String(data: data, encoding: .utf8) ?? ""
        for line in text.split(separator: "\n") where line.hasPrefix("ip=") {
            return String(line.dropFirst(3))
        }
        throw ServiceError.badResponse("获取当前出口 IP 失败，检查节点连接后重试")
    }

    /// 查询任意 IP（ipwho.is，HTTPS，已实测 hosting/isp 区分）。
    static func lookup(_ ip: String) async throws -> IPCheckResult {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF.:")
        guard !trimmed.isEmpty,
              trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw ServiceError.invalidIP
        }
        if let data = try? await Network.get("https://ipwho.is/\(trimmed)"),
           let decoded = try? JSONDecoder().decode(IPWhoResponse.self, from: data),
           decoded.success {
            return await crossCheck(evaluate(decoded))
        }
        // 备用源1：ip.sb
        struct IPSBGeo: Decodable {
            let ip: String
            let country: String?
            let region: String?
            let city: String?
            let isp: String?
            let organization: String?
            let asn: Int?
        }
        if let data = try? await Network.get("https://api.ip.sb/geoip/\(trimmed)"),
           let geo = try? JSONDecoder().decode(IPSBGeo.self, from: data) {
            let synthetic = IPWhoResponse(
                ip: geo.ip, success: true, country: geo.country, countryCode: nil,
                region: geo.region, city: geo.city,
                connection: IPWhoResponse.Connection(
                    asn: geo.asn, org: geo.organization, isp: geo.isp,
                    domain: nil, type: nil))
            return await crossCheck(evaluate(synthetic))
        }
        // 备用源2：ipinfo
        struct IPInfo: Decodable {
            let ip: String
            let city: String?
            let region: String?
            let country: String?
            let org: String?
        }
        let data = try await Network.get("https://ipinfo.io/\(trimmed)/json")
        let info = try JSONDecoder().decode(IPInfo.self, from: data)
        let synthetic = IPWhoResponse(
            ip: info.ip, success: true, country: info.country, countryCode: nil,
            region: info.region, city: info.city,
            connection: IPWhoResponse.Connection(
                asn: nil, org: info.org, isp: info.org, domain: nil, type: nil))
        return await crossCheck(evaluate(synthetic))
    }

    /// 透明估算评分：基础 100 分，逐项加减并展示依据。
    /// 这是按 ipwho.is 公开信号估算的分数，不是付费风控库的权威分。
    static func evaluate(_ r: IPWhoResponse) -> IPCheckResult {
        let connType = (r.connection?.type ?? "").lowercased()
        let isp = r.connection?.isp ?? r.connection?.org ?? ""
        let org = r.connection?.org ?? ""
        let haystack = (isp + " " + org + " " + (r.connection?.domain ?? "")).lowercased()

        let mobileKeywords = ["mobile", "wireless", "cellular", "docomo", "softbank mobile", "kddi mobile", "rakuten mobile"]
        let hostingKeywords = ["hosting", "cloud", "datacenter", "data center", "server", "vps", "vpn", "proxy", "amazon", "google", "microsoft", "alibaba", "tencent", "zenlayer", "cloudflare", "oracle", "ovh", "hetzner", "digitalocean", "linode", "vultr", "baidu"]
        let isMobileKeyword = mobileKeywords.contains { haystack.contains($0) }
        let isHostingKeyword = hostingKeywords.contains { haystack.contains($0) }

        var items: [ScoreItem] = []
        var score = 100
        func deduct(_ label: String, _ points: Int) {
            score -= points
            items.append(ScoreItem(label: label, delta: -points))
        }

        let classification: String
        let isHosting: String
        var isProxy = "未知"
        var isMobile = "否"

        switch connType {
        case "hosting":
            classification = "机房"
            isHosting = "是"
            deduct("连接类型为 hosting（机房/托管）", 70)
        case "isp":
            if isMobileKeyword {
                classification = "移动网络"
                isMobile = "是"
                deduct("运营商带移动网络特征", 5)
            } else {
                classification = "住宅宽带"
                items.append(ScoreItem(label: "连接类型为 isp（住宅宽带）", delta: 0))
            }
            isHosting = "否"
        case "business":
            classification = "机房"
            isHosting = "是"
            deduct("连接类型为 business（商业线路）", 40)
        case "education", "government":
            classification = "机房"
            isHosting = "是"
            deduct("连接类型为 \(connType)（机构网络）", 30)
        default:
            if isHostingKeyword {
                classification = "机房"
                isHosting = "是"
                deduct("运营商为云/机房厂商", 60)
            } else if isMobileKeyword {
                classification = "移动网络"
                isHosting = "未知"
                isMobile = "是"
                deduct("运营商带移动网络特征", 5)
            } else {
                classification = "未知"
                isHosting = "未知"
                deduct("连接类型未知（\(connType.isEmpty ? "无数据" : connType)）", 25)
            }
        }

        if isHostingKeyword && connType != "hosting" {
            deduct("运营商名称带机房/云/VPN 特征", 15)
            isProxy = "疑似"
        }
        if haystack.contains("vpn") || haystack.contains("proxy") {
            isProxy = "疑似"
        }
        if r.connection?.asn == nil || isp.isEmpty {
            deduct("缺少 ASN/运营商信息", 10)
        }
        if classification == "住宅宽带" {
            isProxy = "否（公开信号未标记）"
        }

        let purity = min(99, max(5, score))
        let locationParts = [r.country, r.region, r.city].compactMap { $0 }.filter { !$0.isEmpty }

        return IPCheckResult(
            ip: r.ip,
            classification: classification,
            purity: purity,
            scoreItems: items,
            country: locationParts.joined(separator: " / "),
            city: r.city ?? "-",
            isp: isp.isEmpty ? "-" : isp,
            asn: r.connection?.asn.map { "AS\($0)" } ?? "-",
            isHosting: isHosting,
            isProxy: isProxy,
            isMobile: isMobile,
            checkedAt: Date()
        )
    }
    /// 多源交叉验证：ip-api（proxy/hosting/mobile 标记）+ ipapi.is（公司/ASN 对照）。
    /// 与主源结论矛盾时扣分并在评分依据里标明分歧，不让单一数据源说了算。
    static func crossCheck(_ base: IPCheckResult) async -> IPCheckResult {
        var items = base.scoreItems
        var score = base.purity
        var isHosting = base.isHosting
        var isProxy = base.isProxy
        var isMobile = base.isMobile
        var classification = base.classification
        var sources = 1

        struct IPApi: Decodable {
            let status: String?
            let proxy: Bool?
            let hosting: Bool?
            let mobile: Bool?
        }
        async let ipApiData = try? await Network.get("http://ip-api.com/json/\(base.ip)?fields=status,proxy,hosting,mobile")
        async let ipapiIsData = try? await Network.get("https://api.ipapi.is/?q=\(base.ip)")
        if let data = await ipApiData,
           let api = try? JSONDecoder().decode(IPApi.self, from: data),
           api.status == "success" {
            sources += 1
            if api.hosting == true {
                if base.classification == "住宅宽带" {
                    score -= 25
                    items.append(ScoreItem(label: "交叉验证 ip-api：标记 hosting（机房），与住宅结论有分歧", delta: -25))
                    classification = "住宅宽带（有分歧）"
                    isHosting = "疑似（ip-api 标记）"
                } else {
                    items.append(ScoreItem(label: "交叉验证 ip-api：标记 hosting（机房），与主源一致", delta: 0))
                }
            } else if api.hosting == false {
                items.append(ScoreItem(label: "交叉验证 ip-api：未标记机房", delta: 0))
            }
            if api.proxy == true {
                score -= 30
                items.append(ScoreItem(label: "交叉验证 ip-api：标记 proxy（代理/VPN）", delta: -30))
                isProxy = "是（ip-api 标记）"
            } else if api.proxy == false {
                items.append(ScoreItem(label: "交叉验证 ip-api：未标记代理", delta: 0))
            }
            if api.mobile == true { isMobile = "是" }
        }

        struct IPApiIs: Decodable {
            let company: String?
            let asn: String?
            let isBogon: Bool?
            enum CodingKeys: String, CodingKey {
                case company, asn
                case isBogon = "is_bogon"
            }
        }
        if let data = await ipapiIsData,
           let api = try? JSONDecoder().decode(IPApiIs.self, from: data),
           api.company != nil || api.asn != nil {
            sources += 1
            if api.isBogon == true {
                score -= 40
                items.append(ScoreItem(label: "交叉验证 ipapi.is：bogon（未分配/伪造地址段）", delta: -40))
            } else {
                items.append(ScoreItem(label: "交叉验证 ipapi.is：\(api.company ?? api.asn ?? "已对照")", delta: 0))
            }
        }

        items.append(ScoreItem(label: "共 \(sources) 个数据源交叉验证", delta: 0))
        return IPCheckResult(
            ip: base.ip,
            classification: classification,
            purity: min(99, max(5, score)),
            scoreItems: items,
            country: base.country,
            city: base.city,
            isp: base.isp,
            asn: base.asn,
            isHosting: isHosting,
            isProxy: isProxy,
            isMobile: isMobile,
            checkedAt: base.checkedAt
        )
    }
}

enum SpeedService {
    // Cloudflare 测速端点（已用 curl 实测：__down 返回指定字节，__up POST 返回 200）。
    private static let downURL = "https://speed.cloudflare.com/__down?bytes="
    private static let upURL = "https://speed.cloudflare.com/__up"
    // 国内测速下载源：清华镜像（已实测支持 Range 分段下载）
    private static let domesticDownURL = "https://mirrors.tuna.tsinghua.edu.cn/debian-cd/current/amd64/iso-cd/debian-13.8.0-amd64-netinst.iso"

    /// 按线路选测速服务器：国内直连用国内镜像测下载/延迟；
    /// 国外出口用 Cloudflare（经节点出口就近接入）。国内暂无公开上传测速源，上传仍走 Cloudflare 并标注。
    static func run(domestic: Bool, country: String, isp: String, region: String, progress: @escaping (String) -> Void, live: @escaping (String, Double) -> Void = { _, _ in }) async throws -> SpeedResult {
        var sourceLines: [String] = []
        let latency: Double
        let jitter: Double
        var download: Double = 0
        var exitUpload: Double? = nil
        if domestic {
            // 国内直连：按运营商匹配 Speedtest 国内节点，后台测 3 个，不跳转
            let carrier = carrierName(isp)
            progress("匹配\(region) \(carrier)本省节点…")
            var nodes = await carrierNodes(carrier: carrier, region: region)
            if nodes.isEmpty {
                nodes = [
                    ("清华镜像（北京）", domesticDownURL),
                    ("南大镜像（南京）", "https://mirrors.nju.edu.cn/debian-cd/current/amd64/iso-cd/debian-13.8.0-amd64-netinst.iso"),
                    ("北外镜像（北京）", "https://mirrors.bfsu.edu.cn/debian-cd/current/amd64/iso-cd/debian-13.8.0-amd64-netinst.iso")
                ]
            }
            var speeds: [Double] = []
            var latencies: [Double] = []
            for (name, url) in nodes where speeds.count < 3 {
                progress("测速中：\(name)…")
                do {
                    let (lat, mbps): (Double, Double)
                    if url.contains("10000gd.tech") {
                        (lat, mbps) = try await measureGDTelecom(url)
                    } else if url.hasSuffix("/download") {
                        (lat, mbps) = try await measureCNNode(url)
                    } else if url.contains("/speedtest/") {
                        (lat, mbps) = try await measureOoklaNode(url)
                    } else {
                        (lat, mbps) = try await measureSource(url) { liveMbps in
                            progress(String(format: "测速中：%@ %.1f Mbps", name, liveMbps))
                            live("download", liveMbps)
                        }
                    }
                    speeds.append(mbps)
                    latencies.append(lat)
                    live("download", speeds.max() ?? mbps)
                    live("latency", latencies.min() ?? lat)
                    sourceLines.append(String(format: "%@：下载 %.1f Mbps · 延迟 %.0f ms", name, mbps, lat))
                } catch {
                    sourceLines.append("\(name)：测速失败（节点无响应，已自动换下一个）")
                }
            }
            download = speeds.max() ?? 0
            latency = latencies.min() ?? 0
            jitter = latencies.count > 1 ? (latencies.max()! - latencies.min()!) : 0
        } else {
            progress("出口测速（" + country + " 出口就近）· 测延迟…")
            (latency, jitter) = try await measureLatency(domestic: false)
            live("latency", latency)
            live("jitter", jitter)

            // 三个出口测速平台依次测下载和上传，结果逐行写入 sourceLines 对比显示
            func measurePlatform(_ name: String,
                                 download measureDown: @escaping (@escaping (Double) -> Void) async throws -> Double,
                                 upload measureUp: @escaping (@escaping (Double) -> Void) async throws -> Double) async -> ((Double, Double)?, String) {
                progress("出口测速平台：" + name + " · 测下载…")
                do {
                    let down = try await measureDown { liveMbps in
                        live("download", liveMbps)
                        progress(String(format: "出口测速平台：%@ · 下载 %.1f Mbps", name, liveMbps))
                    }
                    progress("出口测速平台：" + name + " · 测上传…")
                    let up = try await measureUp { liveMbps in
                        live("upload", liveMbps)
                        progress(String(format: "出口测速平台：%@ · 上传 %.1f Mbps", name, liveMbps))
                    }
                    let line = String(format: "%@：下载 %.1f Mbps · 上传 %.1f Mbps", name, down, up)
                    return ((down, up), line)
                } catch {
                    return (nil, name + "：测速失败")
                }
            }

            let fastRun = await measurePlatform("Fast.com", download: measureFastDownload, upload: measureFastUpload)
            sourceLines.append(fastRun.1)
            let cloudflareRun = await measurePlatform("Cloudflare", download: measureDownload, upload: measureUpload)
            sourceLines.append(cloudflareRun.1)
            let ooklaRun = await measurePlatform("Ookla", download: measureOoklaDownload, upload: measureOoklaUpload)
            sourceLines.append(ooklaRun.1)
            _ = ooklaRun.0
            // 主结果用 Fast.com，Fast 失败用 Cloudflare
            let main = fastRun.0 ?? cloudflareRun.0 ?? (0, 0)
            download = main.0
            exitUpload = main.1
            live("download", download)
            live("upload", main.1)
        }

        let upload: Double
        if domestic {
            progress("测上传（Cloudflare）…")
            upload = (try? await measureUpload { liveMbps in
                live("upload", liveMbps)
                progress(String(format: "上传 %.1f Mbps", liveMbps))
            }) ?? 0
        } else {
            upload = exitUpload ?? 0
        }

        return SpeedResult(
            downloadMbps: download,
            uploadMbps: upload,
            latencyMs: latency,
            jitterMs: jitter,
            serverLabel: domestic
                ? "国内直连 · \(region) \(carrierName(isp))本省优先节点，上传：Cloudflare"
                : "国外出口（\(country)）· Fast.com / Cloudflare / Ookla 对比",
            sourceLines: sourceLines,
            testedAt: Date()
        )
    }

    /// 第二方案：测速网节点不可用时，用国内镜像测下载/延迟，上传走 Cloudflare 平台。
    static func mirrorFallback(live: @escaping (String, Double) -> Void) async -> (name: String, download: Double, latency: Double, upload: Double)? {
        let mirrors: [(String, String)] = [
            ("南科大镜像（深圳）", "https://mirrors.sustech.edu.cn/debian-cd/current/amd64/iso-cd/debian-13.8.0-amd64-netinst.iso"),
            ("清华镜像（北京）", domesticDownURL),
            ("南大镜像（南京）", "https://mirrors.nju.edu.cn/debian-cd/current/amd64/iso-cd/debian-13.8.0-amd64-netinst.iso"),
            ("北外镜像（北京）", "https://mirrors.bfsu.edu.cn/debian-cd/current/amd64/iso-cd/debian-13.8.0-amd64-netinst.iso")
        ]
        for (name, url) in mirrors {
            do {
                let (lat, mbps) = try await measureSource(url) { liveMbps in
                    live(name, liveMbps)
                }
                if mbps > 0 {
                    let upload = (try? await measureUpload { liveMbps in
                        live("Cloudflare 上传", liveMbps)
                    }) ?? 0
                    return (name, mbps, lat, upload)
                }
            } catch {
                continue
            }
        }
        return nil
    }

    private static func getRange(_ urlString: String, start: Int, length: Int) async throws -> Data {
        guard let url = URL(string: urlString) else { throw ServiceError.badURL }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("bytes=\(start)-\(start + length - 1)", forHTTPHeaderField: "Range")
        let (data, response) = try await Network.session.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 && http.statusCode != 206 {
            throw ServiceError.badResponse("国内测速源返回 HTTP \(http.statusCode)")
        }
        return data
    }

    static func carrierName(_ isp: String) -> String {
        let lower = isp.lowercased()
        if lower.contains("telecom") || isp.contains("电信") { return "电信" }
        if lower.contains("mobile") || lower.contains("cmcc") || isp.contains("移动") { return "移动" }
        if lower.contains("unicom") || isp.contains("联通") { return "联通" }
        return "国内"
    }

    /// 本省同运营商优先：内置运营商节点表（Ookla 国内节点已大量下架，剩余节点按省匹配），
    /// 广东电信另有省内专属测速服务器。匹配不到本省时用同运营商最近节点，再不够用镜像兜底。
    static func carrierNodes(carrier: String, region: String) async -> [(String, String)] {
        // (运营商, 省份关键词, 节点名, 地址)
        let table: [(String, [String], String, String, Double, Double)] = [
            ("电信", ["Guangdong", "广东", "Guangzhou", "广州", "Shenzhen", "深圳"],
             "广东电信 · 广州（省内专属）", "https://gz.10000gd.tech:12348", 23.1, 113.3),
            ("电信", ["Jiangsu", "江苏", "Suzhou", "苏州"],
             "电信 · 苏州", "https://4gsuzhou1.speedtest.jsinfo.net.prod.hosts.ooklaserver.net:8080/speedtest/", 31.3, 120.6),
            ("电信", ["Jiangsu", "江苏", "Zhenjiang", "镇江"],
             "电信 · 镇江", "https://5gzhenjiang.speedtest.jsinfo.net.prod.hosts.ooklaserver.net:8080/speedtest/", 32.2, 119.4),
            ("电信", ["Zhejiang", "浙江", "Ningbo", "宁波"],
             "电信 · 宁波", "https://cesu-nb.zjtelecom.com.cn.prod.hosts.ooklaserver.net:8080/speedtest/", 29.9, 121.6),
            ("联通", ["Shanghai", "上海"],
             "联通 · 上海", "https://mobile.shunicomtest.com.prod.hosts.ooklaserver.net:8080/speedtest/", 31.2, 121.5),
            ("联通", ["Beijing", "北京"],
             "联通 · 北京", "https://beijing.unicomtest.com:8080/speedtest/", 39.9, 116.4)
        ]
        // 用户省份坐标（省会近似），本省无节点时按距离选最近的同运营商节点
        let provinceCoords: [(String, Double, Double)] = [
            ("Guangdong", 23.1, 113.3), ("广东", 23.1, 113.3),
            ("Jiangsu", 32.0, 118.8), ("江苏", 32.0, 118.8),
            ("Zhejiang", 30.3, 120.2), ("浙江", 30.3, 120.2),
            ("Shanghai", 31.2, 121.5), ("上海", 31.2, 121.5),
            ("Beijing", 39.9, 116.4), ("北京", 39.9, 116.4),
            ("Fujian", 26.1, 119.3), ("福建", 26.1, 119.3),
            ("Hunan", 28.2, 112.9), ("湖南", 28.2, 112.9),
            ("Hubei", 30.6, 114.3), ("湖北", 30.6, 114.3),
            ("Sichuan", 30.7, 104.1), ("四川", 30.7, 104.1),
            ("Shandong", 36.7, 117.0), ("山东", 36.7, 117.0),
            ("Henan", 34.8, 113.7), ("河南", 34.8, 113.7),
            ("Hebei", 38.0, 114.5), ("河北", 38.0, 114.5),
            ("Anhui", 31.9, 117.3), ("安徽", 31.9, 117.3),
            ("Jiangxi", 28.7, 115.9), ("江西", 28.7, 115.9),
            ("Guangxi", 22.8, 108.3), ("广西", 22.8, 108.3),
            ("Yunnan", 25.0, 102.7), ("云南", 25.0, 102.7),
            ("Shaanxi", 34.3, 108.9), ("陕西", 34.3, 108.9),
            ("Liaoning", 41.8, 123.4), ("辽宁", 41.8, 123.4),
            ("Tianjin", 39.1, 117.2), ("天津", 39.1, 117.2),
            ("Chongqing", 29.6, 106.5), ("重庆", 29.6, 106.5)
        ]
        let userCoord = provinceCoords.first { region.contains($0.0) }
        func distance(_ entry: (String, [String], String, String, Double, Double)) -> Double {
            guard let user = userCoord else { return 0 }
            let dLat = entry.4 - user.1
            let dLon = entry.5 - user.2
            return dLat * dLat + dLon * dLon
        }
        let sameCarrier = table.filter { $0.0 == carrier }
        let inProvince = sameCarrier.filter { entry in
            entry.1.contains { region.contains($0) }
        }
        let others = sameCarrier
            .filter { entry in !entry.1.contains { region.contains($0) } }
            .sorted { distance($0) < distance($1) }
        var results = (inProvince + others).map { ($0.2, $0.3) }
        // 不足 3 个用国内镜像补齐（华为云镜像实测易超时，改用南大镜像）
        let mirrors: [(String, String)] = [
            ("南科大镜像（深圳）", "https://mirrors.sustech.edu.cn/debian-cd/current/amd64/iso-cd/debian-13.8.0-amd64-netinst.iso"),
            ("清华镜像（北京）", domesticDownURL),
            ("南大镜像（南京）", "https://mirrors.nju.edu.cn/debian-cd/current/amd64/iso-cd/debian-13.8.0-amd64-netinst.iso"),
            ("北外镜像（北京）", "https://mirrors.bfsu.edu.cn/debian-cd/current/amd64/iso-cd/debian-13.8.0-amd64-netinst.iso")
        ]
        results.append(contentsOf: mirrors)
        return results
    }


    /// 拉取测速网节点表，挑同运营商节点：本省优先，其余按距离从近到远。
    static func speedtestCNNodes(carrier: String, region: String) async -> [(String, String)] {
        let urls = [
            "https://cdn.jsdelivr.net/gh/spiritLHLS/speedtest.cn-CN-ID@main/CN.csv",
            "https://raw.githubusercontent.com/spiritLHLS/speedtest.cn-CN-ID/main/CN.csv"
        ]
        var csv: String?
        for url in urls {
            if let data = try? await Network.get(url),
               let text = String(data: data, encoding: .utf8), text.contains("downloadUrl") {
                csv = text
                break
            }
        }
        guard let csv else { return [] }
        // 用户省份坐标（省会近似）
        let provinceCoords: [(String, Double, Double)] = [
            ("Guangdong", 23.1, 113.3), ("广东", 23.1, 113.3),
            ("Jiangsu", 32.0, 118.8), ("江苏", 32.0, 118.8),
            ("Zhejiang", 30.3, 120.2), ("浙江", 30.3, 120.2),
            ("Shanghai", 31.2, 121.5), ("上海", 31.2, 121.5),
            ("Beijing", 39.9, 116.4), ("北京", 39.9, 116.4),
            ("Fujian", 26.1, 119.3), ("福建", 26.1, 119.3),
            ("Hunan", 28.2, 112.9), ("湖南", 28.2, 112.9),
            ("Hubei", 30.6, 114.3), ("湖北", 30.6, 114.3),
            ("Sichuan", 30.7, 104.1), ("四川", 30.7, 104.1),
            ("Shandong", 36.7, 117.0), ("山东", 36.7, 117.0),
            ("Henan", 34.8, 113.7), ("河南", 34.8, 113.7),
            ("Hebei", 38.0, 114.5), ("河北", 38.0, 114.5),
            ("Anhui", 31.9, 117.3), ("安徽", 31.9, 117.3),
            ("Jiangxi", 28.7, 115.9), ("江西", 28.7, 115.9),
            ("Guangxi", 22.8, 108.3), ("广西", 22.8, 108.3),
            ("Yunnan", 25.0, 102.7), ("云南", 25.0, 102.7),
            ("Shaanxi", 34.3, 108.9), ("陕西", 34.3, 108.9),
            ("Liaoning", 41.8, 123.4), ("辽宁", 41.8, 123.4),
            ("Tianjin", 39.1, 117.2), ("天津", 39.1, 117.2),
            ("Chongqing", 29.6, 106.5), ("重庆", 29.6, 106.5)
        ]
        let userCoord = provinceCoords.first { region.contains($0.0) }
        let userProvince = provinceCoords.first { region.contains($0.0) }?.0 ?? ""
        struct Node { let name: String; let url: String; let inProvince: Bool; let dist: Double }
        var nodes: [Node] = []
        for line in csv.split(separator: "\n").dropFirst() {
            let cols = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard cols.count >= 21, cols[10] == carrier else { continue }
            let province = cols[7], city = cols[8]
            let lon = Double(cols[11]) ?? 0, lat = Double(cols[12]) ?? 0
            let download = cols[20]
            guard download.hasPrefix("http") else { continue }
            var dist = 0.0
            if let user = userCoord {
                let dLat = lat - user.1, dLon = lon - user.2
                dist = dLat * dLat + dLon * dLon
            }
            let inProvince = !userProvince.isEmpty && (province == userProvince || region.contains(province))
            nodes.append(Node(name: "\(carrier) · \(province)\(city)（测速网节点）",
                              url: download, inProvince: inProvince, dist: dist))
        }
        let sorted = nodes.sorted {
            if $0.inProvince != $1.inProvince { return $0.inProvince }
            return $0.dist < $1.dist
        }
        // 去掉同城重复节点
        var seen = Set<String>()
        var results: [(String, String)] = []
        for node in sorted where !seen.contains(node.name) {
            seen.insert(node.name)
            results.append((node.name, node.url))
            if results.count >= 6 { break }
        }
        return results
    }

    /// 测速网节点：/hello 测延迟，/download 4 连接并行测下载。
    static func measureCNNode(_ downloadURL: String) async throws -> (Double, Double) {
        let pingURL = downloadURL.replacingOccurrences(of: "/download", with: "/hello")
        _ = try? await Network.get(pingURL)
        let latStart = Date()
        _ = try await Network.get(pingURL)
        let latency = Date().timeIntervalSince(latStart) * 1000
        let start = Date()
        let totalBytes = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    let data = try await Network.get(downloadURL)
                    return data.count
                }
            }
            var sum = 0
            for try await count in group { sum += count }
            return sum
        }
        let elapsed = Date().timeIntervalSince(start)
        guard elapsed > 0, totalBytes > 0 else { return (latency, 0) }
        return (latency, Double(totalBytes) * 8 / elapsed / 1_000_000)
    }

    /// 广东电信省内测速服务器：/shmfile/<MiB> 并行下载。
    static func measureGDTelecom(_ base: String) async throws -> (Double, Double) {
        // HTTPS 连不上时退回 HTTP 端口（12347）
        var base = base
        if (try? await Network.get(base + "/shmfile/1")) == nil {
            base = "http://gz.10000gd.tech:12347"
            _ = try await Network.get(base + "/shmfile/1")
        }
        let latStart = Date()
        _ = try await Network.get(base + "/shmfile/1")
        let latency = Date().timeIntervalSince(latStart) * 1000
        let start = Date()
        let totalBytes = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    let data = try await Network.get(base + "/shmfile/25")
                    return data.count
                }
            }
            var sum = 0
            for try await count in group { sum += count }
            return sum
        }
        let elapsed = Date().timeIntervalSince(start)
        guard elapsed > 0 else { return (latency, 0) }
        return (latency, Double(totalBytes) * 8 / elapsed / 1_000_000)
    }

    /// Ookla 节点测速：latency.txt 测延迟，4 连接并行下 random 文件测下载。
    static func measureOoklaNode(_ base: String) async throws -> (Double, Double) {
        _ = try? await Network.get(base + "latency.txt")
        let latStart = Date()
        _ = try await Network.get(base + "latency.txt")
        let latency = Date().timeIntervalSince(latStart) * 1000
        let start = Date()
        let totalBytes = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    let data = try await Network.get(base + "random3000x3000.jpg")
                    return data.count
                }
            }
            var sum = 0
            for try await count in group { sum += count }
            return sum
        }
        let elapsed = Date().timeIntervalSince(start)
        guard elapsed > 0 else { return (latency, 0) }
        return (latency, Double(totalBytes) * 8 / elapsed / 1_000_000)
    }


    /// 实时速度计数：汇总各连接已下载字节，每 0.3 秒回调一次当前 Mbps。
    final class LiveCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var total = 0
        private var lastReport = Date.distantPast
        private let start: Date
        private let live: (Double) -> Void
        init(start: Date, live: @escaping (Double) -> Void) {
            self.start = start
            self.live = live
        }
        func add(_ bytes: Int) {
            lock.lock()
            total += bytes
            let now = Date()
            let shouldReport = now.timeIntervalSince(lastReport) >= 0.3
            if shouldReport { lastReport = now }
            let snapshot = total
            lock.unlock()
            if shouldReport {
                let elapsed = now.timeIntervalSince(start)
                if elapsed > 0 {
                    live(Double(snapshot) * 8 / elapsed / 1_000_000)
                }
            }
        }
    }

    /// 流式下载一段数据，边下边回调字节数，返回总字节。
    private static func streamRange(_ urlString: String, start: Int, length: Int,
                                    onBytes: @escaping (Int) -> Void) async throws -> Int {
        guard let url = URL(string: urlString) else { throw ServiceError.badURL }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        request.setValue("bytes=\(start)-\(start + length - 1)", forHTTPHeaderField: "Range")
        return try await withCheckedThrowingContinuation { continuation in
            let downloader = StreamDownloader(onBytes: onBytes, continuation: continuation)
            let session = URLSession(configuration: .ephemeral, delegate: downloader, delegateQueue: nil)
            downloader.session = session
            session.dataTask(with: request).resume()
        }
    }

    /// 流式下载（无 Range），边下边回调字节数。
    private static func streamDownload(_ urlString: String,
                                       onBytes: @escaping (Int) -> Void) async throws -> Int {
        guard let url = URL(string: urlString) else { throw ServiceError.badURL }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        return try await withCheckedThrowingContinuation { continuation in
            let downloader = StreamDownloader(onBytes: onBytes, continuation: continuation)
            let session = URLSession(configuration: .ephemeral, delegate: downloader, delegateQueue: nil)
            downloader.session = session
            session.dataTask(with: request).resume()
        }
    }

    final class StreamDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let onBytes: (Int) -> Void
        private var continuation: CheckedContinuation<Int, Error>?
        private var total = 0
        var session: URLSession?
        init(onBytes: @escaping (Int) -> Void, continuation: CheckedContinuation<Int, Error>) {
            self.onBytes = onBytes
            self.continuation = continuation
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            if let http = response as? HTTPURLResponse, http.statusCode != 200 && http.statusCode != 206 {
                completionHandler(.cancel)
                finish(.failure(ServiceError.badResponse("国内测速源返回 HTTP \(http.statusCode)")))
            } else {
                completionHandler(.allow)
            }
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            total += data.count
            onBytes(data.count)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                finish(.failure(error))
            } else {
                finish(.success(total))
            }
        }
        private func finish(_ result: Result<Int, Error>) {
            session?.finishTasksAndInvalidate()
            continuation?.resume(with: result)
            continuation = nil
        }
    }

    private static func measureSource(_ url: String, live: @escaping (Double) -> Void = { _ in }) async throws -> (Double, Double) {
        _ = try? await getRange(url, start: 0, length: 1)  // 预热，丢弃首次握手耗时
        let latStart = Date()
        _ = try await getRange(url, start: 0, length: 1)
        let latency = Date().timeIntervalSince(latStart) * 1000
        let mbps = try await measureParallelDownload(url, live: live)
        return (latency, mbps)
    }

    private static func measureParallelDownload(_ url: String, live: @escaping (Double) -> Void = { _ in }) async throws -> Double {
        // 4 条连接并行下载（单连接测不满宽带，专业测速站都是多连接）
        let connections = 4
        let chunk = 10_000_000
        let start = Date()
        let counter = LiveCounter(start: start, live: live)
        let totalBytes = try await withThrowingTaskGroup(of: Int.self) { group in
            for i in 0..<connections {
                group.addTask {
                    try await streamRange(url, start: i * chunk, length: chunk) { bytes in
                        counter.add(bytes)
                    }
                }
            }
            var sum = 0
            for try await count in group { sum += count }
            return sum
        }
        let elapsed = Date().timeIntervalSince(start)
        guard elapsed > 0 else { return 0 }
        return Double(totalBytes) * 8 / elapsed / 1_000_000
    }

    private static func measureLatency(domestic: Bool) async throws -> (Double, Double) {
        var samples: [Double] = []
        for _ in 0..<5 {
            let start = Date()
            if domestic {
                _ = try await getRange(domesticDownURL, start: 0, length: 1)
            } else {
                _ = try await Network.get(downURL + "0")
            }
            samples.append(Date().timeIntervalSince(start) * 1000)
        }
        let sorted = samples.sorted()
        let median = sorted[sorted.count / 2]
        var diffs: [Double] = []
        for i in 1..<samples.count {
            diffs.append(abs(samples[i] - samples[i - 1]))
        }
        let jitter = diffs.isEmpty ? 0 : diffs.reduce(0, +) / Double(diffs.count)
        return (median, jitter)
    }

        /// Fast.com 就近节点 URL：解析首页脚本取令牌，再向 api.fast.com 取节点；失败由调用方回退 Cloudflare。
    private static func fastTargetURL() async throws -> String {
        let html = String(data: try await Network.get("https://fast.com"), encoding: .utf8) ?? ""
        guard let jsRange = html.range(of: "app-[a-z0-9]+\\.js", options: .regularExpression) else {
            throw ServiceError.badResponse("Fast.com 页面解析失败")
        }
        let js = String(data: try await Network.get("https://fast.com/" + String(html[jsRange])), encoding: .utf8) ?? ""
        guard let tokenRange = js.range(of: "token:\\s*\"[A-Za-z0-9]+\"", options: .regularExpression) else {
            throw ServiceError.badResponse("Fast.com 令牌解析失败")
        }
        let token = js[tokenRange].filter { $0.isLetter || $0.isNumber }.dropFirst(5)
        struct FastResponse: Decodable {
            struct Target: Decodable { let url: String }
            let targets: [Target]
        }
        let api = "https://api.fast.com/netflix/speedtest/v2?https=true&token=\(token)&urlCount=5"
        let decoded = try JSONDecoder().decode(FastResponse.self, from: try await Network.get(api))
        guard let target = decoded.targets.first else {
            throw ServiceError.badResponse("Fast.com 无可用节点")
        }
        return target.url
    }

    /// Fast.com 出口下载测速：取就近节点后多连接下载；失败由调用方回退 Cloudflare。
    private static func measureFastDownload(live: @escaping (Double) -> Void = { _ in }) async throws -> Double {
        let (_, mbps) = try await measureSource(try await fastTargetURL(), live: live)
        guard mbps > 0 else { throw ServiceError.badResponse("Fast.com 下载为 0") }
        return mbps
    }

    /// Fast.com 出口上传测速：向就近节点 POST 1MB 小块连续上传约 8 秒；失败由调用方回退 Cloudflare。
    private static func measureFastUpload(live: @escaping (Double) -> Void = { _ in }) async throws -> Double {
        guard let url = URL(string: try await fastTargetURL()) else { throw ServiceError.badURL }
        let chunk = 1_000_000
        let start = Date()
        var totalBytes = 0
        while Date().timeIntervalSince(start) < 8 {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let body = Data(repeating: 0, count: chunk)
            var lastError: Error?
            var uploaded = false
            for _ in 0..<3 {
                do {
                    let (_, response) = try await Network.session.upload(for: request, from: body)
                    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                        throw ServiceError.badResponse("Fast.com 上传返回 HTTP \(http.statusCode)")
                    }
                    uploaded = true
                    break
                } catch {
                    lastError = error
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
            if !uploaded, let lastError = lastError { throw lastError }
            totalBytes += chunk
            let elapsed = Date().timeIntervalSince(start)
            if elapsed > 0 { live(Double(totalBytes) * 8 / elapsed / 1_000_000) }
            if totalBytes >= 8_000_000 { break }
        }
        let elapsed = Date().timeIntervalSince(start)
        guard elapsed > 0 else { throw ServiceError.badResponse("Fast.com 上传为 0") }
        let mbps = Double(totalBytes) * 8 / elapsed / 1_000_000
        guard mbps > 0 else { throw ServiceError.badResponse("Fast.com 上传为 0") }
        live(mbps)
        return mbps
    }

    /// Ookla Speedtest 就近节点上传地址：向官方节点接口取第一个节点，形如 http://host:8080/speedtest/upload.php。
    private static func ooklaUploadURL() async throws -> String {
        guard let url = URL(string: "https://www.speedtest.net/api/js/servers?engine=js&limit=5") else { throw ServiceError.badURL }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await Network.session.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw ServiceError.badResponse("Ookla 节点接口返回 HTTP " + String(http.statusCode))
        }
        struct OoklaServer: Decodable { let url: String }
        let servers = try JSONDecoder().decode([OoklaServer].self, from: data)
        guard let first = servers.first, first.url.contains("upload.php") else {
            throw ServiceError.badResponse("Ookla 无可用节点")
        }
        return first.url
    }

    /// Ookla 出口下载测速：下载地址由 upload.php 换成 random4000x4000.jpg，多连接下载。
    private static func measureOoklaDownload(live: @escaping (Double) -> Void = { _ in }) async throws -> Double {
        let uploadURL = try await ooklaUploadURL()
        let downloadURL = uploadURL.replacingOccurrences(of: "upload.php", with: "random4000x4000.jpg")
        let (_, mbps) = try await measureSource(downloadURL, live: live)
        guard mbps > 0 else { throw ServiceError.badResponse("Ookla 下载为 0") }
        return mbps
    }

    /// Ookla 出口上传测速：向 upload.php POST 1MB 小块连续上传约 8 秒，逻辑同 Cloudflare 上传。
    private static func measureOoklaUpload(live: @escaping (Double) -> Void = { _ in }) async throws -> Double {
        guard let url = URL(string: try await ooklaUploadURL()) else { throw ServiceError.badURL }
        let chunk = 1_000_000
        let start = Date()
        var totalBytes = 0
        while Date().timeIntervalSince(start) < 8 {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let body = Data(repeating: 0, count: chunk)
            var lastError: Error?
            var uploaded = false
            for _ in 0..<3 {
                do {
                    let (_, response) = try await Network.session.upload(for: request, from: body)
                    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                        throw ServiceError.badResponse("Ookla 上传返回 HTTP " + String(http.statusCode))
                    }
                    uploaded = true
                    break
                } catch {
                    lastError = error
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
            if !uploaded, let lastError = lastError { throw lastError }
            totalBytes += chunk
            let elapsed = Date().timeIntervalSince(start)
            if elapsed > 0 { live(Double(totalBytes) * 8 / elapsed / 1_000_000) }
            if totalBytes >= 8_000_000 { break }
        }
        let elapsed = Date().timeIntervalSince(start)
        guard elapsed > 0, totalBytes > 0 else { throw ServiceError.badResponse("Ookla 上传为 0") }
        let mbps = Double(totalBytes) * 8 / elapsed / 1_000_000
        guard mbps > 0 else { throw ServiceError.badResponse("Ookla 上传为 0") }
        live(mbps)
        return mbps
    }

    private static func measureDownload(live: @escaping (Double) -> Void = { _ in }) async throws -> Double {
        // 1MB 小块连续下载，每块完成实时回调速度；单块失败重试 3 次
        let chunk = 1_000_000
        let start = Date()
        var totalBytes = 0
        while Date().timeIntervalSince(start) < 10 && totalBytes < 20_000_000 {
            var data: Data?
            var lastError: Error?
            for _ in 0..<3 {
                do {
                    data = try await Network.get(downURL + String(chunk))
                    break
                } catch {
                    lastError = error
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
            guard let data = data else {
                if totalBytes > 0 { break }
                throw lastError ?? ServiceError.badResponse("下载测速失败")
            }
            totalBytes += data.count
            let elapsed = Date().timeIntervalSince(start)
            if elapsed > 0 { live(Double(totalBytes) * 8 / elapsed / 1_000_000) }
        }
        let elapsed = Date().timeIntervalSince(start)
        guard elapsed > 0, totalBytes > 0 else { return 0 }
        let mbps = Double(totalBytes) * 8 / elapsed / 1_000_000
        live(mbps)
        return mbps
    }

    private static func measureUpload(live: @escaping (Double) -> Void = { _ in }) async throws -> Double {
        guard let url = URL(string: upURL) else { throw ServiceError.badURL }
        // 小块连续上传，每块完成就实时回调速度
        let chunk = 1_000_000
        let start = Date()
        var totalBytes = 0
        while Date().timeIntervalSince(start) < 8 {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let body = Data(repeating: 0, count: chunk)
            var lastError: Error?
            var uploaded = false
            for _ in 0..<3 {
                do {
                    let (_, response) = try await Network.session.upload(for: request, from: body)
                    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                        throw ServiceError.badResponse("上传测速返回 HTTP \(http.statusCode)")
                    }
                    uploaded = true
                    break
                } catch {
                    lastError = error
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
            if !uploaded, let lastError = lastError { throw lastError }
            totalBytes += chunk
            let elapsed = Date().timeIntervalSince(start)
            if elapsed > 0 { live(Double(totalBytes) * 8 / elapsed / 1_000_000) }
            if totalBytes >= 8_000_000 { break }
        }
        let elapsed = Date().timeIntervalSince(start)
        guard elapsed > 0 else { return 0 }
        let mbps = Double(totalBytes) * 8 / elapsed / 1_000_000
        live(mbps)
        return mbps
    }
}

enum HistoryStore {
    private static let key = "historyItems"

    static func load() -> [HistoryItem] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let items = try? JSONDecoder().decode([HistoryItem].self, from: data) else {
            return []
        }
        return items
    }

    static func save(_ items: [HistoryItem]) {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

enum LocalIPService {
    /// 手机本地 IP：Wi-Fi（en0）和蜂窝数据（pdp_ip0）的局域网地址，如 192.168.x.x。
    static func addresses() -> [String] {
        var results: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return results }
        defer { freeifaddrs(ifaddr) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            let interface = current.pointee
            let name = String(cString: interface.ifa_name)
            if name == "en0" || name == "pdp_ip0" {
                let family = interface.ifa_addr.pointee.sa_family
                if family == UInt8(AF_INET) || family == UInt8(AF_INET6) {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(interface.ifa_addr, socklen_t(interface.ifa_addr.pointee.sa_len),
                                   &hostname, socklen_t(hostname.count),
                                   nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(cString: hostname)
                        let label = name == "en0" ? "Wi-Fi" : "蜂窝数据"
                        results.append("\(label)：\(ip)")
                    }
                }
            }
            pointer = interface.ifa_next
        }
        return results
    }
}
