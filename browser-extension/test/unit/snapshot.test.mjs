// node --test browser-extension/test/unit
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import vm from 'node:vm';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const contentSource = fs.readFileSync(path.join(__dirname, '../../extension/content.js'), 'utf8');

class MockElement {
  constructor(tag, attrs = {}, opts = {}) {
    this.nodeType = 1;
    this.localName = tag.toLowerCase();
    this.attrs = { ...attrs };
    this.children = [];
    this.parentElement = null;
    this.parentNode = null;
    this.ownerDocument = null;
    this.innerText = opts.innerText ?? '';
    this.textContent = opts.textContent ?? this.innerText;
    this.isConnected = true;
    this.isContentEditable = !!opts.contentEditable;
    this.disabled = !!opts.disabled;
    this.readOnly = !!opts.readOnly;
    this.rect = opts.rect || { left: 10, top: 10, width: 100, height: 32 };
    this.listeners = new Map();
    this._onClick = opts.onClick || null;
  }
  appendChild(child) {
    child.parentElement = this;
    child.parentNode = this;
    child.ownerDocument = this.ownerDocument;
    this.children.push(child);
    return child;
  }
  get firstElementChild() { return this.children[0] || null; }
  getAttribute(k) { return k in this.attrs ? String(this.attrs[k]) : null; }
  hasAttribute(k) { return k in this.attrs; }
  getBoundingClientRect() {
    return {
      left: this.rect.left,
      top: this.rect.top,
      width: this.rect.width,
      height: this.rect.height,
      right: this.rect.left + this.rect.width,
      bottom: this.rect.top + this.rect.height
    };
  }
  checkVisibility() { return true; }
  scrollIntoView() {}
  focus() { if (this.ownerDocument) this.ownerDocument.activeElement = this; }
  blur() { if (this.ownerDocument && this.ownerDocument.activeElement === this) this.ownerDocument.activeElement = this.ownerDocument.body; }
  matches(selector) {
    return selector.split(',').map((s) => s.trim()).some((part) => {
      if (part === this.localName) return true;
      if (part === 'dialog[open]') return this.localName === 'dialog' && this.hasAttribute('open');
      const attrEq = part.match(/^\[([a-zA-Z0-9_-]+)="([^"]+)"\]$/);
      if (attrEq) return this.getAttribute(attrEq[1]) === attrEq[2];
      const attrOnly = part.match(/^\[([a-zA-Z0-9_-]+)\]$/);
      if (attrOnly) return this.hasAttribute(attrOnly[1]);
      if (part === 'a[href]') return this.localName === 'a' && this.hasAttribute('href');
      if (part === 'script[type="application/webmcp+json"]') {
        return this.localName === 'script' && this.getAttribute('type') === 'application/webmcp+json';
      }
      if (part === 'td:first-child') return this.localName === 'td' && this.parentElement && this.parentElement.children[0] === this;
      return false;
    });
  }
  querySelectorAll(selector) {
    const out = [];
    const visit = (node) => {
      for (const c of node.children) {
        if (c.matches(selector)) out.push(c);
        visit(c);
      }
    };
    visit(this);
    return out;
  }
  querySelector(selector) {
    return this.querySelectorAll(selector)[0] || null;
  }
  dispatchEvent(ev) {
    if (ev.type === 'click' && this._onClick) this._onClick(ev);
    return !ev.defaultPrevented;
  }
}

