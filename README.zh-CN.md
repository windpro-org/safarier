<div align="center">
  <img src="docs/assets/logo.svg" width="108" height="108" alt="Safarier Icon" />
  <h1>Safarier</h1>
  <p><strong>专为 macOS 打造的原生 Safari 多环境指纹浏览器</strong></p>
  <p>支持独立环境、Mac 机型模拟、字体隔离、三种网络出站和 MCP 浏览器会话。</p>
  <p>
    <a href="https://github.com/Cd1s/safarier/releases/latest"><img src="https://img.shields.io/badge/Release-v1.7.3-0A84FF?style=flat-square" alt="Release v1.7.3" /></a>
    <img src="https://img.shields.io/badge/macOS-14.0%2B-1d1d1f?style=flat-square&logo=apple" alt="macOS 14.0+" />
    <img src="https://img.shields.io/badge/Apple%20Silicon%20%26%20Intel-Universal-34C759?style=flat-square" alt="Universal" />
    <img src="https://img.shields.io/badge/Engine-Native%20Safari-007AFF?style=flat-square&logo=safari" alt="Native Safari" />
    <a href="https://linux.do"><img src="https://img.shields.io/badge/Community-LINUX%20DO-F59E0B?style=flat-square" alt="LINUX DO" /></a>
  </p>
  <p>
    <a href="README.md">English</a> · <strong>简体中文</strong>
  </p>
</div>

<div align="center">
  <img src="docs/assets/hero-zh.png" width="100%" alt="Safarier 多环境管理器与浏览窗口预览" />
</div>

---

## 为什么选择 Safarier？

市面上绝大多数指纹浏览器都是基于 Chromium 魔改，靠往网页里注入脚本来伪造硬件信息，极易被风控系统识破“篡改痕迹”。

**Safarier 走的是完全不同的原生路线：**

- **100% 真 macOS Safari 内核**：直接调用苹果系统原生 `WebKit` 渲染引擎。在任何网站看来，你的网络握手、渲染管线、系统特征就是一台真实的 Mac Safari。
- **Safari 无痕级原生隐私护盾**：默认开启苹果原生的反指纹保护，对 Canvas、WebGL、Audio 采样按会话自然加噪，不注入一行篡改代码，天然融入真实 Mac 用户群。
- **多账号彻底物理隔离**：每个环境都在独立进程与专属沙盒中运行，Cookie、登录状态、本地缓存、代理通道彼此完全隔离，互不串号。

<div align="center">
  <img src="docs/assets/check-zh.png" width="460" alt="Safarier 实测风控检测结果（低风险）" />
</div>

---

## 下载与安装

### 用 Homebrew 安装

本仓库自身就是 Homebrew tap——用显式 URL tap 后即可安装：

```sh
brew tap cd1s/safarier https://github.com/Cd1s/safarier
brew install --cask cd1s/safarier/safarier
```

Cask 会自动选择 Apple Silicon 或 Intel 版本，后续用 `brew upgrade --cask safarier` 升级；应用自带的 **关于 → 检查更新…** 也能收到新版本。

### 下载安装包

