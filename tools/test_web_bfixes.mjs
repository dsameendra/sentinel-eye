// Web bug fixes (U-83): B-003 shortcut overlay, B-006 and B-008 permission-aware actions, B-007 audit labels,
// B-011 starting-preset dropdown, B-012 channel name length. Runs the real views over tools/web_minidom.mjs.
//    node tools/test_web_bfixes.mjs
import { readFileSync } from 'node:fs';
import { registerHooks } from 'node:module';
import { setImmediate as nextTurn } from 'node:timers/promises';
import { installDom, fakeFetch, memoryStorage, Evt } from './web_minidom.mjs';

// Live tiles open video streams; a stand-in keeps the wall without them.
const TILE_STUB = `export const hevcUsable = () => false;
export const streamName = () => 'stream';
export class Tile {
  constructor(...args) {
    this.el = document.createElement('div');
    this.cam = args.find((a) => a && a.channel !== undefined) || {};
    this.id = this.cam.id;
    return new Proxy(this, { get: (t, k) => (k in t || typeof k === 'symbol' || k === 'then' ? t[k] : () => {}) });
  }
}`;
registerHooks({
  resolve(spec, context, next) {
    if (spec === './tile.js') return { url: 'stub:tile', shortCircuit: true };
    return next(spec, context);
  },
  load(url, context, next) {
    if (url === 'stub:tile') return { format: 'module', source: TILE_STUB, shortCircuit: true };
    return next(url, context);
  },
});

let passed = 0, failed = 0;
const check = (name, ok, extra = '') => {
  if (ok) passed++; else failed++;
  console.log(`${ok ? 'PASS' : 'FAIL'} ${name}${extra ? `  [${extra}]` : ''}`);
};
process.on('unhandledRejection', (e) => check('nothing is left unhandled', false, String(e?.stack || e).split('\n').slice(0, 3).join(' | ')));
const settle = async () => { for (let i = 0; i < 30; i++) await nextTurn(); };
const clone = (v) => JSON.parse(JSON.stringify(v));
/** One section failing to run is a failure of that section, not of the whole file. */
const section = async (name, fn) => {
  try { await fn(); } catch (e) { check(`${name}: ran to the end`, false, String(e.stack || e).split('\n').slice(0, 3).join(' | ')); }
};

const schema = JSON.parse(readFileSync(new URL('../mac/SentinelCore/Tests/Fixtures/settings_schema.json', import.meta.url), 'utf8'));
const DISPLAY = schema.schema.properties.display.default;
const ACCEPTED_PRESETS = schema.schema.$defs.Display.properties.enhance_default_preset.enum;
const cam = (n, name) => ({ id: `c${n}`, channel: n, name, enabled: true, sub_fps: 'auto', main_fps: 'auto', sub_path: '', main_path: '', playback_path: '', aspect: 'auto' });
const SETTINGS = {
  connection: { host: '192.0.2.10', rtsp_port: 554, http_port: 80, username: 'user', password: '', key: '', has_password: true, has_key: false,
    encrypted: false, channel_zero: false, channel_zero_path: '', configured: true },
  channels: [cam(1, 'Gate'), cam(2, 'Yard')],
  display: { ...DISPLAY, order: ['c1', 'c2'], layout: '2x2' },
};
const person = (role, id = 7) => ({ auth_enabled: true, via: 'session', role, user: { id, username: 'sam', kind: 'person' } });
const bypass = { auth_enabled: true, via: 'bypass', role: 'operator', user: null };
const signInOff = { auth_enabled: false, via: 'none', role: 'admin', user: null };
const RANK = { viewer: 0, operator: 1, admin: 2 };

