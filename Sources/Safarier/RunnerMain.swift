import AppKit
import WebKit
import SafarierCore
import SafarierNetwork
import SafarierWebKit

/// Runner 进程入口：一个进程只服务一个 profile。
@MainActor
enum RunnerMain {
    /// 进程存活期间一直持有，退出（含崩溃）时内核自动释放。
    private static var lock: ProfileLock?
    private static var controller: AnyObject?
    private static var signalSources: [DispatchSourceSignal] = []
    nonisolated(unsafe) private static var container: ContainerNetwork?

    static func start(arguments: [String]) -> Never {
        // Manager 把 stdout 重定向到日志文件；改成行缓冲，否则进程被结束时最后的输出会丢。
        setvbuf(stdout, nil, _IOLBF, 0)
        do {
            let environment = ProcessInfo.processInfo.environment
            let workspace = try SafarierWorkspace.default()
            let spec: RunnerLaunchSpec
            let profile: Profile
            if let rawID = environment["SAFARIER_MANAGED_ID"] {
                guard let id = UUID(uuidString: rawID),
                      let name = environment["SAFARIER_MANAGED_NAME"],
                      let port = Int(environment["SAFARIER_MANAGED_PORT"] ?? ""),
                      isatty(STDIN_FILENO) == 0 else { fail("Invalid MCP session") }
                lock = try ProfileLock.acquire(profileID: id, in: workspace.locksDirectory)
                profile = try workspace.controllerProfile(
                    id: id, name: name, port: port, initialDeviceModel: environment["SAFARIER_MANAGED_MODEL"]
                )
                spec = workspace.runnerSpec(for: profile, background: true)
            } else {
                spec = try RunnerLaunchSpec.fromEnvironment(environment)
                lock = try ProfileLock.acquire(profileID: spec.profileID, in: workspace.locksDirectory)
                guard let saved = try workspace.profiles.record(id: spec.profileID), !saved.isManaged else {
                    fail(L10n.text("找不到 profile %@", spec.profileID.uuidString))
                }
                profile = saved
            }
            try profile.validate()
            guard !profile.needsNetworkSelection else { fail(L10n.text("请重新选择出站方式。")) }
            installTerminationCleanup()
            let diagnostics = SPIDiagnostics.standardError()

            // 屏幕能力是进程级的，要赶在 WebKit 第一次收集屏幕属性（第一个 WKWebView 创建）之前装好。
            let displayState = profile.deviceModel.flatMap(MacDeviceModel.preset)
                .map { DeviceSimulation.installDisplayOverride(for: $0, diagnostics: diagnostics) }

            var effectiveProfile = profile
            let proxy: ProxySettings?
            let outboundDescription: String
            var outbound: [String: Any]
            switch profile.outbound {
            case .direct:
                proxy = nil
                outbound = ["kind": "direct"]
                outboundDescription = L10n.text("本机网络")
            case .container(let network):
                let instance = try ContainerNetwork(network)
                container = instance
                proxy = instance.proxy
                effectiveProfile.setOutbound(.proxy(instance.proxy.id))
                outboundDescription = network
                outbound = ["kind": "container", "name": network]
            case .proxy(let id):
                guard let saved = try profile.managedProxy ?? workspace.proxies.record(id: id),
                      !saved.needsReconfiguration else { fail(L10n.text("请重新配置代理。")) }
                try saved.validate()
                proxy = saved
                outbound = ["kind": "proxy", "name": saved.name]
                outboundDescription = L10n.text("代理「%@」（%@ %@:%lld）", saved.name, saved.kind.rawValue, saved.host, saved.port)
            }

            // 原生引擎接口只在 profile（或本次 SPI）显式开启时才碰；公开适配器先写结论，SPI 适配器再覆盖。
            var spiFeatures = spec.spiOverride ?? profile.spi

            // 语言 / 时区跟随代理：按出口 IP 的国家定下语言和时区，再交给工厂。
            var resolvedGeo: ProxyGeoResult?
            if profile.followProxyLanguages || profile.followProxyTimeZone {
                // 重新启动过的 Runner 直接使用上一次的解析结果，用完清掉环境变量，不再传给子进程。
                // 出站是「直连」且没有本机代理通道时，直接用当前网络（含系统级 VPN）探测出口；配置了代理的环境永远不会走直连探测。
                var isDirectOutbound = false
                if case .direct = profile.outbound, proxy == nil { isDirectOutbound = true }
                let resolved = resolveFollowProxy(proxy: proxy, nodeHint: nil, direct: isDirectOutbound)
                resolvedGeo = resolved
                if let resolved {
                    outbound["geo"] = [
                        "country": resolved.countryCode, "languages": resolved.languages,
                        "timeZone": resolved.timeZoneIdentifier, "source": "\(resolved.source)",
                    ]
                    if profile.followProxyTimeZone {
                        effectiveProfile.timeZoneIdentifier = resolved.timeZoneIdentifier
                        spiFeatures.insert(.engineTimeZone)
                    }
                } else {
                    if profile.followProxyTimeZone { effectiveProfile.timeZoneIdentifier = nil }
                    FileHandle.standardError.write(Data("[geo] 跟随出口没能确定出口国家，未解析的区域设置沿用系统\n".utf8))
                }
            }
            effectiveProfile.languages = profile.resolvedLanguages(
                proxyLanguages: resolvedGeo?.languages, proxyTimeZone: resolvedGeo?.timeZoneIdentifier
            )
            let currentLanguages = UserDefaults.standard.stringArray(forKey: "AppleLanguages") ?? []
            if !effectiveProfile.languages.isEmpty, currentLanguages != effectiveProfile.languages,
               environment["SAFARIER_LANGUAGE_APPLIED"] == nil {
                relaunch(arguments: arguments, languages: effectiveProfile.languages,
                         timeZoneIdentifier: effectiveProfile.timeZoneIdentifier, resolved: resolvedGeo)
            }
            consumeLaunchEnvironment()
            let privacy = privacyAdapter(features: spiFeatures, diagnostics: diagnostics)
            // 本地网络拦截规则必须在第一个 WebView 和扩展后台创建前就位；拿不到规则时不启动，不在无防护状态下打开网页。
            let localNetworkRules = effectiveProfile.allowsLocalNetworkAccess ? nil : try LocalNetworkGuard.loadBlocking()
            let factory = WebViewConfigurationFactory(
                credentials: KeychainCredentialStore(), privacy: privacy, extensionWorkspace: workspace, localNetworkRules: localNetworkRules
            )
            var output = try factory.make(profile: effectiveProfile, proxy: proxy)
            // A proxied environment never opens a page while something in WebKit can still go around the proxy.
            if let reason = ProxyBypassGuard.reasonNotToStart(output.report) {
                fail(L10n.text("有会绕过代理的功能没能关掉，环境没有启动：%@", reason))
            }
            if let displayState { output.report.set(displayState, for: .displayCapabilities) }

            let app = NSApplication.shared
            if spec.probe {
                app.setActivationPolicy(.prohibited)
                let probe = ProbeController(
                    profile: effectiveProfile,
                    spec: spec,
                    output: output,
                    adapter: factory.privacy.identifier,
                    spiFeatures: spiFeatures,
                    diagnostics: diagnostics,
                    outbound: outbound
                )
                controller = probe
                probe.start()
            } else {
                app.setActivationPolicy(.regular)
                app.mainMenu = BrowserMenu.make()
                let session = BrowserSession(profile: effectiveProfile, output: output, outboundDescription: outboundDescription, diagnostics: diagnostics, workspace: workspace)
                if profile.isManaged {
                    // 将所有普通日志移到 stderr，stdout 只传 Playwright 帧。
                    let fd = dup(STDOUT_FILENO)
                    guard fd >= 0, dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else { fail("Playwright pipe unavailable") }
                    session.playwright = PlaywrightDriver(session: session, output: FileHandle(fileDescriptor: fd, closeOnDealloc: true))
                }
                controller = session
                app.delegate = session
                session.scheduleStart(urls: spec.startURLs, background: spec.background)
            }
            app.run()
            exit(0)
        } catch {
            fail(L10n.text("Runner 启动失败：%@", String(describing: error)))
        }
    }

