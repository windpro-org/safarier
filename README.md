<div align="center">
  <img src="docs/assets/logo.svg" width="108" height="108" alt="Safarier Icon" />
  <h1>Safarier</h1>
  <p><strong>The Native Safari Multi-Environment Browser for macOS</strong></p>
  <p>Isolated WebKit profiles with Mac presets, font isolation, per-profile networking and optional MCP sessions.</p>
  <p>
    <a href="https://github.com/Cd1s/safarier/releases/latest"><img src="https://img.shields.io/badge/Release-v1.7.3-0A84FF?style=flat-square" alt="Release v1.7.3" /></a>
    <img src="https://img.shields.io/badge/macOS-14.0%2B-1d1d1f?style=flat-square&logo=apple" alt="macOS 14.0+" />
    <img src="https://img.shields.io/badge/Apple%20Silicon%20%26%20Intel-Universal-34C759?style=flat-square" alt="Universal" />
    <img src="https://img.shields.io/badge/Engine-Native%20Safari-007AFF?style=flat-square&logo=safari" alt="Native Safari" />
    <a href="https://linux.do"><img src="https://img.shields.io/badge/Community-LINUX%20DO-F59E0B?style=flat-square" alt="LINUX DO" /></a>
  </p>
  <p>
    <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a>
  </p>
</div>

<div align="center">
  <img src="docs/assets/hero-en.png" width="100%" alt="Safarier Multi-Environment Manager and Browser" />
</div>

---

## Why Safarier?

Most multi-account or "fingerprint" browsers on the market are built on modified versions of Chrome that try to fake hardware parameters using injected scripts. Modern websites can easily detect those fake scripts.

**Safarier takes a fundamentally different approach:**

- **100% Real macOS Safari Engine**: Every Safarier window runs on Apple's native system `WebKit` engine. To any website, your connection signature, rendering engine, and system behavior are genuinely macOS Safari.
- **Safari Private Browsing Grade Protection**: Uses Apple's native anti-fingerprinting shield to protect Canvas, WebGL, and Audio signatures naturally — zero fake scripts, zero browser extensions required.
- **Complete Account Isolation**: Each environment runs in its own separate process and storage space. Cookies, login sessions, local storage, cache, and proxy routes never cross over between environments.

<div align="center">
  <img src="docs/assets/check-en.png" width="460" alt="Safarier Fingerprint Detection Result (Low Risk)" />
</div>

---

## Download & Install

### Install with Homebrew

This repository doubles as a Homebrew tap — tap it by URL and install:

```sh
brew tap cd1s/safarier https://github.com/Cd1s/safarier
brew install --cask cd1s/safarier/safarier
```

The cask picks the Apple Silicon or Intel build automatically and can be upgraded with `brew upgrade --cask safarier`. Later releases are also picked up by the app's own **About → Check for Updates…**.

### Download the zip