/** A fresh page and the ctx main.js gives every view. */
function page({ me = signInOff, storage, settings = SETTINGS, hash = '' } = {}) {
  const dom = installDom({ hash, storage: storage || memoryStorage() });
  const modal = dom.document.createElement('div');
  modal.id = 'modal-root';
  const toasts = dom.document.createElement('div');
  toasts.id = 'toasts';
  const root = dom.document.createElement('div');
  dom.document.body.append(root, modal, toasts);
  const s = clone(settings);
  const saved = [];
  const ctx = {
    settings: () => s, me: () => me, can: (role) => RANK[me.role] >= RANK[role], prevHash: () => null, refreshMe: async () => me,
    tvMode: () => false, tvTheme: () => 'dark', setTvTheme() {}, setTvMode() {}, armTvFullscreen() {}, consumeTvFullscreen: () => false,
    tvQuality: () => 'sub', setTvQuality() {}, tvLayout: () => '1x1', setTvLayout() {}, overviewOn: () => false, setOverviewOn() {},
    applyTheme() {}, go() {}, replace() {},
    // The server refuses a viewer's PUT /api/display (auth_api.py role operator).
    saveDisplay: async (d) => {
      saved.push(clone(d));
      if (me.role === 'viewer') throw new Error("Your account can't do that");
      return clone(d);
    },
    saveAll: async (d) => d,
  };
  return { ...dom, root, ctx, saved, settings: s };
}
let version = 0;
const fresh = async (module) => import(`../web/js/${module}?v=${++version}`);   // as after a page load

// ---------------------------------------------------------------- B-003: the "?" overlay lists what is bound
await section('B-003', async () => {
  const p = page();
  fakeFetch(() => ({ body: {} }));
  const { shortcutsDialog } = await import('../web/js/ui.js');
  shortcutsDialog();
  const dialog = p.document.getElementById('modal-root');
  const rows = [...new Set(dialog.querySelectorAll('kbd').map((k) => k.parentElement))].map((row) => {
    const keys = row.querySelectorAll('kbd').map((k) => k.textContent.trim());
    const label = row.textContent.replace(/\s+/g, ' ');
    let heading = '';
    for (let n = row; n && n !== dialog && !heading; n = n.parentElement) heading = n.querySelector('h3, h4')?.textContent || '';
    return { keys, label, context: `${heading} ${label}` };
  });
  const about = (re) => rows.filter((r) => re.test(r.context));
  const has = (list, key) => list.some((r) => r.keys.some((k) => (key instanceof RegExp ? key.test(k) : k === key)));
  const text = dialog.textContent.replace(/\s+/g, ' ');

  check('B-003 baseline: the overlay opens with the Playback jumps', has(rows, 'Shift') && has(rows, 'Space'), `${rows.length} rows`);
  check('B-003 lists "?" itself', has(rows, '?'));
  check('B-003 lists "/" for searching Events', has(about(/search/i), '/'));
  const timeline = about(/timeline/i);
  check('B-003 lists the timeline arrows', has(timeline, '←') && has(timeline, '→'));
  check('B-003 lists the timeline Page Up / Page Down', has(timeline, /^(page ?up|pg ?up|⇞)$/i) && has(timeline, /^(page ?down|pg ?dn|⇟)$/i));
  check('B-003 lists the timeline zoom keys', has(timeline, '+') && has(timeline, /^[-–−]$/));
  const trim = about(/trim/i);
  check('B-003 lists the export trim-handle nudges', has(trim, '←') && has(trim, '→'));
  const enhancer = about(/enhanc/i);
  check('B-003 lists the enhancer keys: Space, rotate [ ], Enter', has(enhancer, 'Space') && has(enhancer, '[') && has(enhancer, ']') && has(enhancer, 'Enter'));
  check('B-003 the enhancer rows say what [ ] and Enter do', /rotat/i.test(text) && /read/i.test(text));
  check('B-003 no claim that the shortcuts only work on Live or Playback', !/works on any live or playback screen/i.test(text));
  check('B-003 does not claim an End key (not implemented, B-018)', !has(rows, 'End'));
  check('B-003 does not claim Home for the timeline (B-018)', !has(timeline, 'Home'));
  check('B-003 keeps the Overview bookmark note (F-011)', /B bookmarks every camera at once/i.test(text));
  p.document.dispatchEvent(new Evt('keydown', { key: 'Escape' }));
  check('B-003 Esc still closes it', !dialog.querySelector('kbd'));
});