    /// LaunchServices 打开同一应用时可能附带调用者的环境。等语言重启用完启动信息再清理，
    /// 否则管理器会把自己当作另一个 Runner，再次争用当前环境的锁。
    static func consumeLaunchEnvironment(
        keys: Dictionary<String, String>.Keys = ProcessInfo.processInfo.environment.keys,
        remove: (String) -> Void = { unsetenv($0) }
    ) {
        for key in keys where key == "SAFARIER_RUNNER" || key == "SAFARIER_LANGUAGE_APPLIED"
            || key == "SAFARIER_CONTAINER_LEASE" || key.hasPrefix("SAFARIER_MANAGED_") || key.hasPrefix("SAFARIER_GEO_") {
            remove(key)
        }
    }

    static func privacyAdapter(features: SPIFeatures, diagnostics: SPIDiagnostics) -> CompositePrivacyAdapter {
        CompositePrivacyAdapter([PublicAPIPrivacyAdapter(), SPIPrivacyAdapter(features: features, diagnostics: diagnostics)])
    }

    /// 跟随代理：重新启动过的 Runner 直接用带过来的结果；否则经代理探测出口国家（失败时按代理名推断）。
    /// 直连环境（`direct`）：没有代理可经，改用当前网络直接探测出口，系统级 VPN 的出口也能跟上。
    private static func resolveFollowProxy(proxy: ProxySettings?, nodeHint: String?, direct: Bool = false) -> ProxyGeoResult? {
        let environment = ProcessInfo.processInfo.environment
        if let carried = ProxyGeoResult(relaunchedFrom: environment) { return carried }
        if direct {
            let resolved = ProxyGeoResolver.resolveDirect()
            if let resolved {
                FileHandle.standardError.write(Data("[geo] 直连出口 \(resolved.countryCode)：语言 \(resolved.languages)，时区 \(resolved.timeZoneIdentifier)（\(resolved.source)）\n".utf8))
            }
            return resolved
        }
        let password = proxy.flatMap { proxy -> String? in
            guard proxy.username?.isEmpty == false else { return nil }
            return try? KeychainCredentialStore().password(forKey: proxy.credentialKey)
        }
        let resolved = ProxyGeoResolver.resolve(proxy: proxy, password: password, nodeHint: nodeHint)
        if let resolved {
            FileHandle.standardError.write(Data("[geo] 出口 \(resolved.countryCode)：语言 \(resolved.languages)，时区 \(resolved.timeZoneIdentifier)（\(resolved.source)）\n".utf8))
        }
        return resolved
    }

