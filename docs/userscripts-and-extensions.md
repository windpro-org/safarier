# Userscripts (`.user.js`), WebExtensions

Safarier supports **Tampermonkey/Violentmonkey-style userscripts (`.user.js`)** and **native WebKit WebExtensions (MV2/MV3)** per profile, while preserving zero-injection defaults when no scripts or extensions are enabled.

## 1. Userscripts (`.user.js` + `GM_*` Bridge)

### Supported Metadata Headers
Parsed from `// ==UserScript==` ... `// ==/UserScript==`:
- `@name`, `@namespace`, `@version`, `@description`
- `@match`, `@include`, `@exclude`, `@exclude-match`
- `@run-at` (`document-start`, `document-body`, `document-end`, `document-idle`)
- `@grant`, `@noframes`, `@connect`
- `@require`, `@resource`, `@updateURL`, `@downloadURL`

### Where a Script Runs
- `@match` follows the [WebExtensions match patterns](https://developer.mozilla.org/docs/Mozilla/Add-ons/WebExtensions/Match_patterns). `*://*.example.com/*` also matches `example.com`. A pattern without a port matches every port. The path includes the query, never the `#` fragment.
- `@include` and `@exclude` follow [Tampermonkey](https://www.tampermonkey.net/documentation.php#meta:include): `*` in the scheme or host part stays inside that part, `/…/` is a regular expression, and `.tld` stands for a public suffix such as `.com` or `.co.uk`.
- Scripts run on `http` and `https` pages. Local files need a rule that names them (`file:///…`). Other addresses, such as `about:blank`, never match.

### Supported `GM_*` & `GM.*` APIs
- **Persistent KV Storage** (isolated per profile and per script under `userscript-storage/<profileID>/<scriptID>.json`):
  - `GM_getValue`, `GM_setValue`, `GM_deleteValue`, `GM_listValues`
  - `GM_getValues`, `GM_setValues`, `GM_deleteValues`
  - `GM_addValueChangeListener`, `GM_removeValueChangeListener`
  - Promise equivalents: `GM.getValue`, `GM.setValue`, `GM.deleteValue`, `GM.listValues`, `GM.getValues`, `GM.setValues`, `GM.deleteValues`
- **Cross-origin HTTP**: `GM_xmlhttpRequest` / `GM.xmlHttpRequest` (native `URLSession` bridge routed through the profile's fail-closed `ProxyConfiguration` with `allowFailover = false`, supporting `method`, `headers`, `data`, `timeout`, `anonymous`, `cookie`, `overrideMimeType`, `responseType`: `text` / `json` / `arraybuffer` / `blob`, `onload` / `onerror` / `ontimeout` / `onabort` / `onloadstart` / `onreadystatechange` / `onloadend`)
- **Files from the header**: `GM_getResourceText`, `GM_getResourceURL` (a `data:` address)
- **DOM / Browser Helpers**: `GM_addStyle`, `GM_openInTab`, `GM_setClipboard`, `GM_registerMenuCommand`, `GM_unregisterMenuCommand`, `GM_notification`, `GM_download`, `GM_log`, `GM_info`, `unsafeWindow`
- **World Isolation & `@grant` Enforcement**:
  - `@grant none` scripts execute in `.page` so they can directly interact with host page state, without registering or exposing the native `safarierGM` bridge.
  - Privileged userscripts each execute in their own isolated `WKContentWorld` (`com.safarier.userscript.<script ID>`). `unsafeWindow` is that world's `window`, so it does not show the page's own variables; use `@grant none` for that. Page scripts cannot reach that world or `window.webkit.messageHandlers.safarierGM`. Native handlers verify content world, script enablement, `@noframes` main-frame requirement, frame request origin against `@match`/`@include`, and explicit `@grant` declarations.

### Which Hosts a Script May Contact (`@connect`)
`GM_xmlhttpRequest` follows Tampermonkey's rules:
- The host of the page the script runs in is always allowed. On a local address this means the same scheme and port too.
- `@connect example.com` allows that domain and its subdomains. An IP address, `localhost` and `self` (the page's own host) are accepted too. A top-level domain such as `com` allows nothing else.
- For any other host Safarier asks once: **Allow Once**, **Always Allow** or **Deny**. With `@connect *` it also offers **Always Allow All Websites**.
- Decisions belong to one script in one environment. For a local address they cover only one scheme and port. The network button next to the script in the **Userscripts & Extensions** panel lists them; choose one to forget it.
- The first address and every redirect are checked.
- Scripts installed with an earlier version use the `@connect` lines of their stored source, so only hosts they never declared are asked about.

Only `http` and `https` addresses are allowed, for `GM_xmlhttpRequest` and for `GM_openInTab`. Addresses on this Mac and the local network need `@connect` and your approval, see [Local Network Blocking](local-network.md#userscripts). An answer may be up to 64 MB. Requests stop when their page is closed or left, or when the script calls `abort()`. A script can run 16 requests at a time; more wait, and beyond 200 they fail.

Requests carry the environment's Safari user agent and languages. They send the cookies its pages have for that address, and cookies in the answer are stored for the pages. With `anonymous: true` no cookies are sent or stored, not even one given as `cookie`. Scripts do not see `Set-Cookie` headers.

Log lines never contain the query, fragment or credentials of an address.

### Installing, Libraries and Updates
- **From a link**: opening an address that ends in `.user.js` in a tab shows the script's name, version, pages, permissions and source, and offers to install it for this environment or for all of them. **Show Source** opens the file instead. Frames and background requests never trigger this.
- A script with the same name and `@namespace` replaces the installed one and takes over its stored data and website permissions. The question says so.
- **Libraries**: `@require` and `@resource` files are downloaded through the connection of the first environment that needs them, then shared by all environments. The script starts to run once they are there; the panel shows a failed download. A checksum in the address (`#sha256=…`, `#md5=…`) has to match. They need no `@connect`; the question before an installation or update lists the websites they come from. In an environment with a proxy they go through it and fail when it is down, never directly. Files from the local network are refused unless the script itself was installed from the same address and port.
- **Updates**: the download button in the **Userscripts & Extensions** panel checks the scripts enabled in this environment (`@updateURL`, then `@downloadURL`, then the address the script was installed from). For each newer version you see which pages, permissions, websites and libraries change before you apply it. `@downloadURL none` turns this off. Nothing is checked or updated by itself.

Read [Web Extensions](web-extensions.md) for installation, permissions and isolation.
