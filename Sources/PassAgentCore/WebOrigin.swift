import Foundation

/// Scheme, host and port, compared exactly. A similar name or a parent domain is a different site.
public struct WebOrigin: Hashable, Codable, CustomStringConvertible {
    public let scheme: String
    public let host: String
    public let port: Int

    /// 1Password stores some websites without a scheme. Those are treated as https.
    public init(_ text: String, assumingHTTPS: Bool = false) throws {
        let source = assumingHTTPS && !text.contains("://") ? "https://" + text : text
        guard let parts = URLComponents(string: source), let scheme = parts.scheme?.lowercased(),
              var host = parts.host?.lowercased(), !host.isEmpty, parts.user == nil, parts.password == nil else {
            throw Failure(.usage, "网址要写完整，例如 https://shop.example.com。")
        }
        guard host.unicodeScalars.allSatisfy(\.isASCII), parts.encodedHost?.contains("%") != true else {
            throw Failure(.usage, "网址里的非英文域名请写成 xn-- 开头的形式，避免认错相似字符。")
        }
        if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
        let loopback = ["localhost", "127.0.0.1", "[::1]"].contains(host)
        guard scheme == "https" || (scheme == "http" && (loopback || Self.isPrivateIPv4(host))) else {
            throw Failure(.usage, "请使用 https 网址。http 仅支持本机回环地址或 RFC 1918 私有 IPv4 地址。")
        }
        self.scheme = scheme
        self.host = host
        port = parts.port ?? (scheme == "https" ? 443 : 80)
    }

    private static func isPrivateIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { UInt8($0) }
        guard parts.count == 4, octets.count == 4,
              octets.map({ String($0) }).joined(separator: ".") == host else {
            return false
        }
        switch (octets[0], octets[1]) {
        case (10, _), (172, 16...31), (192, 168): return true
        default: return false
        }
    }

    /// Same text as `location.origin` in a page.
    public var description: String {
        let standard = scheme == "https" ? 443 : 80
        return "\(scheme)://\(host)" + (port == standard ? "" : ":\(port)")
    }
}