前往 [Releases 页面](https://github.com/Cd1s/safarier/releases/latest) 下载适合你 Mac 的版本（支持 **macOS 14 Sonoma**、**macOS 15 Sequoia** 及以上系统）：

| 版本 | 适用电脑 | 下载安装包 |
|---|---|---|
| **Apple Silicon 版** | 搭载 **Apple Silicon** 芯片的 Mac | [**`Safarier-v1.7.3-macOS-arm64.zip`**](https://github.com/Cd1s/safarier/releases/latest) |
| **Intel 版** | 搭载 **Intel** 处理器的 Mac | [**`Safarier-v1.7.3-macOS-x86_64.zip`**](https://github.com/Cd1s/safarier/releases/latest) |
| **Universal 通用版** | 双架构合一（Apple Silicon 与 Intel 通用） | [**`Safarier-v1.7.3-macOS-universal.zip`**](https://github.com/Cd1s/safarier/releases/latest) |

1. 解压下载的压缩包，将 **`Safarier.app`** 拖入「**应用程序**」（`/Applications`）文件夹。
2. 首次打开如果系统弹出安全提示，在「终端」粘贴运行这一行命令即可正常打开：
   ```bash
   xattr -dr com.apple.quarantine /Applications/Safarier.app
   ```

应用只有 ad-hoc 签名，没有 Apple Developer ID 签名和公证，所以不放进官方 `homebrew-cask` 仓库，而是把本仓库当作 Homebrew tap 分发（`brew tap` 支持显式 URL）。

---

## Safarier 能为你模拟什么环境？

| 核心能力 | 实际效果与优势 |
|---|---|
| **多环境隔离与一键复制** | 支持 **持久环境**（长期保持账号登录态）与 **临时无痕环境**（关窗即焚）。支持右键或按 **`⌘D`** 一键复制环境配置，秒开新沙盒。 |
| **秒找账号** | 在管理器按 **`⌘F`**，或在任意浏览窗口按 **`⌥⌘K`**，输入名称、备注、代理或网址的一部分即可。结果按相关度排序，输入 `3` 时「账号 3」排在「账号 13」前面；中文名支持全拼和首字母（`zfb` 找到支付宝）。按 `↩` 直接打开环境，已在运行就切到前台。 |
| **启动页签列表** | 每个环境可配置多个网址、调整顺序，并逐项暂停自动打开；启动时在同一窗口按顺序打开已启用项，并将首个启用项作为主页。详见[启动页签说明](docs/startup-tabs.md)。 |
| **按环境启用扩展** | 安装一次 Safari 兼容的网页扩展，按环境分别启用（需 macOS 15.4 及以上）。每个环境的扩展数据和身份相互独立，扩展后台请求使用该环境的代理、Cookie 和指纹设置。详见[网页扩展说明](docs/web-extensions.md)。 |
| **34 款真实 Mac 机型模拟** | 内置 **MacBook Pro 16" & 14"**（Apple Silicon XDR）、**MacBook Air 15" & 13"**、**iMac 24" 4.5K**、**Mac Studio（搭配 5K Studio Display）**、**Mac mini（4K Retina）**、**Mac Pro（搭配 6K Pro Display XDR）** 真实预设，自动对齐视口比例、Retina 像素比、P3 广色域与 HDR 屏幕特性。 |
| **语言与时区自动跟随代理** | 开启「**跟随代理**」后，启动时自动识别出口地区与时区；语言默认按生效时区匹配（如美国时区使用 en-US）。仅手动配置时区也会同步语言，自定义语言优先。直连环境可选「**跟随出口 IP**」，按这台 Mac 当前网络（如系统级 VPN、系统代理）的出口匹配。 |
| **真机级系统字体隔离** | 默认开启：屏蔽第三方字体，并按生效语言过滤内置及下载的中日韩专用字体；英文环境隐藏宋体、冬青黑体、苹方及其本地化别名，保留常用字体和通用字符回退。修改语言、时区或字体设置后需重启环境。 |
| **出站方式** | 为每个环境选择本机网络、容器网络或独立的 SOCKS5 / HTTP CONNECT 代理。 |
| **本地网络拦截** | 网站和扩展不能访问本机和局域网地址，无法扫描端口、探测局域网设备；直接打开局域网地址不受影响，也可以按环境允许访问。详见[本地网络拦截说明](docs/local-network.md)。 |
| **代理失效保护** | 代理不可用时停止加载。有关系统边界，见[网络验证](docs/proxy-leaks.md)。 |

## 环境与网络

直接打开应用即可创建、编辑和启动普通环境。本机网络采用系统设置。独立代理在管理器中配置，密码保存到钥匙串。容器网络需要本机已有控制器的浏览器镜像和已部署的容器网络。浏览器启动时创建临时实例，关闭后回收。

---

## 深度还原真 Safari 浏览体验

<div align="center">
  <img src="docs/assets/browser-zh.png" width="100%" alt="Safarier 原生 Safari 浏览体验与右键菜单" />
</div>

Safarier 完整还原了你在 Mac 上最顺手的 Safari 操作习惯：

- **统一工具栏与智能地址栏**：左侧显示当前环境标识，居中地址栏支持安全锁展示、加载进度条，右键支持一键「**粘贴并前往 / 粘贴并搜索**」。
- **完整 Safari 右键菜单**：支持在新标签页、后台标签页或新窗口打开链接/图片/视频；选中文字点击「**用 Google 搜索**」会直接在**当前环境的代理与新标签页**中打开，绝不跳出到系统默认浏览器。
- **多窗口与多标签丝滑切换**：支持 macOS 原生标签栏、标签拖拽合并、标签概览网格，以及按 **`⌘\`` / `⌘·`**（兼容中英文输入法）在多个窗口与不同环境之间一键切换。

### 常用快捷键速查

| 功能 | 快捷键 | 功能 | 快捷键 |
|---|---|---|---|
| **新建标签页 / 新建窗口** | `⌘T` / `⌘N` | **循环切换窗口（支持中文输入法）** | `⌘\`` / `⌘·` |
| **恢复刚关闭的标签页** | `⇧⌘T` | **切换到第 1–8 个 / 最后一个标签** | `⌘1`–`⌘8` / `⌘9` |
| **关闭标签页 / 关闭其他标签页** | `⌘W` / `⌥⌘W` | **下一个 / 上一个标签页** | `⇧⌘]` / `⇧⌘[` |
| **聚焦地址栏** | `⌘L` | **显示所有标签页概览** | `⇧⌘\` |
| **重新载入 / 忽略缓存刷新** | `⌘R` / `⌥⌘R` | **缩放页面 / 仅缩放文字** | `⌘+` `⌘-` / `⌥⌘+` `⌥⌘-` |
| **页内查找 / 用所选内容查找** | `⌘F` / `⌘E` | **网页检查器 / 显示页面源代码** | `⌥⌘I` / `⌥⌘U` |
| **存储页面为 / 打印与导出 PDF** | `⌘S` / `⌘P` | **查看下载项 / 打开环境管理器** | `⌥⌘L` / `⌥⌘0` |
| **快速切换环境**（浏览器与管理器） | `⌥⌘K` | **查找环境**（管理器） | `⌘F`，再按 `↑` `↓` `↩`，`Esc` 清空 |

---

## MCP 接入

宿主或 Apple 容器上的 MCP 客户端可传入 `--safari ~/safari.json`。控制器为设备分配一个独立代理环境，代理设置只读，名称、机型和启动页可以编辑。详见[设计与部署](docs/networks-and-mcp.md)。

---

## 参与贡献与开发手册

欢迎提交问题反馈、功能建议和 Pull Request，请使用仓库里的 Issue 表单和 PR 检查清单。改代码之前请先读 [开发手册](CONTRIBUTING.zh-CN.md)：核心红线（零 JS 注入、原生引擎桥接层先做运行时方法签名与能力核验并能安全降级、代理 Fail-Closed）、代码结构，以及怎么用 `swift test` 和 Playwright 冒烟测试 验证改动。

---

## 开源声明与友链

Safarier 基于 Swift 和 Apple WebKit 构建。

- 社区与友链：[LINUX DO](https://linux.do)