function createHarness(buildTree, { modelContext = null, execCommandResult = false } = {}) {
  const docEl = new MockElement('html', {}, { rect: { left: 0, top: 0, width: 1200, height: 800 } });
  const body = new MockElement('body', {}, { rect: { left: 0, top: 0, width: 1200, height: 800 } });
  const doc = {
    documentElement: docEl,
    body,
    title: 'Test Page',
    readyState: 'complete',
    activeElement: body,
    defaultView: null,
    execCommand: () => execCommandResult,
    createRange: () => ({ selectNodeContents() {}, collapse() {} }),
    getSelection: () => ({ removeAllRanges() {}, addRange() {} }),
    getElementById: () => null,
    querySelectorAll: (sel) => docEl.querySelectorAll(sel),
    querySelector: (sel) => docEl.querySelector(sel),
    createTreeWalker: (root) => {
      const flat = [];
      const walk = (n) => {
        for (const c of n.children || []) {
          flat.push(c);
          walk(c);
        }
      };
      walk(root === doc ? docEl : root);
      let idx = -1;
      return {
        nextNode() { idx += 1; return flat[idx] || null; },
        nextSibling() { idx += 1; return flat[idx] || null; },
        parentNode() { return null; }
      };
    },
    elementFromPoint(x, y) {
      // Return deepest matching element at (x, y)
      let hit = null;
      const scan = (n) => {
        for (const c of n.children) {
          const r = c.getBoundingClientRect();
          if (x >= r.left && x <= r.right && y >= r.top && y <= r.bottom) hit = c;
          scan(c);
        }
      };
      scan(docEl);
      return hit;
    }
  };
  docEl.ownerDocument = doc;
  body.ownerDocument = doc;
  docEl.appendChild(body);

  const assignOwners = (node) => {
    node.ownerDocument = doc;
    for (const c of node.children) assignOwners(c);
  };
  buildTree(body, doc);
  assignOwners(docEl);

  class FakeEvent {
    constructor(type, init = {}) {
      this.type = type;
      this.defaultPrevented = false;
      Object.assign(this, init);
    }
    preventDefault() { this.defaultPrevented = true; }
  }

  const win = {
    innerWidth: 1200,
    innerHeight: 800,
    outerWidth: 1200,
    outerHeight: 860,
    scrollX: 0,
    scrollY: 0,
    screenX: 0,
    screenY: 0,
    devicePixelRatio: 2,
    location: { href: 'https://example.test/checkout' },
    getComputedStyle: () => ({ cursor: 'default', overflowY: 'visible', overflowX: 'visible' }),
    addEventListener() {},
    removeEventListener() {},
    PointerEvent: FakeEvent,
    MouseEvent: FakeEvent
  };
  win.top = win;
  doc.defaultView = win;

  const sandbox = {
    globalThis: null,
    window: win,
    document: doc,
    location: win.location,
    navigator: modelContext ? { modelContext } : {},
    crypto: { randomUUID: () => '12345678-1234-4123-8123-123456789abc' },
    performance: { now: () => 10 },
    Node: { ELEMENT_NODE: 1, DOCUMENT_FRAGMENT_NODE: 11 },
    NodeFilter: { SHOW_ELEMENT: 1 },
    PointerEvent: FakeEvent,
    MouseEvent: FakeEvent,
    InputEvent: FakeEvent,
    Event: FakeEvent,
    chrome: {
      runtime: { id: 'ext-test', onMessage: { addListener() {}, removeListener() {} } }
    }
  };
  sandbox.globalThis = sandbox;
  vm.runInNewContext(contentSource, sandbox);
  return { agent: sandbox.__bensonPageAgent, doc, win };
}

test('modal/dialog controls are ordered before nav/body and survive tight maxElements cap', () => {
  const { agent } = createHarness((body) => {
    const nav = body.appendChild(new MockElement('nav', {}, { rect: { left: 0, top: 0, width: 1200, height: 60 } }));
    for (let i = 0; i < 6; i++) {
      nav.appendChild(new MockElement('button', {}, {
        innerText: `Nav ${i}`,
        rect: { left: 10 + i * 110, top: 10, width: 90, height: 30 }
      }));
    }
    const dialog = body.appendChild(new MockElement('div', { role: 'dialog', 'aria-modal': 'true' }, {
      rect: { left: 300, top: 200, width: 400, height: 220 }
    }));
    dialog.appendChild(new MockElement('button', {}, {
      innerText: 'Confirm Delete',
      rect: { left: 320, top: 340, width: 140, height: 36 }
    }));
    dialog.appendChild(new MockElement('button', {}, {
      innerText: 'Cancel',
      rect: { left: 480, top: 340, width: 100, height: 36 }
    }));
  });

  const snap = agent.snapshot({ maxElements: 3 });
  assert.equal(snap.elements[0].name, 'Confirm Delete');
  assert.equal(snap.elements[1].name, 'Cancel');
  assert.equal(snap.elements.length, 3);
});

