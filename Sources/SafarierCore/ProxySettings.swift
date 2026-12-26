import Foundation

public enum ProxyKind: String, Codable, Sendable, CaseIterable {
    case socks5
    case httpConnect
}

public extension String {
    /// `[2001:db8::1]` → `2001:db8::1`。
    var withoutIPv6Brackets: String {
        hasPrefix("[") && hasSuffix("]") ? String(dropFirst().dropLast()) : self
    }
}

/// 独立代理密码通过 `credentialKey` 从钥匙串读取。
public struct ProxySettings: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var kind: ProxyKind
    public var host: String
    public var port: Int
    public var username: String?
    // 旧版带前置的代理必须重新配置，禁止直接使用最后一跳。
    private struct LegacyRoute: Codable, Equatable, Sendable {}
    private var upstream: LegacyRoute?
    public var needsReconfiguration: Bool { upstream != nil }

    public init(
        id: UUID = UUID(),
        name: String,
        kind: ProxyKind,
        host: String,
        port: Int,
        username: String? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.host = host
        self.port = port
        self.username = username
    }

    /// 密码在 `CredentialStore` 中的 key。
    public var credentialKey: String {
        "proxy." + id.uuidString
    }

    public func validate() throws {
        if host.isEmpty {
            throw ProxyValidationError.emptyHost
        }
        if host.contains(where: { $0.isWhitespace }) || host.contains("://") || host.contains("/") {
            throw ProxyValidationError.invalidHost(host)
        }
        guard (1...65535).contains(port) else {
            throw ProxyValidationError.invalidPort(port)
        }
    }
}

public enum ProxyValidationError: Error, Equatable {
    case emptyHost
    case invalidHost(String)
    case invalidPort(Int)
}
