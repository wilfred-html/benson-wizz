// Which pages Benson may read and act on. Pure, so it runs in the service worker and in Node tests.

// Bank sign-ins and password manager vaults. The extension never reads or acts on these sites
// (subdomains included). Benson can send more hosts in `hello` (`sensitiveHosts`), which are added
// to this list, never removed from it.
export const SENSITIVE_HOSTS = Object.freeze([
  // Password managers
  '1password.com', '1password.ca', '1password.eu',
  'bitwarden.com', 'bitwarden.eu',
  'lastpass.com',
  'dashlane.com',
  'keepersecurity.com', 'keepersecurity.eu',
  'nordpass.com',
  'pass.proton.me',
  'roboform.com',
  'passwords.google.com',
  'vault.zoho.com',
  // Banks, cards and payments
  'chase.com', 'bankofamerica.com', 'wellsfargo.com', 'citi.com', 'citibank.com',
  'capitalone.com', 'usbank.com', 'pnc.com', 'schwab.com', 'fidelity.com', 'vanguard.com',
  'americanexpress.com', 'discover.com', 'ally.com', 'sofi.com', 'chime.com',
  'paypal.com', 'venmo.com', 'wise.com', 'revolut.com', 'monzo.com',
  'barclays.co.uk', 'hsbc.com', 'hsbc.co.uk', 'lloydsbank.com', 'natwest.com', 'santander.co.uk',
  'coinbase.com', 'kraken.com'
]);

// Pages the browser does not let extensions script.
const STORE_HOSTS = Object.freeze(['chromewebstore.google.com', 'microsoftedge.microsoft.com']);

/** Lowercase hostname without a trailing dot, or '' when the URL cannot be parsed. */
export function hostOf(rawURL) {
  try {
    return new URL(rawURL).hostname.toLowerCase().replace(/\.$/, '');
  } catch (_) {
    return '';
  }
}

/** True when `host` is `domain` or one of its subdomains. */
export function hostMatches(host, domain) {
  const h = String(host || '').toLowerCase();
  const d = String(domain || '').toLowerCase().replace(/^\*?\./, '');
  if (!h || !d) return false;
  return h === d || h.endsWith('.' + d);
}

/** Valid extra hosts sent by Benson: plain hostnames, lowercased, at most 500. */
export function cleanHostList(list) {
  if (!Array.isArray(list)) return [];
  const out = [];
  for (const raw of list.slice(0, 500)) {
    if (typeof raw !== 'string') continue;
    const h = raw.trim().toLowerCase().replace(/^\*?\./, '').replace(/\.$/, '');
    if (/^[a-z0-9.-]{1,253}$/.test(h) && h.includes('.')) out.push(h);
  }
  return out;
}

export function isSensitiveHost(host, extraHosts = []) {
  return SENSITIVE_HOSTS.some((d) => hostMatches(host, d)) || extraHosts.some((d) => hostMatches(host, d));
}

/**
 * 'ok' when Benson may read and act on the page, else the error code to answer with:
 * 'restricted_page' (not a web page, or a page the browser keeps scripts out of) or
 * 'sensitive_site' (a bank or password manager).
 */
export function pagePolicy(rawURL, extraHosts = []) {
  let url;
  try {
    url = new URL(rawURL);
  } catch (_) {
    return 'restricted_page';
  }
  if (url.protocol !== 'http:' && url.protocol !== 'https:') return 'restricted_page';
  const host = url.hostname.toLowerCase().replace(/\.$/, '');
  if (STORE_HOSTS.some((d) => hostMatches(host, d))) return 'restricted_page';
  if (host === 'chrome.google.com' && url.pathname.startsWith('/webstore')) return 'restricted_page';
  if (isSensitiveHost(host, extraHosts)) return 'sensitive_site';
  return 'ok';
}

/**
 * True when a frame inside the page may be listed with it: anything but a bank or password manager site (a
 * payment form from one, say). A frame without a web address (about:blank, srcdoc) belongs to its page.
 */
export function subframeMayBeListed(rawURL, extraHosts = []) {
  const raw = String(rawURL || '');
  if (!/^https?:/i.test(raw)) return true;
  return pagePolicy(raw, extraHosts) !== 'sensitive_site';
}
