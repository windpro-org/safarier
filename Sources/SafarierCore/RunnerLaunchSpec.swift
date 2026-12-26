import Foundation

/// Manager 和 Runner 间的私有启动数据。只有系统语言设置使用进程参数。
public struct RunnerLaunchSpec: Codable, Equatable, Sendable {
    public static func fromEnvironment(_ environment: [String: String]) throws -> RunnerLaunchSpec {
        guard let data = Data(base64Encoded: environment["SAFARIER_RUNNER"] ?? "") else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    public var profileID: UUID
    public var startURLs: [URL]
    /// 单页探针和旧调用方使用第一个网址。
    public var startURL: URL? {
        get { startURLs.first }
        set { startURLs = newValue.map { [$0] } ?? [] }
    }
    /// BCP-47 列表；非空时以 `-AppleLanguages` 传给 Runner 进程（NSArgumentDomain，公开行为）。
    public var languages: [String]
    /// IANA 时区；非空时以 `TZ` 环境变量传给 Runner 进程。M0-2 实测：TZ 不会传到 WebContent 进程，
    /// 网页时区要靠引擎层适配器；这里仍传 TZ，让 Runner 自身（日志、界面）与 profile 一致。
    public var timeZoneIdentifier: String?
    /// 探针模式：不显示窗口，加载页面后把能力报告和页面观测值以 JSON 打到 stdout 再退出。
    public var probe: Bool
    /// 只对这一次运行覆盖 profile.spi（例如探针做开/关对比）；nil 表示沿用 profile 的设置。
    public var spiOverride: SPIFeatures?
    /// 后台模式启动：打开浏览窗口但不调用 `NSApp.activate` 抢占用户当前前台焦点。
    public var background: Bool

    public init(
        profileID: UUID,
        startURL: URL? = nil,
        languages: [String] = [],
        timeZoneIdentifier: String? = nil,
        probe: Bool = false,
        spiOverride: SPIFeatures? = nil,
        background: Bool = false,
        startURLs: [URL]? = nil
    ) {
        self.profileID = profileID
        self.startURLs = startURLs ?? startURL.map { [$0] } ?? []
        self.languages = languages
        self.timeZoneIdentifier = timeZoneIdentifier
        self.probe = probe
        self.spiOverride = spiOverride
        self.background = background
    }

    public func arguments() -> [String] {
        languages.isEmpty ? [] : Self.replacingAppleLanguages(languages, in: [])
    }

    public func environment(inheriting base: [String: String]) -> [String: String] {
        // 父进程残留的跟随代理结果（SAFARIER_GEO_*）不能带进新的 Runner，否则会被当成「已经解析过」直接沿用。
        var env = base.filter { !$0.key.hasPrefix("SAFARIER_GEO_") && $0.key != "SAFARIER_CONTAINER_LEASE" && $0.key != "SAFARIER_LANGUAGE_APPLIED" }
        if let timeZoneIdentifier {
            env["TZ"] = timeZoneIdentifier
        } else {
            env.removeValue(forKey: "TZ")
        }
        return env
    }

    /// 去掉已有的 `-AppleLanguages <值>`，换成新的语言。语言跟随代理时 Runner 用它重新启动自己。
    public static func replacingAppleLanguages(_ languages: [String], in arguments: [String]) -> [String] {
        var out: [String] = []
        var index = 0
        while index < arguments.count {
            if arguments[index] == "-AppleLanguages" {
                index += 2
                continue
            }
            out.append(arguments[index])
            index += 1
        }
        return out + ["-AppleLanguages", plistArrayString(languages)]
    }

    /// NSUserDefaults 参数域接受旧式 plist 数组：`("en-US", "en")`。
    static func plistArrayString(_ values: [String]) -> String {
        "(" + values.map { "\"\($0)\"" }.joined(separator: ", ") + ")"
    }
}