Choose the package for your Mac from [GitHub Releases](https://github.com/Cd1s/safarier/releases/latest) (supports **macOS 14 Sonoma**, **macOS 15 Sequoia**, and later):

| Edition | Recommended For | Download Package |
|---|---|---|
| **Apple Silicon** | Mac with **Apple Silicon** chip | [**`Safarier-v1.7.3-macOS-arm64.zip`**](https://github.com/Cd1s/safarier/releases/latest) |
| **Intel** | Intel-based Mac | [**`Safarier-v1.7.3-macOS-x86_64.zip`**](https://github.com/Cd1s/safarier/releases/latest) |
| **Universal** | Works on both Apple Silicon & Intel Macs | [**`Safarier-v1.7.3-macOS-universal.zip`**](https://github.com/Cd1s/safarier/releases/latest) |

1. Unzip the downloaded file and drag **`Safarier.app`** into your **`Applications`** folder.
2. If macOS prompts that the app cannot be verified on first launch, run this single command in Terminal:
   ```bash
   xattr -dr com.apple.quarantine /Applications/Safarier.app
   ```

The app is ad-hoc signed rather than signed with an Apple Developer ID and notarized, so it is distributed through this repository as a Homebrew tap (via `brew tap` with an explicit URL) instead of the official `homebrew-cask` repository.

---

## What Environments Can Safarier Simulate?

| Capability | What It Does for You |
|---|---|
| **Independent Account Spaces** | Create unlimited **Persistent** spaces (stay logged in forever) or **Temporary Private** spaces (auto-wiped when closed). Press **`⌘D`** to clone any environment in one click. |
| **Find Any Account Instantly** | Press **`⌘F`** in the manager, or **`⌥⌘K`** from any browser window, and type part of a name, note, proxy or URL. Results are ranked, `3` finds *Account 3* before *Account 13*, and Chinese names are found by pinyin or initials (`zfb` finds 支付宝). Press `↩` to open the environment or bring it to the front. |
| **Startup Tab Lists** | Configure multiple URLs per environment, reorder them, and pause individual tabs without deleting them. Enabled tabs open in order in one window with the first tab selected as Home. See [Startup Tabs](docs/startup-tabs.md). |
| **Per-Environment Extensions** | Install Safari-compatible Web Extensions once and enable them per environment (macOS 15.4+). Each environment gets its own extension storage and identity, and extension background requests use that environment's proxy, cookies and fingerprint settings. See [Web Extensions](docs/web-extensions.md). |
| **34 Real Mac Models** | Simulate **MacBook Pro 16" & 14"** (Apple Silicon XDR), **MacBook Air 15" & 13"**, **iMac 24" 4.5K**, **Mac Studio (5K Studio Display)**, **Mac mini (4K Retina)**, and **Mac Pro (6K XDR)** — complete with matching Retina ratio, P3 wide color, and HDR display traits. |
| **Auto Follow-Proxy Region** | Safarier detects the proxy exit region and time zone at launch. Automatic languages follow the effective time zone (for example, en-US for US time zones), including manually configured time zones. Custom languages take priority. Environments with a direct connection can use **Follow Exit IP** instead, which does the same for this Mac's network, such as a system-wide VPN or the system proxy. |
| **Real Mac Font Isolation** | Enabled by default: blocks third-party fonts and filters built-in and downloaded CJK-specific fonts by the effective language. English profiles hide Songti, Hiragino Sans GB, PingFang and their localized aliases, while keeping common fonts and general character fallback. Restart the profile after language, time zone or font changes. |
| **Network** | Choose this Mac, a container network, or a standalone SOCKS5 or HTTP CONNECT proxy for each profile. |
| **Local Network Blocking** | Websites and extensions cannot reach this Mac or your local network, so they cannot scan ports or probe LAN devices. Opening a local address directly still works, and each environment can allow local access. See [Local Network Blocking](docs/local-network.md). |
| **Proxy failure** | Loading stops if the proxy fails. See [coverage and OS limits](docs/proxy-leaks.md). |

## Profiles and networking

Open the app to create, edit and launch a profile. The local route uses this Mac’s settings. Configure standalone proxies in the manager. Passwords stay in Keychain. Container networking requires a deployed network and the controller’s browser image. The temporary instance is created at launch and removed when the profile closes.

---

## Authentic Safari Browsing Experience

<div align="center">
  <img src="docs/assets/browser-en.png" width="100%" alt="Safarier Native Safari Browsing Experience" />
</div>

Safarier is designed to feel right at home for every Mac and Safari user:

- **Unified Safari Toolbar & Smart Address Bar**: Displays the current environment badge, security lock, loading progress, and supports right-click **Paste and Go / Paste and Search**.
- **Complete Safari Right-Click Menu**: Open links, images, videos, or frames in a new tab, background tab, or new window; save pages; inspect elements; or highlight text and **Search with Google directly inside the current environment's proxy** (never jumping out to your system default browser).
- **Seamless Multi-Window & Multi-Tab Workflow**: Native macOS tabs, tab overview grid, and instant **`⌘\`` / `⌘·`** switching across multiple windows and environments.

### Essential Shortcuts

| Action | Shortcut | Action | Shortcut |
|---|---|---|---|
| **New Tab / New Window** | `⌘T` / `⌘N` | **Switch Windows (EN & CN IME)** | `⌘\`` / `⌘·` |
| **Reopen Last Closed Tab** | `⇧⌘T` | **Switch to Tab 1–8 / Last Tab** | `⌘1`–`⌘8` / `⌘9` |
| **Close Tab / Close Other Tabs** | `⌘W` / `⌥⌘W` | **Next / Previous Tab** | `⇧⌘]` / `⇧⌘[` |
| **Focus Address Bar** | `⌘L` | **Show All Tabs Overview** | `⇧⌘\` |
| **Reload / Force Reload** | `⌘R` / `⌥⌘R` | **Zoom Page / Zoom Text Only** | `⌘+` `⌘-` / `⌥⌘+` `⌥⌘-` |
| **Find on Page / Use Selection** | `⌘F` / `⌘E` | **Web Inspector / Page Source** | `⌥⌘I` / `⌥⌘U` |
| **Save Page / Export PDF** | `⌘S` / `⌘P` | **Show Downloads / Open Manager** | `⌥⌘L` / `⌥⌘0` |
| **Switch Environment** (browser and manager) | `⌥⌘K` | **Find Environment** (manager) | `⌘F`, then `↑` `↓` `↩`, `Esc` clears |

---

## MCP sessions

Pass `--safari ~/safari.json` to the MCP client on this Mac or in an Apple container. The controller assigns a standalone proxy to the device profile. You can edit its name, Mac preset and startup tabs. The proxy settings are read-only. See [design and deployment](docs/networks-and-mcp.md).

---

## Contributing

Bug reports, feature requests and pull requests are welcome — please use the issue forms and the PR checklist. Before changing code, read the [Contributing Guide](CONTRIBUTING.md): the core rules (zero JS injection, runtime-verified Native Engine Bridge capabilities with safe fallback, fail-closed proxies), the project layout, and how to verify changes with `swift test` and the Playwright smoke test.

---

## License & Acknowledgments

Safarier uses Swift and Apple WebKit.

- Community & Links: [LINUX DO](https://linux.do)