    /// 带上语言设置重新执行 Runner，保留 PID 和控制器管道。
    private static func relaunch(arguments: [String], languages: [String], timeZoneIdentifier: String?, resolved: ProxyGeoResult?) -> Never {
        do { try container?.prepareForRelaunch() } catch { fail(error.localizedDescription) }
        setenv("SAFARIER_LANGUAGE_APPLIED", "1", 1)
        lock?.release()
        lock = nil
        if let resolved {
            for (key, value) in resolved.relaunchEnvironment { setenv(key, value, 1) }
        }
        if let timeZoneIdentifier { setenv("TZ", timeZoneIdentifier, 1) }
        let executable = RunnerLauncher.currentExecutableURL().path
        let argv = [executable] + RunnerLaunchSpec.replacingAppleLanguages(languages, in: arguments)
        FileHandle.standardError.write(Data("[geo] 带上 -AppleLanguages \(languages) 重新启动 Runner\n".utf8))
        var cArguments = argv.map { strdup($0) } + [nil]
        execv(executable, &cArguments)
        fail(L10n.text("重新启动 Runner 失败（errno %d）", errno))
    }

    nonisolated static func stopContainer() {
        container?.stop()
        container = nil
    }


    private static func installTerminationCleanup() {
        atexit { RunnerMain.stopContainer() }
        for signalNumber in [SIGTERM, SIGINT, SIGHUP] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler {
                RunnerMain.stopContainer()
                signal(signalNumber, SIG_DFL)
                raise(signalNumber)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}
