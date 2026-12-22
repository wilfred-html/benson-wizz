// Service worker: connects to the Benson app through its native messaging host, answers the
// app's requests about the active tab, and passes page work to content.js.
import {
  BridgeError, HOST_NAME, METHODS, PROTOCOL_VERSION, bareHost, browserName, clampInt, clampNumber,
  elementRef, errorResponse, isRootURL, okResponse, parseRequest, safeNavigationURL
} from './lib/protocol.js';
import { cleanHostList, pagePolicy, subframeMayBeListed } from './lib/sites.js';

const RECONNECT_ALARM = 'benson-reconnect';
const status = {
  port: null,
  bensonConnected: false,
  hostMissing: false,
  lastError: '',
  retryMs: 1000,
  incognitoAllowed: false
};
let extraSensitiveHosts = [];
// Maps `tabId:topDocId:remappedId` -> `{ frameId, innerId, innerDocId }` for cross-origin subframe elements.
const subframeRoutes = new Map();
// For the service worker's console in chrome://extensions: `bensonStatus()` shows the connection.
globalThis.bensonStatus = () => ({ ...status, port: status.port ? 'open' : 'closed' });

// ---------------------------------------------------------------- connection

function connect() {
  if (status.port) return;
  let port;
  try {
    port = chrome.runtime.connectNative(HOST_NAME);
  } catch (err) {
    onDisconnect(null, String((err && err.message) || err));
    return;
  }
  status.port = port;
  status.lastError = '';
  port.onMessage.addListener(onNativeMessage);
  port.onDisconnect.addListener(() => {
    const message = (chrome.runtime.lastError && chrome.runtime.lastError.message) || '';
    onDisconnect(port, message);
  });
}

function onDisconnect(port, message) {
  if (port && status.port !== port) return;
  status.port = null;
  status.bensonConnected = false;
  status.lastError = message;
  status.hostMissing = /not found|not installed/i.test(message);
  // Benson is not installed: look again now and then. Otherwise retry soon, then back off.
  const delayMs = status.hostMissing ? 5 * 60 * 1000 : status.retryMs;
  status.retryMs = Math.min(status.retryMs * 2, 60 * 1000);
  chrome.alarms.create(RECONNECT_ALARM, { when: Date.now() + Math.max(delayMs, 30 * 1000) });
  if (!status.hostMissing) setTimeout(connect, delayMs);
}

function onNativeMessage(msg) {
  if (!msg || typeof msg !== 'object') return;
  if (msg.event === 'benson') {
    status.bensonConnected = !!(msg.data && msg.data.connected);
    if (status.bensonConnected) status.retryMs = 1000;
    return;
  }
  if (msg.id === undefined || msg.ok !== undefined) return;
  const id = Number.isSafeInteger(msg.id) ? msg.id : -1;
  handle(msg).then(
    (result) => post(okResponse(id, result)),
    (err) => post(errorResponse(id, err))
  );
}

function post(message) {
  try {
    if (status.port) status.port.postMessage(message);
  } catch (_) {
    // The port closed while the answer was on its way; Benson times the request out.
  }
}

chrome.alarms.onAlarm.addListener((alarm) => {
  if (alarm.name === RECONNECT_ALARM) connect();
});
chrome.runtime.onStartup.addListener(connect);
chrome.runtime.onInstalled.addListener(connect);
chrome.extension.isAllowedIncognitoAccess().then((allowed) => { status.incognitoAllowed = !!allowed; }, () => {});
connect();

// ---------------------------------------------------------------- tabs

async function lastFocusedWindow() {
  try {
    return await chrome.windows.getLastFocused({ windowTypes: ['normal', 'popup'] });
  } catch (_) {
    throw new BridgeError('no_tab', 'No browser window is open.');
  }
}

