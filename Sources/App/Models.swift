import Foundation

/// ipwho.is 返回结构（已用 curl 实测字段）：
/// { "ip": "8.8.8.8", "success": true, "type": "IPv4",
///   "country": "United States", "country_code": "US", "region": "California",
///   "city": "San Jose",
///   "connection": { "asn": 15169, "org": "Google LLC", "isp": "Google LLC",
///                   "domain": "google.com", "type": "hosting" } }
/// connection.type 实测值：isp（住宅宽带，如 SoftBank）/ hosting（机房，如 Google、Cloudflare）。
struct IPWhoResponse: Decodable {
    let ip: String
    let success: Bool
    let country: String?
    let countryCode: String?
    let region: String?
    let city: String?
    let connection: Connection?

    enum CodingKeys: String, CodingKey {
        case ip, success, country, region, city, connection
        case countryCode = "country_code"
    }

    struct Connection: Decodable {
        let asn: Int?
        let org: String?
        let isp: String?
        let domain: String?
        let type: String?
    }
}

struct ScoreItem: Identifiable {
    let id = UUID()
    let label: String
    let delta: Int
}

struct IPCheckResult: Identifiable {
    let id = UUID()
    let ip: String
    let classification: String      // 住宅宽带 / 机房 / 移动网络 / 未知
    let purity: Int                 // 0-100，透明估算
    let scoreItems: [ScoreItem]
    let country: String
    let city: String
    let isp: String
    let asn: String
    let isHosting: String           // 是 / 否 / 未知
    let isProxy: String
    let isMobile: String
    let checkedAt: Date
}

struct SpeedResult {
    let downloadMbps: Double
    let uploadMbps: Double
    let latencyMs: Double
    let jitterMs: Double
    let serverLabel: String
    let sourceLines: [String]
    let testedAt: Date
}

struct HistoryItem: Identifiable, Codable {
    var id = UUID()
    let date: Date
    let title: String
    let detail: String
}
