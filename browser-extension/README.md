# Benson browser extension

The extension lets the Benson app for Mac use web pages through their real buttons, links and fields.
Benson reads the page's controls from the page itself instead of guessing pixels in a screenshot, and
clicks, types, chooses and scrolls through the page, so your mouse pointer never moves. It works in
Chromium browsers: Chrome, Brave, Edge, Arc and Vivaldi.

Everything stays on your Mac. The extension talks only to the Benson app, through a small helper
inside Benson.app, and sends nothing anywhere else.

## Install

The extension needs the Benson app running on the same Mac.

**From the Chrome Web Store** (once it is listed): open the listing in your browser and choose
*Add to Chrome* (or *Add to Brave*, and so on).

**Unpacked, for testing:**

1. Open `chrome://extensions` (Brave: `brave://extensions`, Edge: `edge://extensions`).
2. Turn on **Developer mode**.
3. Choose **Load unpacked** and select the `browser-extension/extension` folder of this repository.
4. The extension shows the id `iaidgpmlahidnbkdeekadogebggpoofd`. Benson only accepts this id and the
   Web Store id, so do not change the `key` in `manifest.json`.
5. Start Benson (or restart it once). At launch it registers its helper with every Chromium browser
   that has a profile folder. Click the extension's toolbar button: it should say
   **Connected to Benson**, and Benson's Settings, Permissions, show **Browser extension: Connected**.

Private (incognito) windows are left alone unless you turn on *Allow in Incognito* for the extension.

## How it works

```
extension (service worker + page script)  <- native messaging (stdio) ->  benson-browser-host
benson-browser-host  <- Unix socket, only your user can open it ->  Benson.app
```

- `extension/background.js` keeps a native messaging port open to the host and answers Benson's
  requests about the active tab of the front window.
- `extension/content.js` is injected into a page the first time Benson asks about it. It lists the
  visible controls (open shadow roots and same-origin frames included) and acts on them with DOM
  events. It never reads or fills password fields, and reports their position only so Benson can
  mask them in screenshots.
- `benson-browser-host` (`Sources/BensonBrowserHost`) is started by the browser. It relays every
  message, unchanged, to the socket at `~/Library/Application Support/Benson/Browser/bridge.sock`
  (folder mode 0700, socket 0600). Benson accepts connections from the same user only, and takes the
  browser's identity from the host's parent process.
- Benson writes the host manifest `com.kenveroworks.benson.browser.json` into each browser's
  `NativeMessagingHosts` folder, for example
  `~/Library/Application Support/BraveSoftware/Brave-Browser/NativeMessagingHosts/`. Its
  `allowed_origins` names only Benson's extension ids.

In Benson, when the extension is connected in the front browser, the page's controls replace the
browser's own accessibility tree for the page in the element list the model sees, and pressing,
typing and choosing go through the page. A page that lists nothing, or that is mostly frames from
other sites (whose controls the extension cannot see), keeps the browser's tree. `read_text`, page loading waits, scrolling and opening links
use it too. Whenever the extension is not connected, a request fails or times out, or the page refuses
(a browser page), Benson uses its usual path. A bank or password manager site is not read or acted on
by either path (see below).

The protocol is in [PROTOCOL.md](PROTOCOL.md).

## Sites it does not touch

The extension refuses to read or act on bank sign-ins and password manager vaults
(`extension/lib/sites.js`), and on pages the browser keeps extensions off (`chrome://` pages, the
Web Store). When it connects, Benson sends the shared site list (`sensitiveSites` in
`Resources/Shared/privacy-apps.json`) plus the sites in the user's Hidden apps and sites list
(`hello`, `sensitiveHosts`); hosts are only ever added. Benson then treats a browser whose front tab is
on one of those sites like a hidden app: no screenshots of it, nothing read or done in it, and a short
line saying Benson doesn't work on that kind of site.

## Tests

```
node --test browser-extension/test/unit/*.test.mjs            # site list and protocol (no browser)
swift test --filter BrowserBridgeTests                         # framing, socket, manifest, the real host binary
BENSON_BROWSER_E2E=1 swift test --filter BrowserExtensionE2ETests
```