/** The tab a request is about: `params.tabId`, or the active tab of the last focused window. */
async function targetTab(params) {
  if (params.tabId !== undefined) {
    const tabId = clampInt(params.tabId, 0, Number.MAX_SAFE_INTEGER, -1);
    try {
      const tab = await chrome.tabs.get(tabId);
      const win = await chrome.windows.get(tab.windowId);
      return { tab, win };
    } catch (_) {
      throw new BridgeError('no_tab', 'That tab is closed.');
    }
  }
  const win = await lastFocusedWindow();
  const [tab] = await chrome.tabs.query({ active: true, windowId: win.id });
  if (!tab) throw new BridgeError('no_tab', 'The window has no active tab.');
  return { tab, win };
}

/** Throws unless Benson may read and act on the tab's page. */
function checkPage(tab) {
  // Private windows only show up when the user turned on "Allow in Incognito" for the extension.
  if (tab.incognito && !status.incognitoAllowed) {
    throw new BridgeError('incognito', 'Benson does not act in private windows unless you allow it.');
  }
  const policy = pagePolicy(tab.url || tab.pendingUrl || '', extraSensitiveHosts);
  if (policy === 'restricted_page') throw new BridgeError('restricted_page', 'The browser keeps extensions off this page.');
  if (policy === 'sensitive_site') throw new BridgeError('sensitive_site', 'Benson does not read or act on bank and password manager sites.');
}

function tabInfo(tab) {
  return {
    id: tab.id,
    windowId: tab.windowId,
    index: tab.index,
    url: tab.url || '',
    title: tab.title || '',
    status: tab.status || '',
    incognito: !!tab.incognito
  };
}

function windowInfo(win) {
  return {
    id: win.id,
    focused: !!win.focused,
    state: win.state || 'normal',
    left: win.left,
    top: win.top,
    width: win.width,
    height: win.height,
    type: win.type || 'normal'
  };
}

function isNoReceiver(err) {
  const text = String((err && err.message) || err);
  return /Receiving end does not exist|Could not establish connection/i.test(text);
}

function isNavigationError(err) {
  const text = String((err && err.message) || err);
  return /message port closed|back\/forward cache|frame was removed|tab was closed/i.test(text);
}

function withTimeout(promise, ms, what) {
  let timer;
  return Promise.race([
    promise,
    new Promise((_, reject) => {
      timer = setTimeout(() => reject(new BridgeError('timeout', `${what} took longer than ${ms} ms.`)), ms);
    })
  ]).finally(() => clearTimeout(timer));
}

/** Sends a command to content.js in the requested frame (`frameId` 0 = top frame), injecting it the first time. */
async function toPage(tabId, payload, timeoutMs = 5000, frameId = 0) {
  const send = () => chrome.tabs.sendMessage(tabId, payload, { frameId });
  let reply;
  try {
    reply = await withTimeout(send(), timeoutMs, 'The page');
  } catch (err) {
    if (err instanceof BridgeError) throw err;
    if (isNavigationError(err)) throw new BridgeError('navigated', 'The page changed while Benson was reading it.');
    if (!isNoReceiver(err)) throw new BridgeError('internal', String(err && err.message || err));
    try {
      const target = frameId === 0 ? { tabId, frameIds: [0] } : { tabId, allFrames: true };
      await chrome.scripting.executeScript({ target, files: ['content.js'] });
    } catch (injectErr) {
      throw new BridgeError('restricted_page', 'The browser keeps extensions off this page.');
    }
    try {
      reply = await withTimeout(send(), timeoutMs, 'The page');
    } catch (retryErr) {
      if (retryErr instanceof BridgeError) throw retryErr;
      if (isNavigationError(retryErr)) throw new BridgeError('navigated', 'The page changed while Benson was reading it.');
      throw new BridgeError('internal', String(retryErr && retryErr.message || retryErr));
    }
  }
  if (!reply) throw new BridgeError('internal', 'The page did not answer.');
  if (!reply.ok) throw new BridgeError(reply.error && reply.error.code, reply.error && reply.error.message);
  return reply.result;
}

// ---------------------------------------------------------------- methods

