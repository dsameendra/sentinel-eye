// A small DOM for the web tests (U-82, U-83): enough to run the real view modules under node and read what they
// put on screen. No npm dependency. Not a test itself.
//    import { installDom } from './web_minidom.mjs';
const VOID = new Set(['area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'link', 'meta', 'source', 'track', 'wbr',
  'path', 'circle', 'rect', 'line', 'polyline', 'polygon', 'ellipse', 'use']);
const decode = (s) => s.replace(/&(lt|gt|quot|amp|#39|nbsp);/g, (_, e) => ({ lt: '<', gt: '>', quot: '"', amp: '&', '#39': "'", nbsp: ' ' }[e]));
const camel = (s) => s.replace(/-([a-z])/g, (_, c) => c.toUpperCase());
const kebab = (s) => s.replace(/[A-Z]/g, (c) => '-' + c.toLowerCase());

export class Evt {
  constructor(type, init = {}) { Object.assign(this, { type, bubbles: true, defaultPrevented: false, _stop: false }, init); }
  preventDefault() { this.defaultPrevented = true; }
  stopPropagation() { this._stop = true; }
  stopImmediatePropagation() { this._stop = true; }
}

class Target {
  constructor() { this.listeners = {}; }
  addEventListener(type, fn) { (this.listeners[type] ||= []).push(fn); }
  removeEventListener(type, fn) { this.listeners[type] = (this.listeners[type] || []).filter((f) => f !== fn); }
  dispatchEvent(ev) {
    if (!ev.target) ev.target = this;
    for (let n = this; n && !ev._stop; n = ev.bubbles === false ? null : n.parentNode) {
      ev.currentTarget = n;
      for (const fn of [...(n.listeners[ev.type] || [])]) fn.call(n, ev);
      n['on' + ev.type]?.call(n, ev);
    }
    return !ev.defaultPrevented;
  }
}

class Text {
  constructor(data) { this.data = data; this.parentNode = null; }
  get textContent() { return this.data; }
}

// ---------------------------------------------------------------- selectors: tag #id .class [a] [a=v] :scope, ' ' and '>'
function parseCompound(src) {
  const c = { tag: null, id: null, classes: [], attrs: [], scope: false, not: [] };
  const re = /^(?:(\*)|([a-zA-Z][\w-]*)|#([\w-]+)|\.([\w-]+)|\[([\w-]+)(?:([\^$*]?=)(?:"([^"]*)"|'([^']*)'|([^\]]*)))?\]|:not\(([^)]*)\)|:(scope)|::?[\w-]+(?:\([^)]*\))?)/;
  while (src) {
    const m = src.match(re);
    if (!m) throw new Error(`web_minidom: unsupported selector part "${src}"`);
    if (m[2]) c.tag = m[2].toUpperCase();
    else if (m[3]) c.id = m[3];
    else if (m[4]) c.classes.push(m[4]);
    else if (m[5]) c.attrs.push([m[5], m[6], m[7] ?? m[8] ?? m[9]]);
    else if (m[10] !== undefined) c.not.push(parseCompound(m[10]));
    else if (m[11]) c.scope = true;
    else if (!m[1]) c.not.push({ tag: '#NONE', classes: [], attrs: [], not: [] , never: true });
    src = src.slice(m[0].length);
  }
  return c;
}
function matchCompound(el, c, scope) {
  if (c.never) return false;
  if (c.scope && el !== scope) return false;
  if (c.tag && el.tagName.toUpperCase() !== c.tag) return false;
  if (c.id && el.getAttribute('id') !== c.id) return false;
  if (!c.classes.every((k) => el.classList.contains(k))) return false;
  if (c.not.some((n) => !n.never && matchCompound(el, n, scope))) return false;
  return c.attrs.every(([name, op, want]) => {
    const got = el.getAttribute(name);
    if (got == null) return false;
    if (!op) return true;
    return op === '=' ? got === want : op === '^=' ? got.startsWith(want) : op === '$=' ? got.endsWith(want) : got.includes(want);
  });
}
const tokens = (sel) => sel.trim().replace(/\s*>\s*/g, ' > ').match(/(?:\[[^\]]*\]|\([^)]*\)|[^\s\[\(])+/g);
function matches(el, selector, scope) {
  return selector.split(/,(?![^\[\(]*[\]\)])/).some((one) => {
    const parts = tokens(one);
    const walk = (node, i) => {
      if (!matchCompound(node, parseCompound(parts[i]), scope)) return false;
      if (i === 0) return true;
      if (parts[i - 1] === '>') return !!node.parentElement && walk(node.parentElement, i - 2);
      for (let a = node.parentElement; a; a = a.parentElement) if (walk(a, i - 1)) return true;
      return false;
    };
    return walk(el, parts.length - 1);
  });
}

export class Element extends Target {
  constructor(tag, doc) {
    super();
    this.tagName = tag.toUpperCase(); this.ownerDocument = doc; this.attrs = new Map(); this.childNodes = []; this.parentNode = null;
    const el = this;
    this.style = new Proxy({ setProperty(k, v) { this[k] = v; }, removeProperty(k) { delete this[k]; }, getPropertyValue(k) { return this[k] ?? ''; } },
      { get: (o, k) => (k in o ? o[k] : ''), set: (o, k, v) => { o[k] = v; return true; } });
    this.classList = {
      list: () => (el.getAttribute('class') || '').split(/\s+/).filter(Boolean),
      contains: (c) => el.classList.list().includes(c),
      add: (...c) => el.setAttribute('class', [...new Set([...el.classList.list(), ...c])].join(' ')),
      remove: (...c) => el.setAttribute('class', el.classList.list().filter((x) => !c.includes(x)).join(' ')),
      toggle: (c, on = !el.classList.contains(c)) => { on ? el.classList.add(c) : el.classList.remove(c); return on; },
    };
    this.dataset = new Proxy({}, {
      get: (_, k) => el.getAttribute('data-' + kebab(String(k))) ?? undefined,
      set: (_, k, v) => { el.setAttribute('data-' + kebab(String(k)), String(v)); return true; },
      has: (_, k) => el.hasAttribute('data-' + kebab(String(k))),
      deleteProperty: (_, k) => { el.removeAttribute('data-' + kebab(String(k))); return true; },
      ownKeys: () => [...el.attrs.keys()].filter((a) => a.startsWith('data-')).map((a) => camel(a.slice(5))),
      getOwnPropertyDescriptor: () => ({ enumerable: true, configurable: true }),
    });
  }
  get parentElement() { return this.parentNode instanceof Element ? this.parentNode : null; }
  get children() { return this.childNodes.filter((n) => n instanceof Element); }
  get firstChild() { return this.childNodes[0] || null; }
  get firstElementChild() { return this.children[0] || null; }
  get lastElementChild() { return this.children.at(-1) || null; }
  get isConnected() { for (let n = this; n; n = n.parentNode) if (n === this.ownerDocument.documentElement) return true; return false; }
  getAttribute(k) { return this.attrs.has(k) ? this.attrs.get(k) : null; }
  setAttribute(k, v) { this.attrs.set(k, String(v)); }
  removeAttribute(k) { this.attrs.delete(k); }
  hasAttribute(k) { return this.attrs.has(k); }
  toggleAttribute(k, on = !this.hasAttribute(k)) { on ? this.setAttribute(k, '') : this.removeAttribute(k); return on; }
  _adopt(n) {
    if (typeof n === 'string') n = new Text(n);
    n.parentNode?.removeChild(n);
    n.parentNode = this;
    return n;
  }
  append(...nodes) { for (const n of nodes) this.childNodes.push(this._adopt(n)); }
  appendChild(n) { this.append(n); return n; }
  prepend(...nodes) { this.childNodes.unshift(...nodes.map((n) => this._adopt(n))); }
  insertBefore(n, ref) {
    const node = this._adopt(n), i = ref ? this.childNodes.indexOf(ref) : -1;
    this.childNodes.splice(i < 0 ? this.childNodes.length : i, 0, node);
    return node;
  }
  removeChild(n) { const i = this.childNodes.indexOf(n); if (i >= 0) this.childNodes.splice(i, 1); n.parentNode = null; return n; }
  remove() { this.parentNode?.removeChild(this); }
  replaceChildren(...nodes) { for (const n of [...this.childNodes]) this.removeChild(n); this.append(...nodes); }
  contains(n) { for (; n; n = n.parentNode) if (n === this) return true; return false; }
  get textContent() { return this.childNodes.map((n) => n.textContent).join(''); }
  set textContent(v) { this.replaceChildren(String(v ?? '')); }
  get innerText() { return this.textContent; }
  set innerHTML(html) { this.replaceChildren(...parse(String(html), this.ownerDocument)); }
  get innerHTML() { return this.childNodes.map((n) => (n instanceof Text ? n.data : n.outerHTML)).join(''); }
  set outerHTML(html) {
    for (const n of parse(String(html), this.ownerDocument)) this.parentNode.insertBefore(n, this);
    this.remove();
  }
  get outerHTML() {
    const tag = this.tagName.toLowerCase(), attrs = [...this.attrs].map(([k, v]) => ` ${k}="${v}"`).join('');
    return `<${tag}${attrs}>${VOID.has(tag) ? '' : this.innerHTML + `</${tag}>`}`;
  }
  insertAdjacentHTML(where, html) {
    const nodes = parse(String(html), this.ownerDocument);
    if (where === 'beforeend') this.append(...nodes);
    else if (where === 'afterbegin') this.prepend(...nodes);
    else for (const n of nodes) this.parentNode.insertBefore(n, where === 'beforebegin' ? this : this.parentNode.childNodes[this.parentNode.childNodes.indexOf(this) + 1]);
  }
  matches(sel) { return matches(this, sel, this); }
  closest(sel) { for (let n = this; n instanceof Element; n = n.parentNode) if (matches(n, sel, this)) return n; return null; }
  querySelectorAll(sel) {
    const out = [];
    const walk = (n) => { for (const c of n.children) { if (matches(c, sel, this)) out.push(c); walk(c); } };
    walk(this);
    return out;
  }
  querySelector(sel) { return this.querySelectorAll(sel)[0] || null; }
  getElementsByTagName(tag) { return this.querySelectorAll(tag); }
  click() { this.dispatchEvent(new Evt('click', { detail: 0, button: 0 })); }
  focus() { this.ownerDocument.activeElement = this; }
  blur() {}
  select() {}
  scrollIntoView() {}
  getBoundingClientRect() { return { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0, x: 0, y: 0 }; }
  getClientRects() { return []; }
  getContext() { return { drawImage() {}, clearRect() {}, fillRect() {} }; }
  animate() { return { finished: Promise.resolve(), cancel() {}, onfinish: null }; }
  requestFullscreen() { return Promise.resolve(); }
  play() { return Promise.resolve(); }
  pause() {}
  get offsetWidth() { return 0; }
  get offsetHeight() { return 0; }
  get clientWidth() { return 0; }
  get clientHeight() { return 0; }
}
for (const [prop, attr] of [['id', 'id'], ['className', 'class'], ['title', 'title'], ['name', 'name'], ['type', 'type'], ['href', 'href'], ['src', 'src'], ['placeholder', 'placeholder']]) {
  Object.defineProperty(Element.prototype, prop, { get() { return this.getAttribute(attr) ?? ''; }, set(v) { this.setAttribute(attr, v); }, configurable: true });
}
for (const [prop, attr] of [['hidden', 'hidden'], ['disabled', 'disabled'], ['checked', 'checked'], ['selected', 'selected'], ['draggable', 'draggable'], ['inert', 'inert']]) {
  Object.defineProperty(Element.prototype, prop, { get() { return this.hasAttribute(attr); }, set(v) { this.toggleAttribute(attr, !!v); }, configurable: true });
}
Object.defineProperty(Element.prototype, 'tabIndex', { get() { return +(this.getAttribute('tabindex') ?? 0); }, set(v) { this.setAttribute('tabindex', v); }, configurable: true });
Object.defineProperty(Element.prototype, 'value', {
  get() {
    if (this._value !== undefined) return this._value;
    if (this.tagName === 'SELECT') { const o = this.querySelectorAll('option'); return (o.find((x) => x.selected) || o[0])?.value ?? ''; }
    if (this.tagName === 'TEXTAREA') return this.textContent;
    return this.getAttribute('value') ?? (this.tagName === 'OPTION' ? this.textContent : '');
  },
  set(v) { this._value = String(v); },
  configurable: true,
});

function parse(html, doc) {
  const root = new Element('template', doc), stack = [root];
  const re = /<!--[\s\S]*?-->|<\/([\w-]+)\s*>|<([\w-]+)((?:\s+[^\s"'=<>\/]+(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s"'=<>`]+))?)*)\s*(\/?)>|([^<]+|<)/g;
  let m;
  while ((m = re.exec(html))) {
    const top = stack.at(-1);
    if (m[1]) {
      const i = stack.findLastIndex((e) => e.tagName === m[1].toUpperCase());
      if (i > 0) stack.length = i;
    } else if (m[2]) {
      const el = new Element(m[2], doc);
      for (const a of m[3].matchAll(/([^\s"'=<>\/]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/g)) el.setAttribute(a[1], decode(a[2] ?? a[3] ?? a[4] ?? ''));
      top.append(el);
      if (!m[4] && !VOID.has(m[2].toLowerCase())) stack.push(el);
    } else if (m[5]) top.append(new Text(decode(m[5])));
  }
  const nodes = [...root.childNodes];
  root.replaceChildren();
  return nodes;
}

class Document extends Target {
  constructor() {
    super();
    this.documentElement = new Element('html', this);
    this.head = new Element('head', this);
    this.body = new Element('body', this);
    this.documentElement.append(this.head, this.body);
    this.documentElement.parentNode = this;
    this.activeElement = this.body;
    this.hidden = false;
    this.fullscreenElement = null;
  }
  createElement(tag) { return new Element(tag, this); }
  createElementNS(_, tag) { return new Element(tag, this); }
  createTextNode(t) { return new Text(t); }
  createDocumentFragment() { return new Element('template', this); }
  querySelectorAll(sel) { return [this.documentElement, ...this.documentElement.querySelectorAll(sel)].filter((e) => e.matches(sel)); }
  querySelector(sel) { return this.querySelectorAll(sel)[0] || null; }
  getElementById(id) { return this.querySelector('#' + id); }
  exitFullscreen() { return Promise.resolve(); }
}

export const memoryStorage = () => {
  const m = new Map();
  return { getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k), clear: () => m.clear() };
};

/** A fresh document and window globals. `calls` records what the page asked of location. */
export function installDom({ hash = '', storage = memoryStorage() } = {}) {
  const document = new Document();
  const calls = { assign: [], reload: 0 };
  const win = new Target();
  const location = {
    protocol: 'http:', host: 'sentinel.test', origin: 'http://sentinel.test', pathname: '/', search: '', _hash: hash,
    get hash() { return this._hash; },
    set hash(v) { const next = v.startsWith('#') ? v : '#' + v; if (next !== this._hash) { this._hash = next; queueMicrotask(() => win.dispatchEvent(new Evt('hashchange', { bubbles: false }))); } },
    get href() { return this.origin + this.pathname + this.search + this._hash; },
    assign: (u) => calls.assign.push(u), replace: (u) => calls.assign.push(u), reload: () => { calls.reload++; },
  };
  const define = (name, value) => Object.defineProperty(globalThis, name, { value, configurable: true, writable: true });
  const observer = class { observe() {} unobserve() {} disconnect() {} };
  Object.assign(win, { document, location, isSecureContext: true, innerWidth: 1280, innerHeight: 800, devicePixelRatio: 1,
    matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} }),
    getComputedStyle: () => ({ getPropertyValue: () => '', display: 'block', visibility: 'visible' }) });
  for (const k of ['innerWidth', 'innerHeight', 'devicePixelRatio', 'isSecureContext']) define(k, win[k]);
  define('window', win);
  define('document', document);
  define('location', location);
  define('history', { replaceState: (_s, _t, h) => { location._hash = h; }, pushState: (_s, _t, h) => { location._hash = h; }, back() {} });
  define('localStorage', storage);
  define('sessionStorage', memoryStorage());
  define('navigator', { userAgent: 'node-test', language: 'en', maxTouchPoints: 0 });
  define('matchMedia', win.matchMedia);
  define('getComputedStyle', win.getComputedStyle);
  define('addEventListener', (...a) => win.addEventListener(...a));
  define('removeEventListener', (...a) => win.removeEventListener(...a));
  define('dispatchEvent', (e) => win.dispatchEvent(e));
  define('IntersectionObserver', observer);
  define('ResizeObserver', observer);
  define('MutationObserver', observer);
  define('requestAnimationFrame', () => 0);
  define('cancelAnimationFrame', () => {});
  define('Element', Element);
  define('HTMLElement', Element);
  define('Node', Element);
  define('Event', Evt);
  define('CustomEvent', Evt);
  return { document, location, calls, window: win, storage };
}

/** A fetch that answers from `routes`: (method, path, body) => {status?, body} | 'offline' | {raw}. */
export function fakeFetch(routes) {
  const requests = [];
  Object.defineProperty(globalThis, 'fetch', { configurable: true, writable: true, value: async (url, opts = {}) => {
    const req = { method: opts.method || 'GET', path: String(url), body: opts.body ? JSON.parse(opts.body) : undefined };
    requests.push(req);
    const r = routes(req.method, req.path, req.body) ?? { status: 404, body: { detail: 'Not found' } };
    if (r === 'offline') throw new TypeError('Failed to fetch');
    const status = r.status || 200;
    return { ok: status < 400, status, statusText: r.statusText || `HTTP ${status}`,
      json: async () => (r.raw !== undefined ? JSON.parse(r.raw) : JSON.parse(JSON.stringify(r.body))) };
  } });
  return requests;
}
