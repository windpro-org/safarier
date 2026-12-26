# 参与贡献 Safarier

[English](CONTRIBUTING.md) · **简体中文**

感谢参与。Safarier 是基于真 macOS Safari 内核的多环境浏览器，每个改动都必须保证它和 Safari 无法区分。写代码前请先读完下面三条原则。

## 1. 核心设计原则

### 真 Safari 原生一致性：零 JS 注入

所有环境特征都来自系统 WebKit 和进程级设置，不用脚本伪造：

| 特征 | Safarier 的做法 |
|---|---|
| UA、Safari 专有接口 | `applicationNameForUserAgent`、WebKit 偏好设置 |
| 语言 | 进程级 `-AppleLanguages`（跟随代理时 Runner 会带新参数重启自己） |
| 时区 | 原生引擎桥接层的时区配置 + `TZ` |
| P3 / HDR 屏幕、devicePixelRatio | 原生引擎桥接层的屏幕能力与像素比配置 |
| 字体隔离 | 原生引擎桥接层的字体允许集合与 Safari 兼容字体策略 |
| Canvas / WebGL / Audio 加噪 | Safari 高级指纹保护 |

- 不要加 `WKUserScript`，也不要用任何方式改动网页的 DOM、原型链或 `navigator` 的值。
- 只有用户主动操作时（用 Google 搜索所选文字、存储为），才允许在独立脚本环境（`WKContentWorld.defaultClient`）里只读取值，网页看不到。
- 打包测试在独立页面执行诊断。受管环境只在已授权的 MCP 会话明确调用 Playwright 时自动操作页面，禁止添加常驻自动化脚本。

### 原生引擎桥接层：运行时方法签名与能力核验

需要运行时查找的能力统一经原生引擎桥接层（Native Engine Bridge / `SafarierObjCSupport`）实现，并满足三条：

1. **先做运行时方法签名与能力核验**：在目标 macOS / WebKit 版本上检查方法可用性、类型编码和调用约定。通过运行时签名检查记录验证结果，并附在 PR 里。
2. **只经 `SafarierObjCSupport` 调用**：它先检查 `respondsToSelector:` 和类型编码，在 `@try` 里调用，失败时返回状态而不是崩溃。写入之后要回读校验。
3. **安全降级**：不认识的 macOS / WebKit 版本必须报 `unavailable` 或 `degraded`，并保持公开 API 的行为。`fontlist` 这类和版本强相关的能力，维护一份已验证 WebKit 版本的白名单。

### 代理严格 Fail-Closed 与凭据安全

- 所有代理经 `ProxyConfigurationBuilder` 设置 `allowFailover = false`。容器转发或控制器端点不可用时必须停止启动或加载。
- 代理密码保存在钥匙串中，禁止写入参数、日志或错误消息。
- 测试和文档只用 `example.com` / `.invalid` 域名和 RFC 5737 / 3849 的示例地址，不用真实地址。

## 2. 代码结构导览

| 模块 | 负责什么 |
|---|---|
| `SafarierCore` | 环境、代理、锁和持久化 |
| `SafarierNetwork` | 容器网络生命周期、代理连接和出口区域 |
| `SafarierWebKit` | 组装 `WKWebViewConfiguration`：数据存储、代理、公开的隐私设置、`SPIPrivacyAdapter`、机型与屏幕模拟、字体白名单规划。 |
| `SafarierObjCSupport` | 原生引擎桥接层：负责selector 与类型检查、`@try`、方法替换、C API 桥接。 |
| `Safarier` | SwiftUI 管理器、Runner、浏览器窗口和 Playwright 通道 |

运行时数据在 `~/Library/Application Support/Safarier/`。测试时可以用 `SAFARIER_HOME` 换到临时目录：

| 路径 | 内容 |
|---|---|
| `profiles.json`, `proxies.json` | 环境和独立代理 |
| `logs/<PROFILE_ID>.log` | Runner 日志：`[capability]`、`[spi]`、`[geo]`、`[load-error]` 等行 |
| `locks/` | 环境锁 |

常见改动该改哪里：

- **新增机型**：`MacDeviceModel.presets` 和 `MacDeviceModelTests`（视口按点、像素比、P3 / HDR、EDR 余量）。
- **新的 WebKit 能力**：加一个 `SPIFeatures` 开关，在 `SPIPrivacyAdapter` 里加一个分支并报告 `CapabilityState`，用注入的桥写测试（参考 `FontAllowlistAdapterTests`）。

### 界面文案与英文

界面提供简体中文、英文、俄文和土耳其文。源码里的中文字面量就是本地化的键，译文放在 `Resources/<语言>.lproj/Localizable.strings`，加翻译不用改视图：

