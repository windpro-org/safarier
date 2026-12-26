# Contributing to Safarier

**English** · [简体中文](CONTRIBUTING.zh-CN.md)

Thanks for helping. Safarier is a multi-environment browser built on the real macOS Safari engine, so every change has to keep it indistinguishable from Safari. Please read the three principles below before writing code.

## 1. Core Principles

### Native Safari consistency — zero JS injection

Every environment trait comes from system WebKit and process-level settings, never from scripts that fake values:

| Trait | How Safarier does it |
|---|---|
| User agent, Safari-only APIs | `applicationNameForUserAgent`, WebKit preferences |
| Language | process-level `-AppleLanguages` (the Runner relaunches itself when following the proxy) |
| Time zone | Native Engine Bridge time-zone configuration + `TZ` |
| P3 / HDR screen, devicePixelRatio | Native Engine Bridge screen capability and pixel-ratio configuration |
| Font isolation | Native Engine Bridge font allowlist and Safari-compatible font policy |
| Canvas / WebGL / Audio noise | Safari Advanced Fingerprinting Protection |

- Never add a `WKUserScript` or anything else that changes the DOM, prototypes or `navigator` values.
- Read-only evaluation in an isolated content world (`WKContentWorld.defaultClient`) is allowed only for user-initiated actions (search the selection, Save As). Pages cannot see it.
- The package smoke test uses a private diagnostic page. Only explicit Playwright commands in an authorized MCP session may automate page interactions. Do not install any persistent automation script.

### Native Engine Bridge: runtime signature & capability verification

Capabilities that require runtime lookup belong in the Native Engine Bridge (`SafarierObjCSupport`) and must:

1. **Verify runtime signatures and capabilities first.** Check method availability, type encodings and the ABI on each supported macOS / WebKit version. Use runtime signature checks and record capability results in the PR.
2. **Be called through `SafarierObjCSupport` only.** It checks `respondsToSelector:` and the type encoding, calls inside `@try`, and returns a status instead of crashing. Read the value back after writing it.
3. **Degrade safely.** Unknown macOS / WebKit versions must report `unavailable` or `degraded` and keep public behavior. Version-gated features such as `fontlist` keep an explicit allowlist of verified WebKit versions.

### Proxy fail-closed and credential safety

- Use `ProxyConfigurationBuilder` with `allowFailover = false` for each proxy. Stop launch or loading if the relay or controller endpoint is unavailable.
- Keep proxy passwords in Keychain and out of arguments, logs and error messages.
- Tests and docs use `example.com` / `.invalid` hosts and RFC 5737 / 3849 addresses, never real nodes.

## 2. Project Structure

| Module | Responsibility |
|---|---|
| `SafarierCore` | Profiles, proxies, locks and storage |
| `SafarierNetwork` | Container lifecycle, proxy checks and exit region |
| `SafarierWebKit` | `WKWebViewConfiguration` assembly: data stores, proxy, public privacy settings, `SPIPrivacyAdapter`, device and display simulation, font allowlist planner. |
| `SafarierObjCSupport` | Native Engine Bridge: the boundary for selector and type checks, `@try`, swizzles, C-API bridges. |
| `Safarier` | SwiftUI manager, Runner, browser windows and Playwright channels |

Runtime data lives in `~/Library/Application Support/Safarier/`. Set `SAFARIER_HOME` to use a scratch directory while testing:

| Path | Contents |
|---|---|
| `profiles.json`, `proxies.json` | Profiles and standalone proxies |
| `logs/<PROFILE_ID>.log` | Runner log: `[capability]`, `[spi]`, `[geo]`, `[load-error]` lines |
| `locks/` | Profile locks |

Common changes and where they go:

- **New device preset**: `MacDeviceModel.presets` plus `MacDeviceModelTests` (viewport in points, scale, P3 / HDR, EDR headroom).
- **New WebKit capability**: an `SPIFeatures` token, a branch in `SPIPrivacyAdapter` reporting a `CapabilityState`, and tests with injected bridges (see `FontAllowlistAdapterTests`).

### Localization

The UI ships in Simplified Chinese, English, Russian and Turkish. Chinese source literals are the keys; the translations live in `Resources/<language>.lproj/Localizable.strings`, so adding a translation never touches the views:

