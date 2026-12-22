// The Benson browser protocol, version 1. See PROTOCOL.md. Pure, so Node tests can import it.

export const PROTOCOL_VERSION = 1;

/** Native messaging host name. Benson installs a manifest with this name for each browser. */
export const HOST_NAME = 'com.kenveroworks.benson.browser';

export const METHODS = Object.freeze([
  'hello', 'state', 'snapshot', 'click', 'type', 'select', 'scroll', 'focus', 'inspect',
  'navigate', 'openTab', 'readText', 'waitSettled'
]);

/** Error codes. The app falls back to its own path for every code except the ones it can act on. */
export const ERROR_CODES = Object.freeze([
  'bad_request', 'unknown_method', 'no_tab', 'restricted_page', 'sensitive_site', 'incognito',
  'stale_element', 'not_visible', 'disabled', 'password_field', 'not_editable', 'not_found',
  'unsupported', 'navigated', 'timeout', 'internal'
]);

export class BridgeError extends Error {
  constructor(code, message) {
    super(message || code);
    this.code = ERROR_CODES.includes(code) ? code : 'internal';
  }
}

/** Checks a request from the app and returns `{id, method, params}`, or throws `BridgeError`. */
export function parseRequest(msg) {
  if (!msg || typeof msg !== 'object' || Array.isArray(msg)) {
    throw new BridgeError('bad_request', 'A request must be a JSON object.');
  }
  if (!Number.isSafeInteger(msg.id) || msg.id < 0) {
    throw new BridgeError('bad_request', 'A request needs a whole-number id.');
  }
  if (msg.v !== undefined && msg.v !== PROTOCOL_VERSION) {
    throw new BridgeError('bad_request', `Protocol version ${msg.v} is not supported.`);
  }
  if (typeof msg.method !== 'string' || !METHODS.includes(msg.method)) {
    throw new BridgeError('unknown_method', `Unknown method: ${String(msg.method).slice(0, 40)}`);
  }
  const params = msg.params === undefined || msg.params === null ? {} : msg.params;
  if (typeof params !== 'object' || Array.isArray(params)) {
    throw new BridgeError('bad_request', 'params must be an object.');
  }
  return { id: msg.id, method: msg.method, params };
}

export function okResponse(id, result) {
  return { v: PROTOCOL_VERSION, id, ok: true, result: result === undefined ? {} : result };
}

export function errorResponse(id, err) {
  const code = err instanceof BridgeError ? err.code : 'internal';
  const message = String((err && err.message) || err || 'Unknown error').slice(0, 500);
  return { v: PROTOCOL_VERSION, id, ok: false, error: { code, message } };
}

export function event(name, data) {
  return { v: PROTOCOL_VERSION, event: name, data: data || {} };
}

/** A whole number inside [min, max], or `fallback` when `value` is not a finite number. */
export function clampInt(value, min, max, fallback) {
  const n = Number(value);
  if (!Number.isFinite(n)) return fallback;
  return Math.min(max, Math.max(min, Math.round(n)));
}

/** A finite number inside [min, max], or `fallback`. */
export function clampNumber(value, min, max, fallback) {
  const n = Number(value);
  if (!Number.isFinite(n)) return fallback;
  return Math.min(max, Math.max(min, n));
}

/** An element reference from a snapshot: `{id, docId}` strings of a sane length. */
export function elementRef(params) {
  const id = params && params.id;
  const docId = params && params.docId;
  if (typeof id !== 'string' || !/^e\d{1,9}$/.test(id)) {
    throw new BridgeError('bad_request', 'id must be an element id from a snapshot.');
  }
  if (typeof docId !== 'string' || docId.length < 8 || docId.length > 64) {
    throw new BridgeError('bad_request', 'docId must come from the same snapshot.');
  }
  return { id, docId };
}

/** Only http(s) URLs without credentials can be opened. Returns the normalized URL string. */
export function safeNavigationURL(raw) {
  if (typeof raw !== 'string' || !raw.trim() || raw.length > 8192) {
    throw new BridgeError('bad_request', 'url must be a non-empty string.');
  }
  const text = raw.trim();
  let url;
  try {
    url = new URL(/^[a-z][a-z0-9+.-]*:/i.test(text) ? text : `https://${text}`);
  } catch (_) {
    throw new BridgeError('bad_request', 'url is not valid.');
  }
  if (url.protocol !== 'http:' && url.protocol !== 'https:') {
    throw new BridgeError('bad_request', 'Only http and https links can be opened.');
  }
  if (url.username || url.password) {
    throw new BridgeError('bad_request', 'Links with a user name or password are not opened.');
  }
  return url.href;
}

/** Host without a leading "www.", for matching an open tab to a link. */
export function bareHost(rawURL) {
  try {
    return new URL(rawURL).hostname.toLowerCase().replace(/^www\./, '');
  } catch (_) {
    return '';
  }
}

/** A link to a site's front page (no path, query or fragment). */
export function isRootURL(rawURL) {
  try {
    const url = new URL(rawURL);
    return (url.pathname === '' || url.pathname === '/') && !url.search && !url.hash;
  } catch (_) {
    return false;
  }
}

/** The browser's name from its user agent brands, for the app's status line. */
export function browserName(brands, userAgent) {
  const list = Array.isArray(brands) ? brands.map((b) => String((b && b.brand) || '')) : [];
  const known = ['Brave', 'Microsoft Edge', 'Opera', 'Vivaldi', 'Arc', 'Google Chrome'];
  for (const name of known) {
    if (list.includes(name)) return name;
  }
  const ua = String(userAgent || '');
  if (/Edg\//.test(ua)) return 'Microsoft Edge';
  if (/Vivaldi\//.test(ua)) return 'Vivaldi';
  if (list.includes('Chromium')) return 'Chromium';
  return 'Chromium';
}
