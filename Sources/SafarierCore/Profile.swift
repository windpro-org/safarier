import Foundation

/// Profile 的数据模式。
/// - persistent：绑定 `WKWebsiteDataStore(forIdentifier: profile.id)`，数据落盘且跨启动保留。
/// - ephemeral：`WKWebsiteDataStore.nonPersistent()`，仅存活于 Runner 窗口生命周期内。
public enum ProfileMode: String, Codable, Sendable, CaseIterable {
    case persistent
    case ephemeral
}

public struct Profile: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var mode: ProfileMode
    public var proxyID: UUID?
    public let createdAt: Date
    /// BCP-47 语言标签，如 ["en-US", "en"]；空数组按有效时区匹配，没有地区时区时跟随系统。
    public var languages: [String]
    /// IANA 时区标识，如 "America/Los_Angeles"；nil 表示跟随系统。
    public var timeZoneIdentifier: String?
    /// 语言跟随代理（直连环境：跟随当前网络）：Runner 启动时按出口 IP 的国家自动匹配语言（此时 `languages` 不用）。
    public var followProxyLanguages: Bool
    /// 时区跟随代理（直连环境：跟随当前网络）：Runner 启动时按出口 IP 自动匹配时区（此时 `timeZoneIdentifier` 不用）。
    public var followProxyTimeZone: Bool
    /// 启动页签按数组顺序打开，暂停项仍保存在配置中。
    public var startupTabs: [StartupTab]
    public var startupURLs: [URL] { startupTabs.filter(\.isEnabled).map(\.url) }

    /// 兼容单网址调用方；赋值表示用一个启用项替换整个列表，nil 清空列表。
    public var startURL: URL? {
        get { startupURLs.first }
        set { startupTabs = newValue.map { [StartupTab(id: startupTabs.first?.id ?? id, url: $0)] } ?? [] }
    }
    public var notes: String
    /// 开启的原生引擎接口能力。新建时默认 `SPIFeatures.defaultFeatures`；旧 JSON 没有这个字段时是空（保持当时的行为）。
    public var spi: SPIFeatures
    /// Safari 接口开启时隐藏银行卡状态；仅影响检测，不授予支付权限。
    public var hideApplePayCardStatus: Bool
    public private(set) var containerNetwork: String?
    public private(set) var managedPort: Int?
    private var managedRegionVersion: Int?
    public var isManaged: Bool { managedPort != nil }
    public var managedProxy: ProxySettings? {
        managedPort.map { ProxySettings(id: id, name: "MCP", kind: .socks5, host: "127.0.0.1", port: $0) }
    }

    /// MCP 右键后允许自动收起原生菜单的时间。0 表示保留菜单。
    public static let defaultManagedMenuInterval: TimeInterval = 2
    public static let managedMenuIntervalRange: ClosedRange<TimeInterval> = 0...10
    public static let managedMenuIntervalStep: TimeInterval = 0.5
    public private(set) var managedMenuInterval = Self.defaultManagedMenuInterval

    public mutating func setManagedMenuInterval(_ seconds: TimeInterval) {
        guard isManaged, Self.managedMenuIntervalRange.contains(seconds),
              seconds.truncatingRemainder(dividingBy: Self.managedMenuIntervalStep) == 0 else { return }
        managedMenuInterval = seconds
    }

    // 丢弃旧出站可能导致意外直连。保留标记，直到用户显式选择新网络。
    public private(set) var needsNetworkSelection = false
    /// `MacDeviceModel.id`；nil 表示跟随系统。
    public var deviceModel: String?
    /// 允许公网网页和扩展访问本机、局域网地址。默认 false：由 `LocalNetworkGuard` 拦截，防止端口扫描和局域网探测；
    /// 直接打开的本地网页（路由器后台、本机开发服务器）不受影响。
    public var allowsLocalNetworkAccess: Bool

    public enum Outbound: Equatable, Sendable {
        case direct
        case container(String)
        case proxy(UUID)
    }

    public var outbound: Outbound {
        if let containerNetwork { return .container(containerNetwork) }
        if let proxyID { return .proxy(proxyID) }
        return .direct
    }

    public mutating func setOutbound(_ value: Outbound) {
        guard !isManaged else { return }
        proxyID = nil
        containerNetwork = nil
        needsNetworkSelection = false
        switch value {
        case .direct: break
        case .container(let network): containerNetwork = network
        case .proxy(let id): proxyID = id
        }
    }

    public var hasOutboundProxy: Bool { proxyID != nil || containerNetwork != nil }

    mutating func bindController(port: Int) throws {
        guard (1...65535).contains(port), !needsNetworkSelection, containerNetwork == nil else {
            throw ProfileValidationError.conflictingOutbound
        }
        proxyID = id
        managedPort = port
        applyManagedRegionDefaults()
    }

    /// 首次绑定和旧记录共用一次默认值。之后用户选回「跟随系统」也会保留。
    private mutating func applyManagedRegionDefaults() {
        guard isManaged, (managedRegionVersion ?? 0) < 1 else { return }
        if timeZoneIdentifier == nil { followProxyTimeZone = true }
        // 空语言列表会自动按生效时区匹配，保留用户已有的语言选择。
        managedRegionVersion = 1
    }

    /// 自定义语言优先；自动语言按配置或代理解析出的时区匹配，再退回代理国家和系统。
    public func resolvedLanguages(proxyLanguages: [String]? = nil, proxyTimeZone: String? = nil) -> [String] {
        if !followProxyLanguages, !languages.isEmpty { return languages }
        let zone = followProxyTimeZone ? proxyTimeZone : timeZoneIdentifier
        if let zone, let locale = CountryLocaleTable.locale(forTimeZone: zone) { return locale.languages }
        return followProxyLanguages ? proxyLanguages ?? [] : []
    }

    public init(
        id: UUID = UUID(),
        name: String,
        mode: ProfileMode,
        proxyID: UUID? = nil,
        createdAt: Date = Date(),
        languages: [String] = [],
        timeZoneIdentifier: String? = nil,
        followProxyLanguages: Bool = false,
        followProxyTimeZone: Bool = false,
        startURL: URL? = nil,
        notes: String = "",
        spi: SPIFeatures? = nil,
        containerNetwork: String? = nil,
        deviceModel: String? = nil,
        hideApplePayCardStatus: Bool = true,
        startupTabs: [StartupTab]? = nil,
        allowsLocalNetworkAccess: Bool = false
    ) {
        let hasProxy = proxyID != nil || containerNetwork != nil
        self.id = id
        self.name = name
        self.mode = mode
        self.proxyID = proxyID
        self.createdAt = createdAt
        self.languages = languages
        self.timeZoneIdentifier = timeZoneIdentifier
        self.followProxyLanguages = followProxyLanguages
        self.followProxyTimeZone = followProxyTimeZone
        self.startupTabs = startupTabs ?? startURL.map { [StartupTab(id: id, url: $0)] } ?? []
        self.notes = notes
        self.spi = spi ?? SPIFeatures.defaultFeatures(hasProxy: hasProxy)
        self.hideApplePayCardStatus = hideApplePayCardStatus
        self.containerNetwork = containerNetwork
        self.deviceModel = deviceModel
        self.allowsLocalNetworkAccess = allowsLocalNetworkAccess
    }

    /// 旧版 JSON 只有 id/name/mode/createdAt（及可选 proxyID），新增字段（含 spi）缺失时使用默认值。
    private enum CodingKeys: String, CodingKey {
        case id, name, mode, proxyID, createdAt, languages, timeZoneIdentifier, startURL, notes, spi
        case containerNetwork, managedPort, managedRegionVersion, managedMenuInterval, needsNetworkSelection
        case subscriptionID, nodeName, deviceModel, followProxyLanguages, followProxyTimeZone
        case customOutboundJSON, bypassSystemProxy, localNetworkInterface, hideApplePayCardStatus, startupTabs, allowsLocalNetworkAccess
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        mode = try container.decode(ProfileMode.self, forKey: .mode)
        proxyID = try container.decodeIfPresent(UUID.self, forKey: .proxyID)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        languages = try container.decodeIfPresent([String].self, forKey: .languages) ?? []
        timeZoneIdentifier = try container.decodeIfPresent(String.self, forKey: .timeZoneIdentifier)
        if container.contains(.startupTabs), (try? container.decodeNil(forKey: .startupTabs)) != true {
            startupTabs = try container.decode([StartupTab].self, forKey: .startupTabs)
        } else {
            // 旧记录（或显式 null）使用环境 ID，重复读取不会生成不同的草稿身份。
            let tabID = id
            startupTabs = try container.decodeIfPresent(URL.self, forKey: .startURL)
                .map { [StartupTab(id: tabID, url: $0)] } ?? []
        }
        notes = try container.decodeIfPresent(String.self, forKey: .notes) ?? ""
        spi = try container.decodeIfPresent(SPIFeatures.self, forKey: .spi) ?? []
        hideApplePayCardStatus = try container.decodeIfPresent(Bool.self, forKey: .hideApplePayCardStatus) ?? true
        containerNetwork = try container.decodeIfPresent(String.self, forKey: .containerNetwork)
        managedPort = try container.decodeIfPresent(Int.self, forKey: .managedPort)
        let obsolete: [CodingKeys] = [.subscriptionID, .nodeName, .customOutboundJSON, .localNetworkInterface]
        needsNetworkSelection = try (container.decodeIfPresent(Bool.self, forKey: .needsNetworkSelection) ?? false)
            || (container.decodeIfPresent(Bool.self, forKey: .bypassSystemProxy) ?? false)
            || obsolete.contains { container.contains($0) && (try? container.decodeNil(forKey: $0)) != true }
        deviceModel = try container.decodeIfPresent(String.self, forKey: .deviceModel)
        followProxyLanguages = try container.decodeIfPresent(Bool.self, forKey: .followProxyLanguages) ?? false
        followProxyTimeZone = try container.decodeIfPresent(Bool.self, forKey: .followProxyTimeZone) ?? false
        allowsLocalNetworkAccess = try container.decodeIfPresent(Bool.self, forKey: .allowsLocalNetworkAccess) ?? false
        if isManaged {
            if let seconds = try? container.decode(TimeInterval.self, forKey: .managedMenuInterval) {
                setManagedMenuInterval(seconds)
            }
            managedRegionVersion = try container.decodeIfPresent(Int.self, forKey: .managedRegionVersion)
            applyManagedRegionDefaults()
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(mode, forKey: .mode)
        try container.encodeIfPresent(proxyID, forKey: .proxyID)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(languages, forKey: .languages)
        try container.encodeIfPresent(timeZoneIdentifier, forKey: .timeZoneIdentifier)
        try container.encode(followProxyLanguages, forKey: .followProxyLanguages)
        try container.encode(followProxyTimeZone, forKey: .followProxyTimeZone)
        try container.encode(startupTabs, forKey: .startupTabs)
        // 旧版只能识别一个网址；全部暂停时不输出旧字段，防止回退后误打开。
        try container.encodeIfPresent(startURL, forKey: .startURL)
        try container.encode(notes, forKey: .notes)
        try container.encode(spi, forKey: .spi)
        try container.encode(hideApplePayCardStatus, forKey: .hideApplePayCardStatus)
        try container.encodeIfPresent(containerNetwork, forKey: .containerNetwork)
        try container.encodeIfPresent(managedPort, forKey: .managedPort)
        if isManaged { try container.encode(managedMenuInterval, forKey: .managedMenuInterval) }
        try container.encodeIfPresent(managedRegionVersion, forKey: .managedRegionVersion)
        if needsNetworkSelection { try container.encode(true, forKey: .needsNetworkSelection) }
        try container.encodeIfPresent(deviceModel, forKey: .deviceModel)
        try container.encode(allowsLocalNetworkAccess, forKey: .allowsLocalNetworkAccess)
    }

    // MARK: - 复制环境

    /// 名称上限，和 `validate()` 一致。
    public static let maxNameLength = 64

    /// 复制出来的环境名："原名 副本"，被占用时依次试"原名 副本 2"、"原名 副本 3"……
    /// 超过 64 个字符时截短原名，保留后缀。
    public static func duplicateName(for name: String, existing: Set<String>) -> String {
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var counter = 1
        while true {
            let suffix = counter == 1 ? L10n.text(" 副本") : L10n.text(" 副本 %lld", counter)
            let candidate = String(base.prefix(max(0, maxNameLength - suffix.count))) + suffix
            if !existing.contains(candidate) { return candidate }
            counter += 1
        }
    }

    /// 复制设置（出站、语言、时区、机型、原生引擎接口、备注……），用新的 id，所以有自己全新的网站数据目录，不带原环境的 Cookie。
    public func duplicated(name newName: String, id newID: UUID = UUID(), createdAt: Date = Date()) -> Profile {
        Profile(
            id: newID, name: newName, mode: mode, proxyID: proxyID, createdAt: createdAt,
            languages: languages, timeZoneIdentifier: timeZoneIdentifier,
            followProxyLanguages: followProxyLanguages, followProxyTimeZone: followProxyTimeZone,
            notes: notes, spi: spi,
            containerNetwork: containerNetwork, deviceModel: deviceModel,
            hideApplePayCardStatus: hideApplePayCardStatus,
            startupTabs: startupTabs.map { StartupTab(url: $0.url, isEnabled: $0.isEnabled) },
            allowsLocalNetworkAccess: allowsLocalNetworkAccess
        )
    }

    public func validate() throws {
        if let network = containerNetwork {
            guard proxyID == nil, network.range(of: #"^[A-Za-z0-9_-][A-Za-z0-9_.-]{0,127}$"#, options: .regularExpression) != nil else {
                throw ProfileValidationError.conflictingOutbound
            }
        }
        if let managedPort, proxyID != id || !(1...65535).contains(managedPort) || needsNetworkSelection {
            throw ProfileValidationError.conflictingOutbound
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty {
            throw ProfileValidationError.emptyName
        }
        if trimmedName.count > 64 {
            throw ProfileValidationError.nameTooLong(trimmedName.count)
        }
        for tag in languages where tag.range(of: Self.languageTagPattern, options: .regularExpression) == nil {
            throw ProfileValidationError.invalidLanguageTag(tag)
        }
        if let identifier = timeZoneIdentifier, TimeZone(identifier: identifier) == nil {
            throw ProfileValidationError.unknownTimeZone(identifier)
        }
        if let deviceModel, MacDeviceModel.preset(deviceModel) == nil {
            throw ProfileValidationError.unknownDeviceModel(deviceModel)
        }
        var tabIDs = Set<UUID>()
        for (index, tab) in startupTabs.enumerated() {
            let scheme = tab.url.scheme?.lowercased() ?? ""
            guard scheme == "http" || scheme == "https" else {
                throw ProfileValidationError.unsupportedStartURLScheme(scheme)
            }
            guard AddressInput.webURL(for: tab.url.absoluteString) != nil, tabIDs.insert(tab.id).inserted else {
                throw ProfileValidationError.invalidStartupTab(index + 1)
            }
        }
    }

    private static let languageTagPattern = "^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$"
}

public enum ProfileValidationError: Error, Equatable {
    case emptyName
    case nameTooLong(Int)
    case invalidLanguageTag(String)
    case unknownTimeZone(String)
    case unsupportedStartURLScheme(String)
    case invalidStartupTab(Int)
    case conflictingOutbound
    case unknownDeviceModel(String)
}