- SwiftUI initializers that take a `LocalizedStringKey` (`Text`, `Button`, `Label`, `Section`, `Toggle`, `Picker`, `.help`) localize a plain literal automatically. Leave those literals alone.
- Anything that becomes a `String` — return values, `NSMenuItem`/`NSButton`/`NSAlert` text, window titles, interpolated text — goes through `L10n.text("中文", args…)`. Interpolated keys use `%@` / `%lld` / `%lf` instead of `\(…)`.
- `Resources/zh-Hans.lproj` is generated at build time by `scripts/make-zh-strings.swift` from the English table (the development region is zh-Hans), so do not add it to the repository.
- Add an entry to **every** table (`en`, `ru`, `tr`) for every new user-facing string, next to related ones. A missing entry shows up in Chinese. `LocalizationCoverageTests` fails when a table lacks a key the English one has, has one it lacks, defines a key twice, leaves a value empty or changes a placeholder, and when the generated Chinese table drifts.
- The manager has an in-app language switch (app menu → **Language** → Follow System / English / 简体中文). The submenu is built from the installed `.lproj` tables, so adding a language adds an entry automatically. The choice persists in `UserDefaults` and relaunches with `-AppleLanguages`, because macOS resolves bundle localization only at process start. Browser windows keep following each profile's language.

## 3. How to Build & Verify

Use macOS 14+ and a recent version of Xcode.

### Launch the development UI

```sh
scripts/dev.sh
```

Quit the development process and rerun after source changes. This entry point explicitly passes the selected macOS SDK path and version, then verifies the executable before launching; the minimum OS stays macOS 14. Some SwiftBuild versions incorrectly record the deployment target as the SDK version, so plain `swift run Safarier` may show legacy system styling even with updated sources. Liquid Glass requires macOS 26+ and a build using an Xcode 26+ SDK. The script honors `SAFARIER_HOME` for isolated data.

### Unit tests

```sh
swift test
```

Tests use real WebKit. Verify [controller sessions](docs/networks-and-mcp.md) for network or automation changes.

### Package the app

```sh
SAFARIER_ARCH=universal scripts/build-app.sh    # universal | arm64 | x86_64 → dist/Safarier.app
```

`SAFARIER_VERSION` overrides the version and `SAFARIER_ICON_STYLE` picks the icon (`meridian`, `prism`, `titanium`, `shield`). The app is ad-hoc signed. Check it with `codesign --verify --deep --strict dist/Safarier.app` and `lipo -archs`.

CI runs Swift tests on macOS. Use `scripts/smoke-test-package.py` to verify an archive.

### Update the Homebrew Cask

This repository doubles as a Homebrew tap: `Casks/safarier.rb` sits at the repo root, and users install via an explicit URL (`brew tap cd1s/safarier https://github.com/Cd1s/safarier` → `brew install --cask cd1s/safarier/safarier`).

After a release, the cask is updated automatically by GitHub Actions (`.github/workflows/update-cask.yml` listens for `release: published`, runs `scripts/update-cask.sh`, and pushes to main; on failure it retries once after 60 seconds, and if that still fails re-run the workflow in Actions or run the same script locally as a fallback, or hand-edit `version` and the two `sha256` lines — three lines in total):

```sh
scripts/update-cask.sh              # latest release
scripts/update-cask.sh v1.2.5       # a specific tag
```

The script reads checksums from the release's published `*.zip.sha256` assets; it fails instead of writing a half-updated file when a zip or its sha256 asset is missing. Commit the change together with the release — the upstream PR carries it. `brew tap` clones committed content, so the cask only takes effect for tap users once committed; verify after pushing with the two install commands above.

The app is not signed with an Apple Developer ID or notarized, which the official `homebrew-cask` repository rejects (signing audit plus repository age requirements), so it ships with this repository acting as the tap. Do **not** add a postflight that strips `com.apple.quarantine`: Homebrew treats a download without quarantine as trusted, which removes the user's first-launch confirmation. Users approve the app through System Settings → Privacy & Security like any other unsigned download.

Because the app downloads and replaces itself, the Cask sets `auto_updates true`; both `brew upgrade --cask` and the in-app **Check for Updates…** work.

If upstream later creates a dedicated tap repository (e.g. `Cd1s/homebrew-safarier`), move `Casks/safarier.rb` there as-is and the install shortens to a single `brew install --cask cd1s/safarier/safarier` (shorthand auto-tap).

## 4. Submitting Issues & PRs

**Issues**: use the Bug report or Feature request form. Include the macOS version, chip, outbound type, device model and language / time-zone settings. Redact everything sensitive: no passwords or real IPs.

**Pull requests**:

1. Keep each PR focused on one problem, and add or update tests for every behavior you change.
2. Fill in the PR checklist: no page scripts, runtime signatures and capabilities verified with safe fallback, proxy still fail-closed, no secrets in arguments or logs.
3. Paste the end of your `swift test` output. For simulation or proxy changes, also attach a manual check.
4. Follow the surrounding code style. Comments explain *why* in plain words. User-facing strings stay in Chinese in the source (they are the localization keys) and get an entry in each `Resources/<language>.lproj/Localizable.strings`; see [Localization](#localization).
5. Changes to the Native Engine Bridge need an issue with runtime signature and capability verification results first.