// ---------------------------------------------------------------- B-007: every audit action has a label
await section('B-007', async () => {
  const p = page({ me: person('admin') });
  const actions = ['bookmark.create', 'bookmark.update', 'events.export_csv', 'export.cancel'];
  fakeFetch((_m, path) => {
    if (path.includes('/admin/config')) return { body: { require_2fa_admin: false, session_hours: 12, remember_days: 30, bypass_cidrs: [], bypass_role: 'viewer', trusted_proxies: [], warnings: [] } };
    if (path.includes('/admin/audit')) return { body: actions.map((action) => ({ ts: 1_763_000_000, actor: 'sam', action, target: '', ip: '192.0.2.20' })) };
    return { body: [] };
  });
  const { SecurityPanel } = await fresh('security.js');
  new SecurityPanel(p.root, p.ctx);
  await settle();
  const what = p.root.querySelectorAll('tr').map((tr) => tr.querySelectorAll('td')[2]?.textContent.trim()).filter(Boolean);
  check('B-007 baseline: the activity log renders', what.includes('Added a bookmark'), what.join(' / '));
  for (const [action, label] of [['bookmark.update', 'Edited a bookmark'], ['events.export_csv', 'Exported events as CSV'], ['export.cancel', 'Cancelled an export']]) {
    check(`B-007 ${action} reads "${label}"`, what.includes(label) && !what.includes(action), what.join(' / '));
  }
});

// ---------------------------------------------------------------- B-011 and B-012: Settings offers only valid input
await section('B-011', async () => {
  const p = page();
  fakeFetch(() => ({ status: 500, body: { detail: 'not part of this test' } }));   // the AI model list
  const { SettingsView } = await fresh('settings.js');
  new SettingsView(p.root, p.ctx, 'enhancement');
  await settle();
  const values = p.root.querySelectorAll('select[data-b="display.enhance_default_preset"] option').map((o) => o.getAttribute('value'));
  check('B-011 the server accepts seven starting presets (committed schema)', ACCEPTED_PRESETS.length === 7, ACCEPTED_PRESETS.join());
  check('B-011 the dropdown offers exactly those seven', values.slice().sort().join() === ACCEPTED_PRESETS.slice().sort().join(), values.join());
  check('B-011 Night IR clarity is not offered as a starting preset', values.length > 0 && !values.includes('nightclarity'));
  const { PRESETS } = await import('../web/js/enhance.js');
  const { enhancePanelHTML } = await import('../web/js/enhancePanel.js');
  check('B-011 Night IR clarity stays a live preset (F-060)', !!PRESETS.nightclarity && enhancePanelHTML().includes('nightclarity'));
});

await section('B-012', async () => {
  const p = page();
  fakeFetch(() => ({ status: 500, body: { detail: 'not part of this test' } }));   // the AI model list
  const { SettingsView } = await fresh('settings.js');
  const view = new SettingsView(p.root, p.ctx, 'channels');
  await settle();
  const inputs = p.root.querySelectorAll('input[aria-label="Name"]');
  check('B-012 baseline: a name field per channel', inputs.length === 2, String(inputs.length));
  check('B-012 the name field stops at 40 characters', inputs.length > 0 && inputs.every((i) => i.getAttribute('maxlength') === '40'), inputs.map((i) => i.getAttribute('maxlength')).join());
  view.draft.channels[0].name = 'x'.repeat(40);
  check('B-012 40 characters is accepted', !view.errors()['ch.c1.name']);
  view.draft.channels[0].name = 'x'.repeat(41);
  check('B-012 a longer name already stored is still reported', view.errors()['ch.c1.name'] === 'Max 40 characters');
  view.destroy();
});