async function hello(params) {
  if (params.sensitiveHosts !== undefined) extraSensitiveHosts = cleanHostList(params.sensitiveHosts);
  status.incognitoAllowed = await chrome.extension.isAllowedIncognitoAccess();
  const data = navigator.userAgentData;
  return {
    protocol: PROTOCOL_VERSION,
    extension: { id: chrome.runtime.id, version: chrome.runtime.getManifest().version },
    browser: { name: browserName(data && data.brands, navigator.userAgent), userAgent: navigator.userAgent },
    incognitoAllowed: status.incognitoAllowed,
    methods: METHODS
  };
}

async function state(params) {
  const { tab, win } = await targetTab(params);
  let usable = 'ok';
  try {
    checkPage(tab);
  } catch (err) {
    usable = err.code || 'internal';
  }
  return { tab: tabInfo(tab), window: windowInfo(win), page: usable };
}

function pruneSubframeRoutesForTab(tabId) {
  const prefix = `${tabId}:`;
  for (const key of subframeRoutes.keys()) {
    if (key.startsWith(prefix)) subframeRoutes.delete(key);
  }
}

async function mergeSubframeSnapshots(tabId, page, maxElements) {
  const meta = Array.isArray(page.opaqueFrameMeta) ? page.opaqueFrameMeta : [];
  if (!meta.length || page.elements.length >= maxElements) return;
  try {
    await chrome.scripting.executeScript({ target: { tabId, allFrames: true }, files: ['content.js'] });
    const remainingCap = Math.max(10, maxElements - page.elements.length);
    const frameResults = await chrome.scripting.executeScript({
      target: { tabId, allFrames: true },
      func: (cap) => {
        if (window === window.top) return null;
        const agent = globalThis.__bensonPageAgent;
        if (!agent || typeof agent.snapshotSubframe !== 'function') return null;
        return agent.snapshotSubframe(cap);
      },
      args: [remainingCap]
    });
    const unmatchedMeta = meta.map((m, idx) => ({ ...m, idx, matched: false }));
    let syntheticSeq = 100000;
    for (const item of frameResults || []) {
      if (!item || item.frameId === 0 || !item.result) continue;
      const sub = item.result;
      if (!sub || !Array.isArray(sub.elements)) continue;
      // Match subframe to its opaque iframe rect by URL first, then viewport size.
      const subURL = String(sub.url || '');
      // A bank or password manager frame (a payment form, say) is never read: it stays an opaque frame.
      if (!subframeMayBeListed(subURL, extraSensitiveHosts)) continue;
      const subW = Math.round((sub.viewport && sub.viewport.width) || 0);
      const subH = Math.round((sub.viewport && sub.viewport.height) || 0);
      let host = unmatchedMeta.find((m) => !m.matched && m.src && subURL && (m.src === subURL || subURL.startsWith(m.src)));
      if (!host && subW > 0 && subH > 0) {
        host = unmatchedMeta.find((m) => !m.matched && Math.abs(m.width - subW) <= 12 && Math.abs(m.height - subH) <= 12);
      }
      if (!host) continue;
      host.matched = true;
      const [offX, offY] = host.rect;
      for (const el of sub.elements) {
        if (page.elements.length >= maxElements) break;
        syntheticSeq += 1;
        const remappedId = `e${syntheticSeq}`;
        subframeRoutes.set(`${tabId}:${page.docId}:${remappedId}`, {
          frameId: item.frameId,
          innerId: el.id,
          innerDocId: sub.docId
        });
        const shifted = {
          ...el,
          id: remappedId,
          rect: [el.rect[0] + offX, el.rect[1] + offY, el.rect[2], el.rect[3]],
          point: el.point ? [el.point[0] + offX, el.point[1] + offY] : undefined
        };
        page.elements.push(shifted);
      }
      if (Array.isArray(sub.secureRects)) {
        for (const sr of sub.secureRects) {
          page.secureRects.push([sr[0] + offX, sr[1] + offY, sr[2], sr[3]]);
        }
      }
      if (Array.isArray(sub.webmcpTools) && sub.webmcpTools.length) {
        page.webmcpTools = (page.webmcpTools || []).concat(sub.webmcpTools);
      }
    }
    // Keep only truly unresolved cross-origin frames in `opaqueFrames`.
    page.opaqueFrames = unmatchedMeta.filter((m) => !m.matched).map((m) => m.rect);
  } catch (_) {
    // Subframe injection can fail on sandboxed frames without hurting the top-frame snapshot.
  }
}