test('duplicate button labels attach enclosing row/fieldset context while unique labels stay lean', () => {
  const { agent } = createHarness((body) => {
    const row1 = body.appendChild(new MockElement('tr', {}, { rect: { left: 10, top: 100, width: 700, height: 40 } }));
    row1.appendChild(new MockElement('td', {}, { innerText: 'Shipping address', rect: { left: 20, top: 105, width: 200, height: 30 } }));
    row1.appendChild(new MockElement('button', {}, { innerText: 'Edit', rect: { left: 500, top: 105, width: 70, height: 30 } }));

    const row2 = body.appendChild(new MockElement('tr', {}, { rect: { left: 10, top: 160, width: 700, height: 40 } }));
    row2.appendChild(new MockElement('td', {}, { innerText: 'Billing address', rect: { left: 20, top: 165, width: 200, height: 30 } }));
    row2.appendChild(new MockElement('button', {}, { innerText: 'Edit', rect: { left: 500, top: 165, width: 70, height: 30 } }));

    body.appendChild(new MockElement('button', {}, { innerText: 'Checkout', rect: { left: 20, top: 240, width: 120, height: 36 } }));
  });

  const snap = agent.snapshot({ maxElements: 20 });
  const edits = snap.elements.filter((e) => e.name === 'Edit');
  assert.equal(edits.length, 2);
  assert.equal(edits[0].context, 'Shipping address');
  assert.equal(edits[1].context, 'Billing address');
  const checkout = snap.elements.find((e) => e.name === 'Checkout');
  assert.equal(checkout.context, undefined);
});

test('WebMCP discovery reports both navigator.modelContext and declarative toolname tools', () => {
  const { agent } = createHarness((body) => {
    body.appendChild(new MockElement('form', {
      toolname: 'book_flight',
      tooldescription: 'Search and book flights'
    }, { rect: { left: 10, top: 10, width: 400, height: 200 } }));
    body.appendChild(new MockElement('button', {}, { innerText: 'Search', rect: { left: 20, top: 20, width: 90, height: 30 } }));
  }, {
    modelContext: {
      getTools: () => [{ name: 'get_cart', description: 'Return current cart items' }]
    }
  });

  const snap = agent.snapshot({ maxElements: 20 });
  assert.ok(Array.isArray(snap.webmcpTools));
  const names = Array.from(snap.webmcpTools, (t) => t.name);
  assert.deepEqual(names, ['get_cart', 'book_flight']);
});

test('rich contenteditable editor never corrupts textContent and signals OS fallback when execCommand fails', () => {
  let editorEl;
  const { agent } = createHarness((body) => {
    editorEl = body.appendChild(new MockElement('div', { role: 'textbox', contenteditable: 'true' }, {
      contentEditable: true,
      innerText: 'Original draft',
      rect: { left: 20, top: 20, width: 400, height: 100 }
    }));
  }, { execCommandResult: false });

  const snap = agent.snapshot({ maxElements: 10 });
  assert.equal(snap.elements.length, 1);
  assert.throws(
    () => agent.typeText({ id: snap.elements[0].id, docId: snap.docId, text: 'New text', replace: true }),
    (err) => err && err.code === 'unsupported'
  );
  assert.equal(editorEl.textContent, 'Original draft', 'must never clobber rich editor textContent');
});

test('synthetic click reports mutated=false when nothing changed and mutated=true when handler reacts', () => {
  const { agent } = createHarness((body) => {
    body.appendChild(new MockElement('button', {}, {
      innerText: 'Dead Button',
      rect: { left: 20, top: 20, width: 120, height: 32 }
    }));
    body.appendChild(new MockElement('button', {}, {
      innerText: 'Active Button',
      rect: { left: 200, top: 20, width: 120, height: 32 },
      onClick: (ev) => ev.preventDefault()
    }));
  });

  const snap = agent.snapshot({ maxElements: 10 });
  const dead = snap.elements.find((e) => e.name === 'Dead Button');
  const active = snap.elements.find((e) => e.name === 'Active Button');

  // Focus Dead Button first so focus does not change during the click
  const r1 = agent.click({ id: dead.id, docId: snap.docId });
  assert.equal(r1.mutated, true, 'first click moves focus');
  const r2 = agent.click({ id: dead.id, docId: snap.docId });
  assert.equal(r2.mutated, false, 'second no-op click on already-focused dead button signals mutated=false');

  const r3 = agent.click({ id: active.id, docId: snap.docId });
  assert.equal(r3.mutated, true);
});