The end-to-end test starts Google Chrome headless in a temporary profile, loads the unpacked
extension over the DevTools pipe, installs the host manifest in that profile, serves
`test/e2e/pages` on 127.0.0.1 and drives the page through Benson's bridge: the element list, clicks,
typing, drop-downs, checkboxes, shadow DOM, a same-origin frame, scrolling, a new-tab link, stale ids
after navigation and a refused sensitive site. `BENSON_E2E_BROWSER` points it at another Chromium
binary, and `BENSON_E2E_HOST=build/Benson.app/Contents/Helpers/benson-browser-host` runs it with the
signed host of a built app. It does not work with Brave: Brave only reads host manifests from its default profile folder,
not from a temporary profile, so Brave is checked by hand.

### Manual check in Brave (or any installed browser)

1. Build and start Benson: `zsh scripts/build_app.sh`, then open `build/Benson.app`.
2. Check that Benson wrote
   `~/Library/Application Support/BraveSoftware/Brave-Browser/NativeMessagingHosts/com.kenveroworks.benson.browser.json`
   and that its `path` points into the Benson.app you started.
3. Load the extension unpacked (above). Its toolbar button says **Connected to Benson**.
4. Open `browser-extension/test/e2e/pages/index.html` through a local server, for example
   `python3 -m http.server 8765 --directory browser-extension/test/e2e/pages`, then
   `http://127.0.0.1:8765/`.
5. Ask Benson: "click Say hello". The status line on the page reads `hello clicked trusted=false`
   (a page event, not a real click) and the pointer does not move.
6. Ask Benson: "type Ada in the name field", then "choose Canada as the country", then
   "check subscribe". The page shows `name=Ada`, `country=ca`, `subscribe=true`.
7. Ask Benson: "read this page". It answers from the page text.
8. Open `https://vault.bitwarden.com` and ask Benson to click something: the extension refuses, and
   Benson falls back to its usual path (Privacy Shield rules apply).
9. Quit Benson: the toolbar button says **Waiting for Benson**. Start it again: it reconnects within a
   second or two.

If it does not connect, open the extension's service worker console from `chrome://extensions`
(*Inspect views: service worker*) and run `bensonStatus()`. `hostMissing: true` means the browser did
not find the host manifest; a running host with `bensonConnected: false` means Benson is not running.

## Chrome Web Store

Everything the submission needs is here; the one-time developer account ($5) is yours.

1. Build the upload: `python3 browser-extension/scripts/build_zip.py` (add `--version 1.0.1` for an
   update). It writes `browser-extension/dist/benson-browser-extension-<version>.zip` without the
   `key` field, which the store refuses on a new item.
2. In the [Developer Dashboard](https://chrome.google.com/webstore/devconsole), choose **New item** and
   upload the zip.
3. Fill in the listing from [store/listing.md](store/listing.md): description, category, the
   permission justifications and the data use answers. Upload `extension/icons/icon128.png` as the
   store icon and at least one 1280x800 screenshot (Benson acting on a page, with the extension's
   Connected popup open, works well).
4. Privacy policy URL: the public link to [store/privacy-policy.md](store/privacy-policy.md) in this
   repository.
5. After the first upload the dashboard shows the item id. Benson accepts only ids it knows, so:
   - add it to `BrowserBridgeProtocol.storeExtensionIDs` in
     `Sources/BrowserBridgeKit/BridgeProtocol.swift` and ship a Benson update (the host manifest and
     the host check both read that list);
   - point `BrowserExtensionLinks.getExtension` (`Sources/Jarvis/Browser/BrowserBridge.swift`) at the
     listing, so Settings' **Get the Extension** opens it;
   - optionally, copy the public key from the dashboard's Package tab (**View public key**, on one
     line) into `"key"` in `extension/manifest.json`, so the unpacked build gets the store id too.
     Then the development id can be dropped from Benson in a later release.

Another route, reported to work but not documented by Google: the store derives a new item's id from
a private key placed as `key.pem` at the root of the first uploaded zip. With your own key pair, put
its public key in `"key"`, its id in `developmentExtensionID`, and the private key (never committed) in
the first zip; the store id is then known before review. The private key of the current development
key was not kept.

Updates: raise `version` in `extension/manifest.json`, build the zip and upload it on the item's
Package tab. Microsoft Edge Add-ons takes the same zip if you want an Edge listing as well.
