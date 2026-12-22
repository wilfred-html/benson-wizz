// Benson's page agent. The service worker injects it into the top frame of a tab when Benson
// first asks about that page. It lists the visible controls and acts on them with DOM events, so
// the user's real mouse and keyboard are never used. It never reads or fills password fields.
(() => {
  'use strict';

  // A copy left behind by an earlier version of the extension can no longer reach the browser.
  // The service worker only injects again when nothing answered, so replace that copy.
  const previous = globalThis.__bensonPageAgent;
  if (previous) {
    try { chrome.runtime.onMessage.removeListener(previous.listener); } catch (_) { /* orphaned */ }
  }

  const DOC_ID = (crypto.randomUUID && crypto.randomUUID()) || `${Date.now()}-${Math.random()}`.replace('.', '');
  const MAX_VISITED = 8000;
  const WALK_BUDGET_MS = 160;
  const OFFSCREEN_SKIP_MARGIN = 400;

  const idOf = new WeakMap();
  const byId = new Map();
  const onceSecret = new WeakSet();
  let counter = 0;

  class PageError extends Error {
    constructor(code, message) {
      super(message);
      this.code = code;
    }
  }

  // ---------------------------------------------------------------- element ids

  function idFor(el) {
    let id = idOf.get(el);
    if (!id) {
      counter += 1;
      id = `e${counter}`;
      idOf.set(el, id);
    }
    byId.set(id, new WeakRef(el));
    return id;
  }

  function pruneIds() {
    for (const [id, ref] of byId) {
      const el = ref.deref();
      if (!el || !el.isConnected) byId.delete(id);
    }
  }

  function resolve(msg) {
    if (msg.docId !== DOC_ID) {
      throw new PageError('stale_element', 'The page changed since the element list was read.');
    }
    const el = byId.get(msg.id) && byId.get(msg.id).deref();
    if (!el || !el.isConnected) {
      throw new PageError('stale_element', 'That element is no longer on the page.');
    }
    return el;
  }

  // ---------------------------------------------------------------- DOM helpers

  /** An element's shadow root, open or closed (closed ones are only looked for on custom elements). */
  function shadowOf(el) {
    if (el.shadowRoot) return el.shadowRoot;
    if (!el.localName || !el.localName.includes('-')) return null;
    try {
      if (chrome.dom && chrome.dom.openOrClosedShadowRoot) return chrome.dom.openOrClosedShadowRoot(el) || null;
    } catch (_) { /* not an element that can host a shadow root */ }
    return null;
  }

  function composedParent(node) {
    if (!node) return null;
    if (node.parentNode && node.parentNode.nodeType === Node.DOCUMENT_FRAGMENT_NODE && node.parentNode.host) {
      return node.parentNode.host;
    }
    return node.parentElement || (node.parentNode && node.parentNode.host) || null;
  }

  function composedContains(ancestor, node) {
    for (let n = node; n; n = n.parentNode || n.host) {
      if (n === ancestor) return true;
    }
    return false;
  }

  /** The deepest element at (x, y) of `doc`'s viewport, through shadow roots. */
  function deepHit(doc, x, y) {
    let hit = doc.elementFromPoint(x, y);
    for (let i = 0; hit && i < 32; i++) {
      const root = shadowOf(hit);
      if (!root || !root.elementFromPoint) break;
      const inner = root.elementFromPoint(x, y);
      if (!inner || inner === hit) break;
      hit = inner;
    }
    return hit;
  }

  function deepActiveElement() {
    let el = document.activeElement;
    for (let i = 0; el && i < 32; i++) {
      const root = shadowOf(el);
      if (root && root.activeElement) {
        el = root.activeElement;
        continue;
      }
      if ((el.localName === 'iframe' || el.localName === 'frame')) {
        try {
          if (el.contentDocument && el.contentDocument.activeElement) {
            el = el.contentDocument.activeElement;
            continue;
          }
        } catch (_) { /* cross-origin */ }
      }
      break;
    }
    return el;
  }

  function clean(text, max = 120) {
    return String(text || '').replace(/\s+/g, ' ').trim().slice(0, max);
  }

  function norm(text) {
    return clean(text, 400).toLowerCase();
  }

  function attr(el, name) {
    const v = el.getAttribute && el.getAttribute(name);
    return v == null ? '' : v;
  }

  // ---------------------------------------------------------------- roles and names

  const INTERACTIVE_ROLES = new Set([
    'button', 'link', 'checkbox', 'radio', 'switch', 'tab', 'menuitem', 'menuitemcheckbox',
    'menuitemradio', 'option', 'combobox', 'textbox', 'searchbox', 'slider', 'spinbutton',
    'treeitem', 'gridcell', 'listbox'
  ]);

  const SKIP_TAGS = new Set(['script', 'style', 'template', 'noscript', 'head', 'meta', 'link', 'title', 'svg', 'math']);

  function isEditingHost(el) {
    if (!el.isContentEditable) return false;
    const parent = composedParent(el);
    return !(parent && parent.isContentEditable);
  }

  function implicitRole(el) {
    const tag = el.localName;
    switch (tag) {
      case 'a':
      case 'area':
        return el.hasAttribute('href') ? 'link' : '';
      case 'button':
        return 'button';
      case 'summary':
        return 'button';
      case 'select':
        return (el.multiple || el.size > 1) ? 'listbox' : 'combobox';
      case 'textarea':
        return 'textbox';
      case 'input': {
        const type = (el.type || 'text').toLowerCase();
        if (type === 'hidden') return '';
        if (type === 'checkbox') return 'checkbox';
        if (type === 'radio') return 'radio';
        if (type === 'range') return 'slider';
        if (type === 'number') return 'spinbutton';
        if (type === 'search') return 'searchbox';
        if (['button', 'submit', 'reset', 'image', 'file', 'color'].includes(type)) return 'button';
        if (el.list) return 'combobox';
        return 'textbox';
      }
      default:
        break;
    }
    if (isEditingHost(el)) return 'textbox';
    return '';
  }

  function roleOf(el) {
    const explicit = attr(el, 'role').trim().split(/\s+/)[0].toLowerCase();
    if (explicit && INTERACTIVE_ROLES.has(explicit)) return explicit;
    if (explicit === 'presentation' || explicit === 'none') {
      return el.localName === 'button' || el.localName === 'a' ? implicitRole(el) : '';
    }
    return implicitRole(el);
  }

  /** A checkbox or radio shown through its label while the input itself is hidden (a common pattern). */
  function labelledHiddenControl(el) {
    if (el.localName !== 'label') return null;
    const control = el.control;
    if (!control || control.localName !== 'input') return null;
    const type = (control.type || '').toLowerCase();
    if (type !== 'checkbox' && type !== 'radio') return null;
    const r = control.getBoundingClientRect();
    const hidden = r.width < 4 || r.height < 4 || !control.checkVisibility({ opacityProperty: true, visibilityProperty: true });
    return hidden ? control : null;
  }

  function isDisabled(el) {
    if (el.disabled === true) return true;
    if (attr(el, 'aria-disabled') === 'true') return true;
    try {
      if (el.matches && el.matches(':disabled')) return true;
    } catch (_) { /* not a form control */ }
    return false;
  }

  function isSecretField(el) {
    const tag = el.localName;
    if (tag !== 'input' && tag !== 'textarea') return false;
    if (onceSecret.has(el)) return true;
    const type = attr(el, 'type').toLowerCase();
    const autocomplete = attr(el, 'autocomplete').toLowerCase();
    let secret = type === 'password'
      || /(^|\s)(current-password|new-password|one-time-code|cc-csc)(\s|$)/.test(autocomplete);
    if (!secret) {
      const hint = `${attr(el, 'name')} ${attr(el, 'id')} ${attr(el, 'aria-label')} ${attr(el, 'placeholder')}`.toLowerCase();
      secret = /(^|[^a-z])(password|passwd|passcode|cvv|cvc|otp)([^a-z]|$)/.test(hint);
    }
    // A "show password" button turns the field into plain text: it stays secret.
    if (secret) onceSecret.add(el);
    return secret;
  }

  function textFromIds(el, ids) {
    const root = el.getRootNode && el.getRootNode();
    const parts = [];
    for (const id of ids.split(/\s+/)) {
      if (!id) continue;
      const ref = (root && root.getElementById && root.getElementById(id)) || el.ownerDocument.getElementById(id);
      if (ref) parts.push(ref.innerText || ref.textContent || '');
    }
    return parts.join(' ');
  }

  function iconName(el) {
    const labelled = el.querySelector('[aria-label]');
    if (labelled) return attr(labelled, 'aria-label');
    const img = el.querySelector('img[alt]');
    if (img && img.alt) return img.alt;
    const svgTitle = el.querySelector('svg title');
    if (svgTitle) return svgTitle.textContent;
    const titled = el.querySelector('[title]');
    if (titled) return attr(titled, 'title');
    return '';
  }

  function nameOf(el, control) {
    let name = '';
    const labelledBy = attr(el, 'aria-labelledby');
    if (labelledBy) name = textFromIds(el, labelledBy);
    if (!clean(name)) name = attr(el, 'aria-label');
    const tag = el.localName;
    const formField = tag === 'input' || tag === 'textarea' || tag === 'select';
    if (!clean(name) && formField) {
      if (el.labels && el.labels.length) {
        name = Array.from(el.labels).map((l) => l.innerText || l.textContent || '').join(' ');
      }
      if (!clean(name) && tag === 'input') {
        const type = (el.type || '').toLowerCase();
        if (['button', 'submit', 'reset'].includes(type)) name = el.value || (type === 'submit' ? 'Submit' : type === 'reset' ? 'Reset' : '');
        if (type === 'image') name = el.alt || '';
      }
      if (!clean(name)) name = attr(el, 'placeholder') || attr(el, 'aria-placeholder');
      if (!clean(name)) name = attr(el, 'title');
    }
    if (!clean(name) && !formField) {
      name = el.innerText || '';
      if (!clean(name)) name = iconName(el);
      if (!clean(name)) name = attr(el, 'title');
      if (!clean(name) && control) name = attr(control, 'aria-label') || attr(control, 'title');
    }
    return clean(name);
  }

  function checkedState(el) {
    const aria = attr(el, 'aria-checked') || attr(el, 'aria-pressed');
    if (aria === 'true') return 'on';
    if (aria === 'false') return 'off';
    if (aria === 'mixed') return 'mixed';
    if (el.localName === 'input' && (el.type === 'checkbox' || el.type === 'radio')) {
      if (el.indeterminate) return 'mixed';
      return el.checked ? 'on' : 'off';
    }
    return undefined;
  }

  function valueOf(el, role) {
    const tag = el.localName;
    if (tag === 'select') {
      const opt = el.selectedOptions && el.selectedOptions[0];
      return opt ? clean(opt.label || opt.text, 200) : '';
    }
    if (tag === 'input' || tag === 'textarea') {
      const type = (el.type || '').toLowerCase();
      if (type === 'checkbox' || type === 'radio') return checkedState(el);
      if (['button', 'submit', 'reset', 'image', 'file', 'color'].includes(type)) return undefined;
      return String(el.value || '').slice(0, 200);
    }
    if (role === 'checkbox' || role === 'radio' || role === 'switch' || role === 'menuitemcheckbox' || role === 'menuitemradio') {
      return checkedState(el);
    }
    if (attr(el, 'aria-pressed')) return checkedState(el);
    if (role === 'slider' || role === 'spinbutton') {
      return clean(attr(el, 'aria-valuetext') || attr(el, 'aria-valuenow'), 60) || undefined;
    }
    if (role === 'textbox' && el.isContentEditable) return clean(el.innerText, 200);
    if (role === 'combobox') return clean(attr(el, 'aria-valuetext') || el.value || '', 200) || undefined;
    return undefined;
  }

  function stateOf(el, role, control, active) {
    const target = control || el;
    const s = {};
    if (isDisabled(target)) s.disabled = true;
    const expanded = attr(el, 'aria-expanded');
    if (expanded === 'true') s.expanded = true;
    else if (expanded === 'false') s.expanded = false;
    else if (el.localName === 'summary' && el.parentElement && el.parentElement.localName === 'details') {
      s.expanded = el.parentElement.open;
    }
    if (attr(el, 'aria-selected') === 'true' || (el.localName === 'option' && el.selected)) s.selected = true;
    if (attr(el, 'aria-current') && attr(el, 'aria-current') !== 'false' && role === 'link') s.selected = true;
    if (active && (active === el || active === control)) s.focused = true;
    return s;
  }

  // ---------------------------------------------------------------- visibility

  /** Visible part of `el` in top-level viewport CSS px, or null. */
  function visibleBox(el, frame) {
    const r = el.getBoundingClientRect();
    if (r.width < 1 || r.height < 1) return null;
    const l = Math.max(r.left + frame.offX, frame.clip.l);
    const t = Math.max(r.top + frame.offY, frame.clip.t);
    const rr = Math.min(r.right + frame.offX, frame.clip.r);
    const b = Math.min(r.bottom + frame.offY, frame.clip.b);
    if (rr - l < 1 || b - t < 1) return null;
    return { local: r, rect: [round(l), round(t), round(rr - l), round(b - t)] };
  }

  function round(n) {
    return Math.round(n * 10) / 10;
  }

  /** True when every iframe between `frame` and the top document shows the point (top-level px). */
  function framesShowPoint(frame, topX, topY) {
    for (const link of frame.chain) {
      const px = topX - link.parent.offX;
      const py = topY - link.parent.offY;
      const hit = deepHit(link.parent.doc, px, py);
      if (hit !== link.iframe) return false;
    }
    return true;
  }

  const SAMPLE_POINTS = [[0.5, 0.5], [0.25, 0.5], [0.75, 0.5], [0.5, 0.25], [0.5, 0.75], [0.15, 0.15], [0.85, 0.85]];

  /** A point inside `el` that a real click would reach, in top-level px, or null when covered. */
  function clickablePoint(el, local, frame, alsoAccept) {
    const win = frame.win;
    for (const [fx, fy] of SAMPLE_POINTS) {
      const x = local.left + local.width * fx;
      const y = local.top + local.height * fy;
      if (x < 0 || y < 0 || x >= win.innerWidth || y >= win.innerHeight) continue;
      const topX = x + frame.offX;
      const topY = y + frame.offY;
      if (topX < frame.clip.l || topY < frame.clip.t || topX >= frame.clip.r || topY >= frame.clip.b) continue;
      const hit = deepHit(frame.doc, x, y);
      if (!hit) continue;
      const reaches = composedContains(el, hit)
        || (alsoAccept && composedContains(alsoAccept, hit))
        || (el.localName === 'label' && el.control && composedContains(el.control, hit))
        || (hit.localName === 'label' && hit.control === el);
      if (!reaches) continue;
      if (frame.chain.length && !framesShowPoint(frame, topX, topY)) continue;
      return { x: round(topX), y: round(topY), localX: x, localY: y, target: hit };
    }
    return null;
  }

  function isOffscreenBlock(el, frame) {
    const r = el.getBoundingClientRect();
    if (r.width < 1 || r.height < 1) return false;
    const m = OFFSCREEN_SKIP_MARGIN;
    const vw = frame.win.innerWidth;
    const vh = frame.win.innerHeight;
    return r.bottom < -m || r.top > vh + m || r.right < -m || r.left > vw + m;
  }

  // ---------------------------------------------------------------- snapshot

  function snapshot(msg) {
    const started = performance.now();
    const cap = Math.max(1, Math.min(400, Number(msg.maxElements) || 150));
    const vw = window.innerWidth;
    const vh = window.innerHeight;
    const elements = [];
    const secureRects = [];
    const opaqueFrames = [];
    const opaqueFrameMeta = [];
    const listed = new WeakSet();
    const styles = new Map();
    const active = deepActiveElement();
    const entryElement = new Map();
    let visited = 0;
    let truncated = false;
    pruneIds();

    const style = (el) => {
      let s = styles.get(el);
      if (!s) {
        s = el.ownerDocument.defaultView.getComputedStyle(el);
        styles.set(el, s);
      }
      return s;
    };

    const topFrame = { doc: document, win: window, offX: 0, offY: 0, clip: { l: 0, t: 0, r: vw, b: vh }, chain: [] };

    function containsRealControl(el) {
      try {
        return !!el.querySelector('a[href], button, input:not([type="hidden"]), select, textarea, [role="button"], [role="link"], [role="checkbox"], [role="tab"], [role="menuitem"], [contenteditable="true"]');
      } catch (_) {
        return false;
      }
    }

    function looksClickable(el) {
      if (el === el.ownerDocument.body || el === el.ownerDocument.documentElement) return false;
      if (el.hasAttribute('onclick')) return true;
      const tabindex = attr(el, 'tabindex');
      if (tabindex !== '' && Number(tabindex) >= 0) return true;
      if (style(el).cursor !== 'pointer') return false;
      const parent = composedParent(el);
      // `cursor` is inherited: only the outermost pointer element is the control.
      return !(parent && parent.nodeType === Node.ELEMENT_NODE && style(parent).cursor === 'pointer');
    }

    function consider(el, frame) {
      if (listed.has(el)) return;
      const tag = el.localName;
      if (tag === 'input' && (el.type || '').toLowerCase() === 'hidden') return;
      const box = visibleBox(el, frame);
      if (!box) return;
      let role = roleOf(el);
      let control = null;
      let heuristic = false;
      if (!role && tag === 'label') {
        control = labelledHiddenControl(el);
        if (control) role = control.type === 'radio' ? 'radio' : 'checkbox';
      }
      if (!role) {
        if (tag === 'label' && el.control) return;
        if (!looksClickable(el)) return;
        role = 'button';
        heuristic = true;
      }
      if (isSecretField(el)) {
        secureRects.push(box.rect);
        return;
      }
      if (el.checkVisibility && !el.checkVisibility({ opacityProperty: true, visibilityProperty: true })) return;
      if (heuristic) {
        if (box.rect[2] * box.rect[3] > 0.4 * vw * vh) return;
        if (containsRealControl(el)) return;
        // Part of a control already listed (the text of a styled checkbox label, say).
        for (let n = composedParent(el), up = 0; n && up < 6; n = composedParent(n), up++) {
          if (listed.has(n)) return;
        }
      }
      const point = clickablePoint(el, box.local, frame, control);
      if (!point) return;
      const entry = { id: idFor(el), role, name: nameOf(el, control), rect: box.rect, point: [point.x, point.y] };
      const value = valueOf(control || el, role);
      if (value !== undefined && value !== '') entry.value = value;
      Object.assign(entry, stateOf(el, role, control, active));
      if (tag === 'textarea' || (role === 'textbox' && el.isContentEditable)) entry.multiline = true;
      if (tag === 'select') {
        entry.options = Array.from(el.options).slice(0, 30).map((o) => clean(o.label || o.text, 60));
      }
      if (heuristic) entry.generic = true;
      listed.add(el);
      entryElement.set(entry, el);
      elements.push(entry);
    }

    function enterFrame(iframe, frame) {
      let doc = null;
      try {
        doc = iframe.contentDocument;
      } catch (_) {
        doc = null;
      }
      const box = visibleBox(iframe, frame);
      if (!box) return;
      if (!doc || !doc.documentElement) {
        opaqueFrames.push(box.rect);
        opaqueFrameMeta.push({
          rect: box.rect,
          src: attr(iframe, 'src') || '',
          width: Math.round(box.local.width),
          height: Math.round(box.local.height)
        });
        return;
      }
      const cs = style(iframe);
      const r = box.local;
      const offX = frame.offX + r.left + iframe.clientLeft + (parseFloat(cs.paddingLeft) || 0);
      const offY = frame.offY + r.top + iframe.clientTop + (parseFloat(cs.paddingTop) || 0);
      const child = {
        doc,
        win: doc.defaultView,
        offX,
        offY,
        clip: {
          l: Math.max(frame.clip.l, offX),
          t: Math.max(frame.clip.t, offY),
          r: Math.min(frame.clip.r, offX + iframe.clientWidth),
          b: Math.min(frame.clip.b, offY + iframe.clientHeight)
        },
        chain: [{ iframe, parent: frame }, ...frame.chain]
      };
      if (child.clip.r - child.clip.l < 1 || child.clip.b - child.clip.t < 1) return;
      walk(doc, child, 1);
    }

    function nextSkippingChildren(walker) {
      let n = walker.nextSibling();
      if (n) return n;
      while (walker.parentNode()) {
        n = walker.nextSibling();
        if (n) return n;
      }
      return null;
    }

    function walk(root, frame, depth) {
      if (depth > 24) return;
      const doc = frame.doc;
      const walker = doc.createTreeWalker(root, NodeFilter.SHOW_ELEMENT);
      let node = walker.nextNode();
      while (node) {
        if (elements.length >= cap || visited >= MAX_VISITED) {
          truncated = true;
          return;
        }
        visited += 1;
        if ((visited & 63) === 0 && performance.now() - started > WALK_BUDGET_MS) {
          truncated = true;
          return;
        }
        const el = node;
        const tag = el.localName;
        if (SKIP_TAGS.has(tag) || attr(el, 'aria-hidden') === 'true' || el.hasAttribute('inert')) {
          node = nextSkippingChildren(walker);
          continue;
        }
        if (el.firstElementChild && tag !== 'body' && tag !== 'html' && isOffscreenBlock(el, frame)) {
          node = nextSkippingChildren(walker);
          continue;
        }
        consider(el, frame);
        const sr = shadowOf(el);
        if (sr) walk(sr, frame, depth + 1);
        if (tag === 'iframe' || tag === 'frame') enterFrame(el, frame);
        node = walker.nextNode();
      }
    }

    function containerContextFor(el, ownNormName) {
      const selectors = ['tr', '[role="row"]', 'fieldset', 'article', 'li', '[role="listitem"]', 'section', '[role="region"]', '[role="group"]'];
      for (let n = composedParent(el), depth = 0; n && depth < 10; n = composedParent(n), depth++) {
        if (n.nodeType !== Node.ELEMENT_NODE) continue;
        const matched = n.matches && selectors.some((s) => {
          try { return n.matches(s); } catch (_) { return false; }
        });
        if (!matched) continue;
        let candidate = '';
        if (n.localName === 'fieldset') {
          const legend = n.querySelector('legend');
          if (legend) candidate = clean(legend.innerText || legend.textContent || '', 48);
        }
        if (!candidate) {
          const heading = n.querySelector('h1, h2, h3, h4, h5, h6, [role="heading"], th, td:first-child, [role="rowheader"], [role="gridcell"]:first-child, legend, label');
          if (heading && !composedContains(el, heading) && !composedContains(heading, el)) {
            candidate = clean(heading.innerText || heading.textContent || '', 48);
          }
        }
        if (!candidate) {
          candidate = clean(attr(n, 'aria-label'), 48);
        }
        if (!candidate) {
          const labelledBy = attr(n, 'aria-labelledby');
          if (labelledBy) candidate = clean(textFromIds(n, labelledBy), 48);
        }
        if (candidate && norm(candidate) !== ownNormName) {
          return candidate;
        }
      }
      return '';
    }

    function attachDuplicateContexts() {
      const counts = new Map();
      for (const entry of elements) {
        const key = norm(entry.name);
        if (!key) continue;
        counts.set(key, (counts.get(key) || 0) + 1);
      }
      for (const entry of elements) {
        const key = norm(entry.name);
        if (!key || (counts.get(key) || 0) < 2) continue;
        const el = entryElement.get(entry);
        if (!el) continue;
        const ctx = containerContextFor(el, key);
        if (ctx) entry.context = ctx;
      }
    }

    function discoverWebMCPTools(doc) {
      const tools = [];
      const seen = new Set();
      function addTool(name, description, source, parameters) {
        const n = clean(name, 80);
        if (!n || seen.has(n.toLowerCase())) return;
        seen.add(n.toLowerCase());
        const item = { name: n, description: clean(description || '', 160), source };
        if (parameters && typeof parameters === 'object') item.parameters = parameters;
        tools.push(item);
      }
      // 1. Imperative WebMCP (`navigator.modelContext`)
      try {
        const mc = globalThis.navigator && globalThis.navigator.modelContext;
        if (mc) {
          const rawList = typeof mc.getTools === 'function'
            ? mc.getTools()
            : (Array.isArray(mc.tools) ? mc.tools : []);
          if (Array.isArray(rawList)) {
            for (const t of rawList.slice(0, 24)) {
              if (t && t.name) addTool(t.name, t.description || '', 'navigator.modelContext', t.inputSchema || t.parameters);
            }
          }
        }
      } catch (_) { /* ignore host errors */ }
      // 2. Declarative WebMCP (`[toolname]`, `[data-webmcp-tool]`, `<script type="application/webmcp+json">`)
      try {
        if (doc && doc.querySelectorAll) {
          for (const el of doc.querySelectorAll('[toolname], [data-webmcp-tool]')) {
            if (tools.length >= 24) break;
            const name = attr(el, 'toolname') || attr(el, 'data-webmcp-tool');
            const desc = attr(el, 'tooldescription') || attr(el, 'data-webmcp-description') || attr(el, 'aria-label') || '';
            addTool(name, desc, 'declarative');
          }
          for (const script of doc.querySelectorAll('script[type="application/webmcp+json"]')) {
            if (tools.length >= 24) break;
            try {
              const parsed = JSON.parse(script.textContent || 'null');
              const list = Array.isArray(parsed) ? parsed : (parsed && Array.isArray(parsed.tools) ? parsed.tools : (parsed && parsed.name ? [parsed] : []));
              for (const t of list) {
                if (tools.length >= 24) break;
                if (t && t.name) addTool(t.name, t.description || '', 'declarative_json', t.inputSchema || t.parameters);
              }
            } catch (_) { /* invalid JSON */ }
          }
        }
      } catch (_) { /* ignore selector errors */ }
      return tools;
    }

    // Priority 1: Open modals/dialogs (`[role="dialog"], dialog[open], [aria-modal="true"]`) FIRST
    // so dialog controls are never cut off by `cap` behind nav/sidebar clutter!
    try {
      const dialogs = document.querySelectorAll('[role="dialog"], dialog[open], [aria-modal="true"]');
      for (const dialog of dialogs) {
        if (elements.length >= cap) break;
        if (attr(dialog, 'aria-hidden') === 'true' || dialog.hasAttribute('inert')) continue;
        if (dialog.checkVisibility && !dialog.checkVisibility({ opacityProperty: true, visibilityProperty: true })) continue;
        consider(dialog, topFrame);
        walk(dialog, topFrame, 0);
      }
    } catch (_) { /* fallback to full document walk */ }

    // Priority 2: Focused element's immediate container subtree (keeps active form/editor ahead of page chrome)
    if (elements.length < cap && active && active !== document.body && active !== document.documentElement && active.ownerDocument === document) {
      let focusRoot = active;
      for (let n = composedParent(active), up = 0; n && up < 3 && n !== document.body; n = composedParent(n), up++) {
        if (n.localName === 'form' || attr(n, 'role') === 'dialog' || attr(n, 'role') === 'region') {
          focusRoot = n;
          break;
        }
      }
      consider(focusRoot, topFrame);
      walk(focusRoot, topFrame, 0);
    }

    // Priority 3: Rest of the document
    if (elements.length < cap) {
      walk(document, topFrame, 0);
    }

    // Fixed overlays (cookie banners, dialogs) inside a skipped block, or past the budget: probe a grid.
    if (elements.length < cap) {
      for (let gy = 0; gy < 8 && elements.length < cap; gy++) {
        for (let gx = 0; gx < 12 && elements.length < cap; gx++) {
          const hit = deepHit(document, (gx + 0.5) * vw / 12, (gy + 0.5) * vh / 8);
          for (let n = hit, steps = 0; n && steps < 12 && n !== document.body; n = composedParent(n), steps++) {
            if (listed.has(n)) break;
            if (n.ownerDocument !== document) break;
            if (roleOf(n) || (n.localName === 'label' && labelledHiddenControl(n))) {
              consider(n, topFrame);
              break;
            }
          }
        }
      }
    }

    attachDuplicateContexts();
    const webmcpTools = discoverWebMCPTools(document);

    const out = {
      docId: DOC_ID,
      url: location.href,
      title: document.title,
      readyState: document.readyState,
      viewport: {
        width: vw,
        height: vh,
        clientWidth: document.documentElement ? document.documentElement.clientWidth : vw,
        clientHeight: document.documentElement ? document.documentElement.clientHeight : vh,
        scrollX: round(window.scrollX),
        scrollY: round(window.scrollY),
        dpr: window.devicePixelRatio || 1,
        vvScale: window.visualViewport ? window.visualViewport.scale : 1,
        vvLeft: window.visualViewport ? round(window.visualViewport.offsetLeft) : 0,
        vvTop: window.visualViewport ? round(window.visualViewport.offsetTop) : 0,
        screenX: window.screenX,
        screenY: window.screenY,
        outerWidth: window.outerWidth,
        outerHeight: window.outerHeight
      },
      elements,
      secureRects,
      opaqueFrames,
      truncated,
      visited,
      ms: Math.round(performance.now() - started)
    };
    if (opaqueFrameMeta.length) out.opaqueFrameMeta = opaqueFrameMeta;
    if (webmcpTools.length) out.webmcpTools = webmcpTools;
    return out;
  }

  // ---------------------------------------------------------------- actions

  function frameOf(el) {
    // Offsets of the iframes between `el` and the top document, for converting points.
    const chain = [];
    let doc = el.ownerDocument;
    let offX = 0;
    let offY = 0;
    while (doc && doc !== document) {
      const win = doc.defaultView;
      const iframe = win && win.frameElement;
      if (!iframe) break;
      const r = iframe.getBoundingClientRect();
      const cs = iframe.ownerDocument.defaultView.getComputedStyle(iframe);
      offX += r.left + iframe.clientLeft + (parseFloat(cs.paddingLeft) || 0);
      offY += r.top + iframe.clientTop + (parseFloat(cs.paddingTop) || 0);
      chain.push(iframe);
      doc = iframe.ownerDocument;
    }
    return { offX, offY, chain };
  }

  function ensureInView(el) {
    const r = el.getBoundingClientRect();
    const win = el.ownerDocument.defaultView;
    const inside = r.bottom > 0 && r.right > 0 && r.top < win.innerHeight && r.left < win.innerWidth;
    if (!inside) el.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
  }

  /** Where to click `el` now: a point a real click would reach, in `el`'s own document. */
  function pointFor(el, control) {
    const doc = el.ownerDocument;
    const win = doc.defaultView;
    const local = el.getBoundingClientRect();
    if (local.width < 1 || local.height < 1) return null;
    const f = frameOf(el);
    const frame = {
      doc,
      win,
      offX: f.offX,
      offY: f.offY,
      clip: { l: -Infinity, t: -Infinity, r: Infinity, b: Infinity },
      chain: []
    };
    // Rebuild the chain in the shape `clickablePoint` expects (innermost first).
    let parentDoc = doc;
    let accX = f.offX;
    let accY = f.offY;
    for (const iframe of f.chain) {
      const r = iframe.getBoundingClientRect();
      const cs = iframe.ownerDocument.defaultView.getComputedStyle(iframe);
      accX -= r.left + iframe.clientLeft + (parseFloat(cs.paddingLeft) || 0);
      accY -= r.top + iframe.clientTop + (parseFloat(cs.paddingTop) || 0);
      parentDoc = iframe.ownerDocument;
      frame.chain.push({ iframe, parent: { doc: parentDoc, offX: accX, offY: accY } });
    }
    return clickablePoint(el, local, frame, control);
  }

  function mouseInit(win, pt, button, detail) {
    return {
      bubbles: true,
      cancelable: true,
      composed: true,
      view: win,
      detail,
      clientX: pt.localX,
      clientY: pt.localY,
      screenX: Math.round((win.top || win).screenX + pt.x),
      screenY: Math.round((win.top || win).screenY + pt.y),
      button,
      buttons: button === 2 ? 2 : 1
    };
  }

  function focusTargetFor(node) {
    for (let n = node; n; n = composedParent(n)) {
      if (n.nodeType !== Node.ELEMENT_NODE) continue;
      if (n.matches && n.matches('a[href], button, input, select, textarea, [tabindex], [contenteditable="true"], [contenteditable=""], summary')) {
        return n;
      }
    }
    return null;
  }

  function click(msg) {
    const el = resolve(msg);
    const control = el.localName === 'label' ? labelledHiddenControl(el) : null;
    if (isDisabled(control || el)) throw new PageError('disabled', 'That control is turned off (disabled).');
    const tag = el.localName;
    if (tag === 'select') throw new PageError('unsupported', 'Use the list value instead of clicking a drop-down.');
    if (tag === 'input' && (el.type || '').toLowerCase() === 'file') {
      throw new PageError('unsupported', 'A file picker needs a real click.');
    }
    if (tag === 'a' && el.hasAttribute('download')) {
      throw new PageError('unsupported', 'A download link needs a trusted user click.');
    }
    ensureInView(el);
    const pt = pointFor(el, control);
    if (!pt) throw new PageError('not_visible', 'The element is covered or off screen.');
    const count = Math.max(1, Math.min(2, Number(msg.count) || 1));
    const button = msg.button === 'right' ? 2 : 0;
    const win = el.ownerDocument.defaultView;
    const target = pt.target && composedContains(el, pt.target) ? pt.target : el;
    const Pointer = win.PointerEvent || PointerEvent;
    const Mouse = win.MouseEvent || MouseEvent;
    const pointer = (type, detail) => new Pointer(type, { ...mouseInit(win, pt, button, detail), pointerId: 1, pointerType: 'mouse', isPrimary: true });

    // Track whether the synthetic click produced any observable DOM, URL, focus, or control-state mutation
    // so BrowserPageAgent can escalate cleanly to a trusted OS click at the exact screenRect center when needed.
    const beforeHref = String(win.location && win.location.href || '');
    const beforeActive = deepActiveElement();
    const beforeChecked = control ? checkedState(control) : checkedState(el);
    const beforeExpanded = attr(el, 'aria-expanded');
    const beforeSelected = attr(el, 'aria-selected');
    let domMutated = false;
    let observer = null;
    try {
      if (typeof MutationObserver === 'function' && el.ownerDocument && el.ownerDocument.documentElement) {
        observer = new MutationObserver((records) => {
          if (records && records.length > 0) domMutated = true;
        });
        observer.observe(el.ownerDocument.documentElement, { subtree: true, childList: true, attributes: true, characterData: true });
      }
    } catch (_) {
      observer = null;
    }

    target.dispatchEvent(pointer('pointerover', 0));
    target.dispatchEvent(new Mouse('mouseover', mouseInit(win, pt, button, 0)));
    target.dispatchEvent(pointer('pointermove', 0));
    target.dispatchEvent(new Mouse('mousemove', mouseInit(win, pt, button, 0)));

    // A link that opens a new tab would be stopped by the pop-up blocker: open it through the browser.
    let openURL = null;
    let clickDefaultPrevented = false;
    const link = (() => {
      for (let n = target; n; n = composedParent(n)) {
        if (n.localName === 'a' && n.href) return n;
      }
      return null;
    })();
    const guard = (ev) => {
      if (ev.defaultPrevented) { clickDefaultPrevented = true; return; }
      if (!link) return;
      const t = (link.getAttribute('target') || '').toLowerCase();
      if (t && t !== '_self' && t !== '_top' && t !== '_parent') {
        ev.preventDefault();
        if (/^https?:/i.test(link.href)) openURL = link.href;
      }
    };

    try {
      for (let i = 1; i <= count; i++) {
        target.dispatchEvent(pointer('pointerdown', i));
        const downAllowed = target.dispatchEvent(new Mouse('mousedown', mouseInit(win, pt, button, i)));
        if (downAllowed && i === 1) {
          // Like a real press: focus moves to the control, or away from the field that had it.
          const focusable = focusTargetFor(target);
          if (focusable && focusable.focus) {
            focusable.focus({ preventScroll: true });
          } else {
            const current = el.ownerDocument.activeElement;
            if (current && current !== el.ownerDocument.body && current.blur) current.blur();
          }
        }
        target.dispatchEvent(pointer('pointerup', i));
        target.dispatchEvent(new Mouse('mouseup', mouseInit(win, pt, button, i)));
        if (button === 0) {
          win.addEventListener('click', guard, { once: true });
          const clickAllowed = target.dispatchEvent(new Mouse('click', mouseInit(win, pt, button, i)));
          if (!clickAllowed) clickDefaultPrevented = true;
          win.removeEventListener('click', guard);
        }
      }
      if (button === 0 && count === 2) target.dispatchEvent(new Mouse('dblclick', mouseInit(win, pt, button, 2)));
      if (button === 2) target.dispatchEvent(new Mouse('contextmenu', mouseInit(win, pt, button, 1)));
    } finally {
      if (observer) {
        try {
          if (observer.takeRecords && observer.takeRecords().length > 0) domMutated = true;
          observer.disconnect();
        } catch (_) { /* ignore */ }
      }
    }
    const afterHref = String(win.location && win.location.href || '');
    const afterActive = deepActiveElement();
    const afterChecked = control ? checkedState(control) : checkedState(el);
    const afterExpanded = attr(el, 'aria-expanded');
    const afterSelected = attr(el, 'aria-selected');
    const mutated = domMutated
      || clickDefaultPrevented
      || Boolean(openURL)
      || afterHref !== beforeHref
      || afterActive !== beforeActive
      || afterChecked !== beforeChecked
      || afterExpanded !== beforeExpanded
      || afterSelected !== beforeSelected
      || (link !== null && button === 0);

    const result = { point: [pt.x, pt.y], mutated };
    if (openURL) result.openURL = openURL;
    if (afterChecked) result.value = afterChecked;
    return result;
  }

  const TRUE_WORDS = new Set(['on', 'true', 'yes', 'checked', 'check', 'enable', 'enabled', '1']);
  const FALSE_WORDS = new Set(['off', 'false', 'no', 'unchecked', 'uncheck', 'disable', 'disabled', '0']);

  function editableTarget(el) {
    const tag = el.localName;
    if (tag === 'input' || tag === 'textarea' || tag === 'select' || el.isContentEditable) return el;
    const inner = el.querySelectorAll('input:not([type="hidden"]), textarea, select, [contenteditable="true"], [contenteditable=""]');
    return inner.length === 1 ? inner[0] : null;
  }

  function setNativeValue(el, value) {
    const proto = el.localName === 'textarea' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
    const desc = Object.getOwnPropertyDescriptor(proto, 'value');
    if (desc && desc.set) desc.set.call(el, value);
    else el.value = value;
  }

  function typeText(msg) {
    const found = resolve(msg);
    const control = found.localName === 'label' ? labelledHiddenControl(found) : null;
    const el = control || editableTarget(found);
    if (!el) throw new PageError('not_editable', 'That element does not take text.');
    if (isSecretField(el)) throw new PageError('password_field', 'Benson never fills password fields.');
    if (isDisabled(el)) throw new PageError('disabled', 'That field is turned off (disabled).');
    if (el.readOnly) throw new PageError('not_editable', 'That field is read-only.');
    const text = String(msg.text == null ? '' : msg.text);
    const replace = msg.replace !== false;
    const tag = el.localName;
    const type = (el.type || '').toLowerCase();

    if (tag === 'select') return selectOption({ ...msg, option: text }, el);
    if (tag === 'input' && (type === 'checkbox' || type === 'radio')) {
      const want = norm(text);
      const turnOn = TRUE_WORDS.has(want) ? true : FALSE_WORDS.has(want) ? false : null;
      if (turnOn === null) throw new PageError('bad_request', 'Use on or off for a checkbox.');
      if (el.checked !== turnOn) {
        if (type === 'radio' && !turnOn) throw new PageError('unsupported', 'Choose another option to turn this one off.');
        return click({ id: msg.id, docId: msg.docId });
      }
      return { value: checkedState(el), unchanged: true };
    }
    ensureInView(el);
    const doc = el.ownerDocument;
    el.focus({ preventScroll: true });

    if (tag === 'input' && (type === 'range' || type === 'color' || type === 'date' || type === 'time'
      || type === 'datetime-local' || type === 'month' || type === 'week')) {
      setNativeValue(el, text);
      el.dispatchEvent(new Event('input', { bubbles: true }));
      el.dispatchEvent(new Event('change', { bubbles: true }));
      return { length: String(el.value).length };
    }

    if (tag === 'input' || tag === 'textarea') {
      const before = el.value;
      if (replace) {
        try { el.select(); } catch (_) { /* some input types cannot select */ }
      } else {
        try {
          const end = el.value.length;
          el.setSelectionRange(end, end);
        } catch (_) { /* type without a caret */ }
      }
      let ok = false;
      try {
        ok = text.length === 0 ? doc.execCommand('delete', false) : doc.execCommand('insertText', false, text);
      } catch (_) {
        ok = false;
      }
      const expected = replace ? text : before + text;
      if (!ok || (el.value === before && expected !== before)) {
        setNativeValue(el, expected);
        el.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: text }));
      }
      el.dispatchEvent(new Event('change', { bubbles: true }));
      return { length: String(el.value).length, matches: el.value === expected };
    }

    if (el.isContentEditable) {
      // Rich editors (Draft.js, ProseMirror, Lexical, Slate, Notion, Gmail, Slack) break if `textContent` is
      // overwritten directly. Only use `execCommand`, verify the editor text actually updated, and otherwise
      // throw `unsupported` so Benson falls back cleanly to OS focus + paste/type.
      const before = clean(el.innerText || el.textContent || '', 400);
      const sel = doc.getSelection();
      const range = doc.createRange();
      range.selectNodeContents(el);
      if (!replace) range.collapse(false);
      sel.removeAllRanges();
      sel.addRange(range);
      let ok = false;
      try {
        ok = text.length === 0 ? doc.execCommand('delete', false) : doc.execCommand('insertText', false, text);
      } catch (_) {
        ok = false;
      }
      const after = clean(el.innerText || el.textContent || '', 400);
      const expectedSnippet = clean(text, 400);
      const verified = ok && (
        (expectedSnippet.length === 0 && after.length === 0)
        || (expectedSnippet.length > 0 && (after !== before || (replace && after === expectedSnippet)))
      );
      if (!verified) {
        throw new PageError('unsupported', 'Rich editor did not accept synthetic text; use OS focus and paste/type.');
      }
      return { length: (el.innerText || '').length, matches: true };
    }
    throw new PageError('not_editable', 'That element does not take text.');
  }

  function selectOption(msg, knownSelect) {
    const el = knownSelect || resolve(msg);
    const sel = el.localName === 'select' ? el : el.querySelector('select');
    if (!sel) throw new PageError('unsupported', 'That is not a drop-down list. Click it, then click the option.');
    if (isDisabled(sel)) throw new PageError('disabled', 'That list is turned off (disabled).');
    const want = norm(msg.option);
    if (!want) throw new PageError('bad_request', 'Say which option to choose.');
    const options = Array.from(sel.options);
    const label = (o) => norm(o.label || o.text);
    const match = options.find((o) => label(o) === want)
      || options.find((o) => norm(o.value) === want)
      || options.find((o) => label(o).startsWith(want))
      || options.find((o) => label(o).includes(want));
    if (!match) {
      const names = options.slice(0, 25).map((o) => clean(o.label || o.text, 40)).join(', ');
      throw new PageError('not_found', `No option "${clean(msg.option, 60)}". Options: ${names}`);
    }
    if (match.disabled) throw new PageError('disabled', 'That option is turned off (disabled).');
    sel.focus({ preventScroll: true });
    if (sel.multiple) match.selected = true;
    else sel.value = match.value;
    sel.dispatchEvent(new Event('input', { bubbles: true }));
    sel.dispatchEvent(new Event('change', { bubbles: true }));
    return { selected: clean(match.label || match.text, 120) };
  }

  function focusElement(msg) {
    const el = resolve(msg);
    ensureInView(el);
    const target = editableTarget(el) || focusTargetFor(el) || el;
    if (target.focus) target.focus({ preventScroll: true });
    return { focused: deepActiveElement() === target };
  }

  function scrollable(el) {
    const s = el.ownerDocument.defaultView.getComputedStyle(el);
    const canY = /(auto|scroll|overlay)/.test(s.overflowY) && el.scrollHeight > el.clientHeight + 1;
    const canX = /(auto|scroll|overlay)/.test(s.overflowX) && el.scrollWidth > el.clientWidth + 1;
    return canY || canX;
  }

  function scrollTargetFrom(node) {
    for (let n = node; n; n = composedParent(n)) {
      if (n.nodeType !== Node.ELEMENT_NODE) continue;
      const doc = n.ownerDocument;
      if (n === doc.body || n === doc.documentElement) return doc.scrollingElement || doc.documentElement;
      if (scrollable(n)) return n;
    }
    return document.scrollingElement || document.documentElement;
  }

  function deepHitTop(x, y) {
    // Through same-origin iframes as well as shadow roots.
    let doc = document;
    let lx = x;
    let ly = y;
    let hit = deepHit(doc, lx, ly);
    for (let i = 0; hit && (hit.localName === 'iframe' || hit.localName === 'frame') && i < 8; i++) {
      let inner = null;
      try { inner = hit.contentDocument; } catch (_) { inner = null; }
      if (!inner) break;
      const r = hit.getBoundingClientRect();
      lx -= r.left + hit.clientLeft;
      ly -= r.top + hit.clientTop;
      doc = inner;
      hit = deepHit(doc, lx, ly);
    }
    return hit;
  }

  function scrollPage(msg) {
    const dx = Number(msg.dx) || 0;
    const dy = Number(msg.dy) || 0;
    let target;
    if (msg.id) {
      const el = resolve(msg);
      if (!dx && !dy) {
        el.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
        return { moved: true };
      }
      target = scrollable(el) ? el : scrollTargetFrom(composedParent(el));
    } else if (Number.isFinite(Number(msg.x)) && Number.isFinite(Number(msg.y))) {
      target = scrollTargetFrom(deepHitTop(Number(msg.x), Number(msg.y)));
    } else {
      target = document.scrollingElement || document.documentElement;
    }
    const beforeX = target.scrollLeft;
    const beforeY = target.scrollTop;
    target.scrollBy({ left: dx, top: dy, behavior: 'instant' });
    // A page whose main element does not scroll (an app shell): try the scrolling area in the middle.
    if (target.scrollLeft === beforeX && target.scrollTop === beforeY && !msg.id && msg.x === undefined) {
      const middle = scrollTargetFrom(deepHitTop(window.innerWidth / 2, window.innerHeight / 2));
      if (middle && middle !== target) {
        const mx = middle.scrollLeft;
        const my = middle.scrollTop;
        middle.scrollBy({ left: dx, top: dy, behavior: 'instant' });
        return { moved: middle.scrollLeft !== mx || middle.scrollTop !== my };
      }
    }
    return { moved: target.scrollLeft !== beforeX || target.scrollTop !== beforeY };
  }

  function inspect(msg) {
    const el = resolve(msg);
    const control = el.localName === 'label' ? labelledHiddenControl(el) : null;
    const role = control ? (control.type === 'radio' ? 'radio' : 'checkbox') : (roleOf(el) || 'button');
    if (isSecretField(el)) return { role, secret: true };
    const out = { role };
    const value = valueOf(control || el, role);
    if (value !== undefined) out.value = value;
    Object.assign(out, stateOf(el, role, control, deepActiveElement()));
    return out;
  }

  function readText(msg) {
    const max = Math.max(200, Math.min(200000, Number(msg.maxChars) || 8000));
    const parts = [];
    const add = (doc) => {
      if (doc && doc.body) parts.push(doc.body.innerText || '');
    };
    add(document);
    for (const f of document.querySelectorAll('iframe, frame')) {
      try {
        const r = f.getBoundingClientRect();
        if (r.width > 40 && r.height > 40 && f.contentDocument) add(f.contentDocument);
      } catch (_) { /* cross-origin */ }
    }
    const text = parts.join('\n').replace(/[ \t]+\n/g, '\n').replace(/\n{3,}/g, '\n\n').trim();
    const truncated = text.length > max;
    return { text: truncated ? text.slice(0, max) : text, truncated, title: document.title, url: location.href };
  }

  /**
   * Loaded, then no new page structure for `quietMs`. A page that keeps changing after it loaded (a live
   * feed, a ticker) counts as settled after `busyMs`, with `quiet: false`.
   */
  function settle(msg) {
    const quietMs = Math.max(50, Math.min(3000, Number(msg.quietMs) || 300));
    const timeoutMs = Math.max(100, Math.min(15000, Number(msg.timeoutMs) || 4000));
    const busyMs = Math.max(quietMs, Math.min(10000, Number(msg.busyMs) || 1500));
    return new Promise((done) => {
      const start = performance.now();
      let last = start;
      let loadedAt = document.readyState === 'complete' ? start : null;
      let finished = false;
      // Only structure changes count: a clock or an animation should not hold the page "busy".
      const observer = new MutationObserver((records) => {
        if (records.some((r) => r.type === 'childList')) last = performance.now();
      });
      observer.observe(document, { subtree: true, childList: true });
      const onLoad = () => { last = performance.now(); };
      window.addEventListener('load', onLoad);
      const timer = setInterval(() => {
        const now = performance.now();
        if (loadedAt === null && document.readyState === 'complete') loadedAt = now;
        if (loadedAt !== null && now - last >= quietMs) finish(true, true);
        else if (loadedAt !== null && now - loadedAt >= busyMs) finish(true, false);
        else if (now - start >= timeoutMs) finish(false, false);
      }, 40);
      function finish(settled, quiet) {
        if (finished) return;
        finished = true;
        observer.disconnect();
        clearInterval(timer);
        window.removeEventListener('load', onLoad);
        done({ settled, quiet, readyState: document.readyState, waitedMs: Math.round(performance.now() - start) });
      }
    });
  }

  // ---------------------------------------------------------------- messages

  const COMMANDS = {
    ping: () => ({ docId: DOC_ID, readyState: document.readyState }),
    snapshot,
    click,
    type: typeText,
    select: (msg) => selectOption(msg),
    focus: focusElement,
    scroll: scrollPage,
    inspect,
    readText,
    settle
  };

  const listener = (msg, sender, sendResponse) => {
    if (!msg || sender.id !== chrome.runtime.id || typeof msg.cmd !== 'string') return false;
    const run = COMMANDS[msg.cmd];
    if (!run) return false;
    Promise.resolve()
      .then(() => run(msg))
      .then(
        (result) => sendResponse({ ok: true, result }),
        (err) => sendResponse({
          ok: false,
          error: { code: (err && err.code) || 'internal', message: String((err && err.message) || err).slice(0, 500) }
        })
      );
    return true;
  };

  chrome.runtime.onMessage.addListener(listener);
  globalThis.__bensonPageAgent = {
    listener,
    docId: DOC_ID,
    snapshot,
    click,
    typeText,
    snapshotSubframe: (maxElements) => snapshot({ maxElements: maxElements || 40 })
  };
})();
