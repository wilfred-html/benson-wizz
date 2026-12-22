# Benson browser protocol, version 1

The extension and a Benson app (the Mac app today; a Safari, Windows or Linux host can reuse the same
messages) exchange JSON objects. Nothing in the protocol is specific to macOS.

## Transport

- **Extension to host:** Chrome native messaging. Each message is UTF-8 JSON preceded by its length as
  a 32-bit unsigned integer in native byte order (little-endian on every current platform). The
  browser takes at most 1 MB per message from the host.
- **Host to app:** the same framing over a local channel only the user can open. On macOS that is the
  Unix socket `~/Library/Application Support/Benson/Browser/bridge.sock` (folder 0700, socket 0600);
  `BENSON_BROWSER_SOCKET` overrides it for tests. A Windows host would use a named pipe with a user-only
  ACL, a Linux host a Unix socket under `$XDG_RUNTIME_DIR`.
- The host forwards frames unchanged in both directions. It adds two messages of its own:
  - to the app, first on every connection: `{"v":1,"event":"host","data":{"name","version","origin","browserPID","pid"}}`
    (`origin` is the `chrome-extension://<id>/` argument the browser started the host with);
  - to the extension, whenever the app connects or goes away: `{"v":1,"event":"benson","data":{"connected":true}}`.
- The app checks the peer (same user), takes the browser from the host's parent process, and drops a
  connection whose origin is not one of Benson's extension ids.

## Messages

Requests go from the app to the extension; answers come back with the same `id`.

```
{"v":1, "id":7, "method":"snapshot", "params":{"maxElements":120}}
{"v":1, "id":7, "ok":true, "result":{...}}
{"v":1, "id":7, "ok":false, "error":{"code":"sensitive_site", "message":"..."}}
```

`v` is 1. Unknown methods answer `unknown_method`; unknown fields are ignored, so either side can add
optional fields without a new version.

Requests about a page act on the active tab of the browser's last focused window, or on `tabId` when
given. Element actions name an element by the `id` and `docId` of the snapshot it came from; a page that
has been replaced since answers `stale_element`.

| Method | Params | Result |
| --- | --- | --- |
| `hello` | `app`, `appVersion`, `protocol`, `sensitiveHosts?` (hosts to refuse, added to the built-in list) | `protocol`, `extension {id, version}`, `browser {name, userAgent}`, `incognitoAllowed`, `methods` |
| `state` | `tabId?` | `tab`, `window`, `page` ("ok" or the error code a page request would get) |
| `snapshot` | `tabId?`, `maxElements` (1 to 400) | `tab`, `window`, `zoom`, `docId`, `url`, `title`, `readyState`, `viewport`, `elements`, `secureRects`, `opaqueFrames`, `truncated`, `ms` |
| `click` | `tabId`, `id`, `docId`, `count?` (1 or 2), `button?` ("left", "right") | `point`, `value?` (a toggle's new state), `openedTabId?` |
| `type` | `tabId`, `id`, `docId`, `text`, `replace?` (default true) | `length`, `matches`; for a drop-down `selected`; for a checkbox `value` |
| `select` | `tabId`, `id`, `docId`, `option` (label or value, case-insensitive, prefix allowed) | `selected` |
| `focus` | `tabId`, `id`, `docId` | `focused` |
| `scroll` | `tabId?`, `id?` + `docId?`, or `x`/`y` (viewport CSS px), `dx`, `dy` (CSS px, positive is right/down) | `moved` |
| `inspect` | `tabId`, `id`, `docId` | `role`, `value`, `disabled`, `expanded`, `selected`, `focused` |
| `readText` | `tabId?`, `maxChars` (200 to 200000) | `text`, `truncated`, `title`, `url` |
| `waitSettled` | `tabId?`, `timeoutMs`, `quietMs?` (300), `busyMs?` (1500) | `settled` (loaded, then no new page structure for `quietMs`, or still changing `busyMs` after load), `quiet`, `readyState`, `waitedMs`, `tabId` |
| `navigate` | `tabId?`, `url` (http or https only) | `tabId` |
| `openTab` | `url`, `active?`, `reuseHost?`, `keepPathIfRoot?`, `focusWindow?` | `tabId`, `reused`, `navigated` |

`type` on a `<select>` chooses the option; on a checkbox it takes "on" or "off". A click on a link with
a `target` opens it with the browser's tab API, since a page event cannot get past the pop-up blocker.

### Elements

```
{"id":"e12", "role":"button", "name":"Sign in", "rect":[x, y, w, h], "point":[x, y],
 "value":"...", "disabled":true, "expanded":false, "selected":true, "focused":true,
 "multiline":true, "options":["..."], "generic":true}
```

- `role` follows ARIA: `button`, `link`, `checkbox`, `radio`, `switch`, `tab`, `menuitem`, `option`,
  `combobox`, `textbox`, `searchbox`, `slider`, `spinbutton`, `treeitem`, `gridcell`, `listbox`. A
  `<select>` has `options`. `generic` marks a control found by its pointer cursor or click handler.
- `rect` and `point` are CSS pixels of the top-level viewport, clipped to it, with same-origin frames
  offset into it. `point` is a spot inside the element that a real click would reach (it is not
  covered).
- Only visible, uncovered controls are listed. Password fields (and one-time codes, card security
  codes) are never listed and their contents are never read; their rects are in `secureRects`, for
  masking screenshots.

### Positions on screen

The extension cannot know where its viewport is on screen, so the app converts:
`screen = webAreaOrigin + (css - visualViewportOffset) * zoom * pinchScale`, where `zoom` comes from the
snapshot, `viewport.vvScale`, `vvLeft` and `vvTop` describe pinch zoom, and the web area is the
platform's accessibility element for the page (`AXWebArea` on macOS, `Document` in UI Automation). The
Mac app uses the web area whose size matches `viewport.width x height` at that zoom, and the usual path
when none does. `window` (`left`, `top`, `width`, `height`, screen DIPs) tells the app which window the
extension is describing.

## Errors

| Code | Meaning | App |
| --- | --- | --- |
| `restricted_page` | not a web page, or one the browser keeps extensions off | own path |
| `sensitive_site` | a bank or password manager site | report; the app hides that browser like a hidden app |
| `incognito` | a private window the extension may not use | own path |
| `no_tab` | no window or tab | own path |
| `unsupported` | needs a real click (a file picker, a native drop-down) | own path |
| `timeout`, `internal`, `bad_request`, `unknown_method` | | own path |
| `stale_element`, `navigated` | the page changed since the snapshot | report, look again |
| `not_visible` | covered or off screen | report |
| `disabled`, `not_editable`, `password_field` | | report |
| `not_found` | no such option (the message lists the options) | report |
