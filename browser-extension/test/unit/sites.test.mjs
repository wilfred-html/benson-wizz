// node --test browser-extension/test/unit
import assert from 'node:assert/strict';
import test from 'node:test';
import { SENSITIVE_HOSTS, cleanHostList, hostMatches, hostOf, isSensitiveHost, pagePolicy, subframeMayBeListed } from '../../extension/lib/sites.js';

test('ordinary web pages are allowed', () => {
  assert.equal(pagePolicy('https://www.youtube.com/watch?v=1'), 'ok');
  assert.equal(pagePolicy('http://127.0.0.1:8080/index.html'), 'ok');
  assert.equal(pagePolicy('https://chromewebstore.google.com.example.org/'), 'ok');
});

test('pages the browser keeps extensions off are restricted', () => {
  for (const url of [
    'chrome://settings', 'brave://rewards', 'edge://flags', 'about:blank', 'file:///Users/me/a.html',
    'chrome-extension://abc/page.html', 'view-source:https://example.com', 'data:text/html,hi', 'javascript:alert(1)',
    'https://chromewebstore.google.com/detail/x', 'https://chrome.google.com/webstore/detail/x',
    'https://microsoftedge.microsoft.com/addons/detail/x', 'not a url', ''
  ]) {
    assert.equal(pagePolicy(url), 'restricted_page', url);
  }
  assert.equal(pagePolicy('https://chrome.google.com/search'), 'ok');
});

test('bank and password manager sites are refused, subdomains included', () => {
  for (const url of [
    'https://my.1password.com/vaults', 'https://vault.bitwarden.com/#/vault', 'https://lastpass.com/?ac=1',
    'https://secure.chase.com/web/auth', 'https://www.paypal.com/signin', 'https://online.citi.com/',
    'https://pass.proton.me/', 'https://passwords.google.com/', 'https://WWW.ChAsE.CoM./'
  ]) {
    assert.equal(pagePolicy(url), 'sensitive_site', url);
  }
});

test('look-alike hosts are not mistaken for the real site', () => {
  assert.equal(pagePolicy('https://notchase.com/'), 'ok');
  assert.equal(pagePolicy('https://chase.com.evil.example/'), 'ok');
  assert.equal(pagePolicy('https://proton.me/mail'), 'ok', 'only Proton Pass is on the list');
  assert.equal(hostMatches('chase.com', 'chase.com'), true);
  assert.equal(hostMatches('a.b.chase.com', 'chase.com'), true);
  assert.equal(hostMatches('xchase.com', 'chase.com'), false);
  assert.equal(hostMatches('', 'chase.com'), false);
});

test('extra hosts from the app add to the list and are cleaned', () => {
  const extra = cleanHostList(['Bank.Example.', '*.vault.test', 'no spaces allowed', 42, 'localhost', 'a'.repeat(300)]);
  assert.deepEqual(extra, ['bank.example', 'vault.test']);
  assert.equal(pagePolicy('https://login.bank.example/', extra), 'sensitive_site');
  assert.equal(isSensitiveHost('x.vault.test', extra), true);
  assert.equal(pagePolicy('https://login.bank.example/'), 'ok');
  assert.deepEqual(cleanHostList('nope'), []);
});

test('the built-in list holds plain lowercase hosts', () => {
  assert.ok(SENSITIVE_HOSTS.length >= 20);
  for (const host of SENSITIVE_HOSTS) {
    assert.match(host, /^[a-z0-9.-]+\.[a-z]{2,}$/, host);
    assert.deepEqual(cleanHostList([host]), [host]);
  }
  assert.equal(new Set(SENSITIVE_HOSTS).size, SENSITIVE_HOSTS.length, 'no duplicates');
  assert.equal(hostOf('https://Example.COM./x'), 'example.com');
  assert.equal(hostOf('nope'), '');
});

test('a bank or password manager frame inside another page is never listed', () => {
  const bank = SENSITIVE_HOSTS[0];
  assert.equal(subframeMayBeListed(`https://${bank}/embed/pay`), false);
  assert.equal(subframeMayBeListed('https://login.bank.example/widget', ['bank.example']), false);
  assert.equal(subframeMayBeListed('https://www.youtube.com/embed/abc'), true);
  assert.equal(subframeMayBeListed('about:blank'), true, 'a frame without its own address belongs to its page');
  assert.equal(subframeMayBeListed(''), true);
});