// ---------------------------------------------------------------- B-006: Delete bookmark only where it is allowed
const BOOKMARKS = [
  { id: 1, title: 'Mine', author: 'sam', author_user_id: 7 },
  { id: 2, title: 'Theirs', author: 'alex', author_user_id: 9 },
  { id: 3, title: 'From the LAN as operator', author: 'LAN (operator)', author_user_id: null },
  { id: 4, title: 'Legacy', author: null, author_user_id: null },
  { id: 5, title: 'Same name, other account', author: 'sam', author_user_id: 11 },
];
const iso = (minutesAgo) => new Date(Date.now() - minutesAgo * 60000).toISOString();
const EVENTS = [
  ...BOOKMARKS.map((b, i) => ({ id: 100 + b.id, channel: 1, kind: 'bookmark', start_utc: iso(i + 1), end_utc: iso(i + 1),
    attrs_json: JSON.stringify({ bookmark_id: b.id, title: b.title, note: '', author: b.author }) })),
  { id: 200, channel: 2, kind: 'motion', start_utc: iso(30), end_utc: iso(29), attrs_json: null },
];
const OWNERSHIP = [
  ['sign-in off', signInOff, ['Mine', 'Theirs', 'From the LAN as operator', 'Legacy', 'Same name, other account']],
  ['an admin', person('admin', 1), ['Mine', 'Theirs', 'From the LAN as operator', 'Legacy', 'Same name, other account']],
  ['an operator account', person('operator', 7), ['Mine']],
  ['another operator account', person('operator', 9), ['Theirs']],
  ['a trusted-network operator', bypass, ['From the LAN as operator']],
];
for (const [who, me, allowed] of OWNERSHIP) {
  await section(`B-006 ${who}`, async () => {
    const p = page({ me });
    fakeFetch((_m, path) => {
      if (path.startsWith('/api/timeline/events')) return { body: EVENTS };
      if (path.startsWith('/api/bookmarks')) return { body: BOOKMARKS.map((b) => ({ ...b, channels: [1], time_utc: iso(1), note: '', severity: 'info' })) };
      if (path.startsWith('/api/timeline/retention')) return { body: [] };
      return { body: {} };
    });
    const { EventsView } = await fresh('events.js');
    const view = new EventsView(p.root, p.ctx);
    await settle();
    const cards = p.root.querySelectorAll('article');
    const deletable = cards.filter((c) => c.querySelectorAll('button[aria-label="Delete bookmark"]').some((b) => !b.hidden))
      .map((c) => c.querySelector('.ev-title')?.textContent);
    check(`B-006 ${who}: every event is listed`, cards.length === EVENTS.length, `${cards.length} cards`);
    check(`B-006 ${who}: Delete is offered on exactly ${allowed.length === 5 ? 'every bookmark' : allowed.join(', ')}`,
      deletable.slice().sort().join('|') === allowed.slice().sort().join('|'), deletable.join(', ') || 'none');
    view.destroy();
  });
}

// ---------------------------------------------------------------- B-008: a viewer's layout and order stay local (RA-10)
await section('B-008', async () => {
  const { LiveView } = await import('../web/js/live.js');
  const open = async (me, storage) => {
    const p = page({ me, storage });
    fakeFetch(() => ({ body: {} }));
    const view = new LiveView(p.root, p.ctx);
    view.route(null);
    await settle();
    return { ...p, view };
  };
  const order = (view) => view.cams().map((c) => c.id).join();
  const complained = (p) => !!p.document.querySelector('.toast.bad');

  const op = await open(person('operator'));
  await op.view.setDisplay({ layout: '3x3' }, true);
  await op.view.reorder('c1', 'c2');
  check('B-008 baseline: a refused save would show (the error toast is detectable)', await (async () => {
    const { toast } = await import('../web/js/ui.js');
    toast('probe', 'bad');
    return complained(op);
  })());
  check("B-008 baseline: an operator's layout and order are saved to the server", op.saved.length === 2 && op.saved[0].layout === '3x3', `${op.saved.length} saves`);

  const storage = memoryStorage();
  const v = await open(person('viewer'), storage);
  check('B-008 baseline: a viewer starts on the shared layout and order', v.view.effLayout() === '2x2' && order(v.view) === 'c1,c2');
  await v.view.setDisplay({ layout: '3x3' }, true);
  check('B-008 a viewer can pick a layout', v.view.effLayout() === '3x3' && v.view.slots() === 9, v.view.effLayout());
  v.view.toggleEdit(true);
  await v.view.reorder('c1', 'c2');
  check('B-008 a viewer can arrange the cameras', order(v.view) === 'c2,c1', order(v.view));
  check('B-008 nothing is sent to the server for a viewer', v.saved.length === 0, `${v.saved.length} saves`);
  check('B-008 no error is shown', !complained(v), v.document.querySelector('.toast.bad')?.textContent || '');

  const again = await open(person('viewer'), storage);
  check("B-008 the viewer's choice is kept on this browser after a reload", again.view.effLayout() === '3x3' && order(again.view) === 'c2,c1', `${again.view.effLayout()} ${order(again.view)}`);
  const other = await open(person('viewer'), memoryStorage());
  check('B-008 another browser still shows the shared layout and order', other.view.effLayout() === '2x2' && order(other.view) === 'c1,c2');
});

console.log(`\n${passed}/${passed + failed} passed`);
process.exit(failed ? 1 : 0);
