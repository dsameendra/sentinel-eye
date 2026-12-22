// web/js/main.js: boot fails closed when GET /api/auth/me cannot be answered (U-82, B-002, F-008). No role is
// assumed: the page says "Can't reach the server" with the error and a Retry button, and builds no view. Only a
// successful answer saying sign-in is off makes the visitor an admin.
//    node tools/test_main_failclosed.mjs
import { registerHooks } from 'node:module';
import { setImmediate as nextTurn } from 'node:timers/promises';
import { installDom, fakeFetch, Evt } from './web_minidom.mjs';

// The views are replaced by recorders: this test is about which of them boot builds.
const STUBS = {
  './live.js': 'export class LiveView { constructor() { globalThis.__built.push("live"); } route() {} destroy() {} }',
  './playback.js': 'export class PlaybackView { constructor() { globalThis.__built.push("playback"); } destroy() {} }',
  './events.js': 'export class EventsView { constructor() { globalThis.__built.push("events"); } destroy() {} }',
  './settings.js': 'export class SettingsView { constructor() { globalThis.__built.push("settings"); } setTab() {} destroy() {} }',
  './account.js': 'export class AccountView { constructor() { globalThis.__built.push("account"); } destroy() {} }\n'
    + 'export const openAccount = () => globalThis.__built.push("account-sheet"); export const fmtWhen = () => ""; export const deviceName = () => ""; export const wireCopy = () => {};',
  './tvnav.js': 'export const installTvNav = () => {};',
};
registerHooks({
  resolve(spec, context, next) {
    if (/\/main\.js(\?|$)/.test(context.parentURL || '') && STUBS[spec]) return { url: `stub:${spec}`, shortCircuit: true };
    return next(spec, context);
  },
  load(url, context, next) {
    if (url.startsWith('stub:')) return { format: 'module', source: STUBS[url.slice(5)], shortCircuit: true };
    return next(url, context);
  },
});

let passed = 0, failed = 0;
const check = (name, ok, extra = '') => {
  if (ok) passed++; else failed++;
  console.log(`${ok ? 'PASS' : 'FAIL'} ${name}${extra ? `  [${extra}]` : ''}`);
};
const rejections = [];
process.on('unhandledRejection', (e) => rejections.push(String(e)));

const SETTINGS = { display: { theme: 'dark', layout: '2x2', order: [] }, channels: [], connection: { configured: true } };
const ME = {
  off: { auth_enabled: false, via: 'none', role: 'admin', user: null },
  viewer: { auth_enabled: true, via: 'session', role: 'viewer', user: { id: 2, username: 'v', kind: 'person' } },
  anon: { auth_enabled: true, via: 'anon', role: null, user: null },
};
const settle = async () => { for (let i = 0; i < 20; i++) await nextTurn(); };

let run = 0;
/** Boot a fresh main.js against `me()`, which may change its answer between calls. */
async function boot(me, hash = '') {
  const page = installDom({ hash });
  const app = page.document.createElement('div');
  app.id = 'app';
  const modal = page.document.createElement('div');
  modal.id = 'modal-root';
  page.document.body.append(app, modal);
  globalThis.__built = [];
  rejections.length = 0;
  const requests = fakeFetch((method, path) => {
    if (path === '/api/auth/me') return me();
    if (path === '/api/settings') return { body: SETTINGS };
    return { body: {} };
  });
  await import(`../web/js/main.js?run=${++run}`);
  await settle();
  const text = () => page.document.body.textContent;
  const retry = () => page.document.querySelectorAll('button').find((b) => b.textContent.trim() === 'Retry');
  const viewer = () => page.document.documentElement.classList.contains('role-viewer');
  return { ...page, requests, text, retry, viewer, built: globalThis.__built };
}

const FAILURES = [
  ['a network error', () => 'offline', 'Failed to fetch'],
  ['a 503', () => ({ status: 503, body: { detail: 'The server is still starting' } }), 'The server is still starting'],
  ['a 500 with no JSON body', () => ({ status: 500, raw: '<html>', statusText: 'Internal Server Error' }), 'Internal Server Error'],
  ['a 403', () => ({ status: 403, body: { detail: 'Refused by a proxy' } }), 'Refused by a proxy'],
  ['a 200 that is not JSON (a captive portal)', () => ({ status: 200, raw: '<html>sign in to the wifi</html>' }), null],
];
for (const [name, answer, error] of FAILURES) {
  const p = await boot(answer, '#/settings');
  check(`${name}: says "Can't reach the server"`, p.text().includes("Can't reach the server"), p.text().slice(0, 80));
  if (error) check(`${name}: shows the error`, p.text().includes(error));
  check(`${name}: offers Retry`, !!p.retry());
  check(`${name}: builds no view (no admin Settings, no Live)`, p.built.length === 0, p.built.join());
  check(`${name}: draws no role-based navigation`, !p.document.querySelector('.tabbar'));
  p.location.hash = '#/settings/security';
  await settle();
  check(`${name}: navigating afterwards still builds no view`, p.built.length === 0, p.built.join());
  check(`${name}: nothing is left unhandled`, rejections.length === 0, rejections.join('; '));
}

// Retry: either the page reloads, or boot asks again. Both must end in a normal start once the server answers.
{
  let up = false;
  const p = await boot(() => (up ? { body: ME.off } : 'offline'));
  const button = p.retry();
  check('Retry is there to press', !!button);
  if (button) {
    up = true;
    const asked = p.requests.filter((r) => r.path === '/api/auth/me').length;
    button.dispatchEvent(new Evt('click'));
    await settle();
    const askedAgain = p.requests.filter((r) => r.path === '/api/auth/me').length > asked;
    check('Retry reloads the page or asks who is there again', p.calls.reload > 0 || askedAgain);
    const after = p.calls.reload > 0 ? await boot(() => ({ body: ME.off })) : p;
    check('once the server answers, the app starts on Live', after.built.join() === 'live', after.built.join());
    check('... and the failure card is gone', !after.text().includes("Can't reach the server"));
  }
}

// Successful answers behave as before.
{
  const p = await boot(() => ({ body: ME.off }));
  check('sign-in off (the server said so): Live starts as admin', p.built.join() === 'live' && !p.viewer(), p.built.join());
  p.location.hash = '#/settings';
  await settle();
  check('sign-in off: Settings opens', p.built.includes('settings'), p.built.join());
}
{
  const p = await boot(() => ({ body: ME.viewer }), '#/playback');
  check('a signed-in viewer gets Live only, marked as a viewer', p.built.join() === 'live' && p.viewer(), p.built.join());
}
{
  const p = await boot(() => ({ body: ME.anon }));
  check('signed out with sign-in on: goes to the sign-in page', p.calls.assign.some((u) => u.startsWith('/login')), p.calls.assign.join());
  check('... and builds no view', p.built.length === 0, p.built.join());
}

console.log(`\n${passed}/${passed + failed} passed`);
process.exit(failed ? 1 : 0);