async function snapshot(params) {
  const { tab, win } = await targetTab(params);
  checkPage(tab);
  const maxElements = clampInt(params.maxElements, 1, 400, 150);
  const [zoom, page] = await Promise.all([
    chrome.tabs.getZoom(tab.id).catch(() => 1),
    toPage(tab.id, { cmd: 'snapshot', maxElements }, 4000, 0)
  ]);
  pruneSubframeRoutesForTab(tab.id);
  await mergeSubframeSnapshots(tab.id, page, maxElements);
  delete page.opaqueFrameMeta;
  return { tab: tabInfo(tab), window: windowInfo(win), zoom, ...page };
}

async function act(method, params) {
  const { tab } = await targetTab(params);
  checkPage(tab);
  const payload = { cmd: method };
  let targetFrameId = 0;
  if (method !== 'scroll' || params.id !== undefined) {
    const ref = elementRef(params);
    const route = subframeRoutes.get(`${tab.id}:${ref.docId}:${ref.id}`);
    if (route) {
      targetFrameId = route.frameId;
      payload.id = route.innerId;
      payload.docId = route.innerDocId;
    } else {
      Object.assign(payload, ref);
    }
  }
  switch (method) {
    case 'click':
      payload.count = clampInt(params.count, 1, 2, 1);
      payload.button = params.button === 'right' ? 'right' : 'left';
      break;
    case 'type':
      if (typeof params.text !== 'string') throw new BridgeError('bad_request', 'text must be a string.');
      if (params.text.length > 100000) throw new BridgeError('bad_request', 'That text is too long.');
      payload.text = params.text;
      payload.replace = params.replace !== false;
      break;
    case 'select':
      if (typeof params.option !== 'string') throw new BridgeError('bad_request', 'option must be a string.');
      payload.option = params.option.slice(0, 400);
      break;
    case 'scroll':
      payload.dx = clampNumber(params.dx, -100000, 100000, 0);
      payload.dy = clampNumber(params.dy, -100000, 100000, 0);
      if (params.x !== undefined && params.y !== undefined) {
        payload.x = clampNumber(params.x, -100000, 100000, 0);
        payload.y = clampNumber(params.y, -100000, 100000, 0);
      }
      break;
    default:
      break;
  }
  const result = await toPage(tab.id, payload, 5000, targetFrameId);
  if (method === 'click' && result && result.openURL) {
    const url = safeNavigationURL(result.openURL);
    const opened = await chrome.tabs.create({ url, windowId: tab.windowId, index: tab.index + 1, openerTabId: tab.id, active: true });
    result.openedTabId = opened.id;
  }
  return result;
}

async function readText(params) {
  const { tab } = await targetTab(params);
  checkPage(tab);
  const maxChars = clampInt(params.maxChars, 200, 200000, 8000);
  return toPage(tab.id, { cmd: 'readText', maxChars }, 5000);
}

/** Polls until the tab has loaded (`tabs.onUpdated` can miss the change). True when it did within `ms`. */
async function waitForTabComplete(tabId, ms) {
  const deadline = Date.now() + Math.max(0, ms);
  for (;;) {
    const tab = await chrome.tabs.get(tabId).catch(() => null);
    if (!tab) return false;
    if (tab.status === 'complete') return true;
    if (Date.now() >= deadline) return false;
    await new Promise((r) => setTimeout(r, 50));
  }
}