- 接受 `LocalizedStringKey` 的 SwiftUI 初始化器（`Text`、`Button`、`Label`、`Section`、`Toggle`、`Picker`、`.help`）会自动查表，普通字面量不要包。
- 会变成 `String` 的地方（返回值、`NSMenuItem` / `NSButton` / `NSAlert` 文案、窗口标题、带插值的文案）统一走 `L10n.text("中文", 参数…)`。带插值的键写成 `%@` / `%lld` / `%lf`，不要写 `\(…)`。
- `Resources/zh-Hans.lproj` 由 `scripts/make-zh-strings.swift` 在构建时从英文表生成（开发区域是 zh-Hans），不要提交到仓库。
- 新增用户可见文案时，**每张表**（`en`、`ru`、`tr`）都要补条目，放在相关条目旁边；漏掉的会显示成中文。`LocalizationCoverageTests` 会检查各表的键集是否和英文表完全一致、有没有重复的键、空译文和占位符不一致，以及生成的中文表是否漂移。
- 管理器自带界面语言开关（App 菜单 → **语言** → 跟随系统 / English / 简体中文）：二级菜单按实际安装的 `.lproj` 生成，新增语言会自动出现。选择存进 `UserDefaults`，再带 `-AppleLanguages` 重新启动自己，因为 macOS 只在进程启动时解析 Bundle 本地化。浏览窗口仍按各自环境的语言设置显示。

## 3. 本地构建与验证流程

需要 macOS 14 及以上和较新的 Xcode。

### 启动开发界面

```sh
scripts/dev.sh
```

修改源码后退出开发进程并重新运行。此入口显式传入当前 macOS SDK 的路径与版本，并在启动前校验产物；最低系统版本仍为 macOS 14。部分 SwiftBuild 版本会把 SDK 版本误写成最低系统版本，直接 `swift run Safarier` 因此可能显示旧系统外观，即使源码已更新。在 macOS 26+ 上使用 Xcode 26+ 的 SDK 构建才能采用 Liquid Glass。开发入口也支持 `SAFARIER_HOME` 隔离数据。

### 单元测试

```sh
swift test
```

测试使用真实 WebKit。网络和自动化变更还应验证[控制器接入](docs/networks-and-mcp.md)。

### 打包应用

```sh
SAFARIER_ARCH=universal scripts/build-app.sh    # universal | arm64 | x86_64 → dist/Safarier.app
```

`SAFARIER_VERSION` 覆盖版本号，`SAFARIER_ICON_STYLE` 选图标（`meridian`、`prism`、`titanium`、`shield`）。应用是 ad-hoc 签名，可以用 `codesign --verify --deep --strict dist/Safarier.app` 和 `lipo -archs` 检查。

CI 在 macOS 上运行 Swift 测试，打包检查使用 `scripts/smoke-test-package.py`。

### 更新 Homebrew Cask

本仓库自身就是 Homebrew tap：`Casks/safarier.rb` 在仓库根，用户用显式 URL tap 安装（`brew tap cd1s/safarier https://github.com/Cd1s/safarier` → `brew install --cask cd1s/safarier/safarier`）。

发新版后更新 cask 由 GitHub Actions 自动完成（`.github/workflows/update-cask.yml` 监听 `release: published`，跑 `scripts/update-cask.sh` 后提交到 main；更新失败会等 60 秒重试一次，仍失败就在 Actions 里 re-run 或本地跑同一脚本兜底，也可以手改 `version` 和两个 `sha256`，共三行）：

```sh
scripts/update-cask.sh              # 用最新 Release
scripts/update-cask.sh v1.2.5       # 指定 tag
```

脚本从 Release 里发布的 `*.zip.sha256` 读取校验值；缺 zip 或 sha256 资产时直接失败，不写半套数据。改完随发版 commit 提交，上游 PR 会带上它。注意 `brew tap` 克隆的是已提交内容，所以 cask 要提交后才会对 tap 用户生效；推上去后用上面的两行安装命令验证即可。

应用没有 Apple Developer ID 签名和公证，官方 `homebrew-cask` 会拒绝（签名审计 + 仓库年龄要求），所以走仓库即 tap 的自分发。Cask 里**不要**加 `xattr -dr com.apple.quarantine` 之类的 postflight 来绕过 Gatekeeper：Homebrew 会把去掉隔离属性的下载包视为可信来源，这会削弱用户首次启动时的系统确认。首次启动由用户按正常流程在「系统设置 → 隐私与安全性」里点「仍要打开」。

因为应用会自己下载并原地替换，Cask 标了 `auto_updates true`；`brew upgrade --cask` 和应用内的「检查更新」都能升级。

将来如果上游建了专门的 tap 仓库（如 `Cd1s/homebrew-safarier`），把 `Casks/safarier.rb` 原样搬过去即可，安装命令也会简化成一行 `brew install --cask cd1s/safarier/safarier`（简写自动 tap）。

## 4. 提交 Issue 与 PR 指南

**Issue**：使用「问题反馈」或「功能建议」表单，写明 macOS 版本、芯片、出站方式、模拟机型和语言时区设置。敏感信息一律脱敏：不贴密码和真实 IP。

**Pull Request**：

1. 一个 PR 只解决一个问题，改了的行为都要加或更新测试。
2. 填写 PR 检查清单：没有页面脚本，运行时方法签名与能力已核验且能安全降级，代理仍然 Fail-Closed，参数和日志里没有密钥。
3. 贴上 `swift test` 的最后几行。涉及环境模拟或代理的改动，再附探针输出或界面实测记录。
4. 照周围代码的风格写：注释用平实的话说明为什么这样做。界面文案在源码里保持中文（它就是本地化的键），另在每个 `Resources/<语言>.lproj/Localizable.strings` 里补译文，见[界面文案与英文](#界面文案与英文)。
5. 原生引擎桥接层的改动，先开 Issue 附上运行时方法签名与能力核验结果，再写代码。