/** Load complete plus a quiet moment with no new page structure (or `busyMs` of constant change). */
async function waitSettled(params) {
  const timeoutMs = clampInt(params.timeoutMs, 100, 15000, 4000);
  const quietMs = clampInt(params.quietMs, 50, 3000, 300);
  const busyMs = clampInt(params.busyMs, 50, 10000, 1500);
  const started = Date.now();
  const left = () => timeoutMs - (Date.now() - started);
  let { tab } = await targetTab(params);
  const tabId = tab.id;
  while (left() > 0) {
    tab = await chrome.tabs.get(tabId).catch(() => null);
    if (!tab) throw new BridgeError('no_tab', 'That tab is closed.');
    checkPage(tab);
    if (tab.status !== 'complete') {
      await waitForTabComplete(tabId, left());
      continue;
    }
    try {
      const result = await toPage(tabId, { cmd: 'settle', quietMs, busyMs, timeoutMs: Math.max(100, left()) }, left() + 1000);
      return { ...result, waitedMs: Date.now() - started, tabId };
    } catch (err) {
      if (err.code === 'navigated' || err.code === 'internal') continue;
      throw err;
    }
  }
  return { settled: false, waitedMs: Date.now() - started, tabId };
}

async function navigate(params) {
  const url = safeNavigationURL(params.url);
  const { tab } = await targetTab(params);
  await chrome.tabs.update(tab.id, { url });
  return { tabId: tab.id };
}

/**
 * Opens a link: with `reuseHost`, an open tab on the same site is brought forward (and sent to the link
 * unless it is the site's front page and `keepPathIfRoot` is set); otherwise a new tab in the last
 * focused window.
 */
async function openTab(params) {
  const url = safeNavigationURL(params.url);
  const active = params.active !== false;
  if (params.reuseHost) {
    const host = bareHost(url);
    const tabs = await chrome.tabs.query({ windowType: 'normal' });
    const focused = await lastFocusedWindow().catch(() => null);
    const sameSite = tabs.filter((t) => t.url && bareHost(t.url) === host && !t.incognito);
    sameSite.sort((a, b) => {
      const aw = focused && a.windowId === focused.id ? 0 : 1;
      const bw = focused && b.windowId === focused.id ? 0 : 1;
      if (aw !== bw) return aw - bw;
      return (b.lastAccessed || 0) - (a.lastAccessed || 0);
    });
    const match = sameSite[0];
    if (match) {
      const keep = params.keepPathIfRoot !== false && isRootURL(url);
      const navigated = !keep && match.url !== url;
      await chrome.tabs.update(match.id, navigated ? { url, active: true } : { active: true });
      if (params.focusWindow !== false) await chrome.windows.update(match.windowId, { focused: true }).catch(() => {});
      return { tabId: match.id, reused: true, navigated };
    }
  }
  const win = await lastFocusedWindow().catch(() => null);
  const created = await chrome.tabs.create(win ? { url, active, windowId: win.id } : { url, active });
  return { tabId: created.id, reused: false, navigated: true };
}

async function handle(msg) {
  const { method, params } = parseRequest(msg);
  switch (method) {
    case 'hello':
      return hello(params);
    case 'state':
      return state(params);
    case 'snapshot':
      return snapshot(params);
    case 'click':
    case 'type':
    case 'select':
    case 'focus':
    case 'scroll':
    case 'inspect':
      return act(method, params);
    case 'readText':
      return readText(params);
    case 'waitSettled':
      return waitSettled(params);
    case 'navigate':
      return navigate(params);
    case 'openTab':
      return openTab(params);
    default:
      throw new BridgeError('unknown_method', `Unknown method: ${method}`);
  }
}

// ---------------------------------------------------------------- popup

chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (!msg || msg.type !== 'popupStatus' || sender.id !== chrome.runtime.id || sender.tab) return false;
  (async () => {
    let page = 'unknown';
    try {
      const { tab } = await targetTab({});
      checkPage(tab);
      page = 'ok';
    } catch (err) {
      page = err.code || 'internal';
    }
    sendResponse({
      connected: !!status.port && status.bensonConnected,
      hostRunning: !!status.port,
      hostMissing: status.hostMissing,
      page
    });
  })();
  return true;
});
