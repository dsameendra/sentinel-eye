// web/js/wcplayer.js: what one player may hold in memory (U-80 review). A recording the browser can't decode must end
// the recorder session and stop storing; footage behind the master time T is capped at FEED.maxBytes; more than twice
// that ahead of T (a server that ignores "hold") ends the session. Drives the real WCPlayer with a fake recorder
// socket and a fake decoder.
//    node tools/test_wcplayer_bounds.mjs
import { setImmediate as nextTurn } from 'node:timers/promises';

const sockets = [];
class FakeWebSocket {
  static OPEN = 1;
  constructor(url) { this.url = url; this.readyState = 0; this.handlers = {}; sockets.push(this); }
  addEventListener(type, fn) { (this.handlers[type] ||= []).push(fn); }
  send() {}
  close() { this.readyState = 3; }
  emit(type, ev) { for (const fn of this.handlers[type] || []) fn(ev); }
  open() { this.readyState = 1; this.emit('open', {}); }
  json(msg) { this.emit('message', { data: JSON.stringify(msg) }); }
  frame(t, key, bytes) {
    const buf = new ArrayBuffer(9 + bytes);
    const view = new DataView(buf);
    view.setUint8(0, key ? 1 : 0);
    view.setFloat64(1, t, false);
    this.emit('message', { data: buf });
  }
}
let decoded = [];
let supported = true;
class FakeDecoder {
  static async isConfigSupported() { return { supported }; }
  constructor({ output }) { this.output = output; this.state = 'unconfigured'; }
  configure() { this.state = 'configured'; }
  reset() { this.state = 'unconfigured'; }
  close() { this.state = 'closed'; }
  decode(chunk) { decoded.push(() => this.output({ timestamp: chunk.timestamp, displayWidth: 16, displayHeight: 9, close() {} })); }
}
const define = (name, value) => Object.defineProperty(globalThis, name, { value, configurable: true, writable: true });
define('window', { addEventListener() {}, removeEventListener() {}, isSecureContext: true, VideoDecoder: FakeDecoder });
define('location', { protocol: 'http:', host: 'sentinel.test' });
define('WebSocket', FakeWebSocket);
define('VideoDecoder', FakeDecoder);
define('EncodedVideoChunk', class { constructor(o) { Object.assign(this, o); } });
define('requestAnimationFrame', () => 0);

const { WCPlayer } = await import('../web/js/wcplayer.js');
const { FEED, MasterClock } = await import('../web/js/masterclock.js');

let passed = 0, failed = 0;
const check = (name, ok, extra = '') => {
  if (ok) passed++; else failed++;
  console.log(`${ok ? 'PASS' : 'FAIL'} ${name}${extra ? `  [${extra}]` : ''}`);
};
const T0 = 1_763_000_000, FPS = 5, FRAME = 240_000, GOP = 25;
const mb = (n) => `${(n / 1e6).toFixed(1)} MB`;
const flush = async () => {
  await nextTurn();
  for (let guard = 0; decoded.length && guard < 2000; guard++) { const run = decoded; decoded = []; for (const fn of run) fn(); }
};

/** A player on a shared clock, connected and told the recording's codec. */
function open(codec = 'hevc') {
  const clock = new MasterClock(() => 0);
  const T = T0 + 0.5 / FPS;
  clock.seek(T);
  const seen = { errors: [], states: [] };
  const player = new WCPlayer({ width: 0, height: 0, getContext: () => ({ drawImage() {} }) },
    { clock, onError: (m) => seen.errors.push(m), onState: (s) => seen.states.push(s) });
  player.connect('1', new Date(T0 * 1000).toISOString());
  const ws = sockets.at(-1);
  ws.open();
  ws.json({ type: 'playing', codec, scale: '1', display_from: T0 });
  const send = (from, to) => { for (let i = from; i <= to; i++) ws.frame(T0 + i / FPS, ((i % GOP) + GOP) % GOP === 0, FRAME); };
  const tick = async (at) => { clock.seek(at); player.render(at); await flush(); };
  const behind = (at) => player.chunks.reduce((n, c) => n + (c.t <= at ? c.data.byteLength : 0), 0);
  return { player, ws, clock, T, seen, send, tick, behind };
}

// ---------------------------------------------------------------- a recording the browser can't decode
for (const [name, codec, ok] of [['the browser refuses the codec', 'hevc', false], ['an H.264 keyframe with no codec settings', 'h264', true]]) {
  supported = ok;
  const p = open(codec);
  p.send(0, 4);
  await flush();
  check(`${name}: the recorder session is closed`, p.ws.readyState === 3 && !p.player.ws);
  check(`${name}: the player is in error, and said so once`, p.player.state === 'error' && p.seen.errors.length === 1, `${p.player.state}, ${p.seen.errors.length}`);
  const held = p.player.bytes;
  for (let i = 5; i < 600; i += 5) { p.send(i, i + 4); await p.tick(T0 + i / FPS); }   // 144 MB if it were kept
  check(`${name}: nothing more is stored`, p.player.bytes === held && held <= 5 * FRAME, mb(p.player.bytes));
  check(`${name}: buffered frames are not offered to show`, p.player.showTime(T0 + 0.2) === false && p.player.state === 'error', p.player.state);
  const before = sockets.length, errors = p.seen.errors.length;
  p.player.seek(new Date((T0 + 10) * 1000).toISOString(), '1');   // instant replay's "Start over"
  const again = sockets.at(-1);
  check(`${name}: a seek afterwards opens a new session`, sockets.length === before + 1 && again.url.includes(encodeURIComponent(new Date((T0 + 10) * 1000).toISOString())));
  again.open();
  again.json({ type: 'playing', codec, scale: '1', display_from: T0 + 10 });
  again.frame(T0 + 10, true, FRAME);
  await flush();
  check(`${name}: ... which fails and closes the same way`, again.readyState === 3 && p.player.state === 'error' && p.seen.errors.length === errors + 1);
  p.player.destroy();
}
supported = true;

// ---------------------------------------------------------------- footage behind T
{
  const p = open();
  p.send(-499, 25);                       // 120 MB behind T, 6 MB ahead
  await flush();
  for (let i = 0; i < 3; i++) await p.tick(p.T);
  const behind = p.behind(p.T);
  check('footage behind T is cut to the cap', behind <= FEED.maxBytes && behind > FEED.maxBytes - GOP * FRAME, mb(behind));
  check('... from a keyframe on', p.player.chunks[0].key === true);
  check('... keeping what is ahead, the frame at T and the session', p.player.bytes - behind === 25 * FRAME && p.player.painted === T0 && p.ws.readyState === 1);
  let worst = 0;
  for (let i = 26; i <= 1025; i += 5) {   // 200 s more of playing
    p.send(i, i + 4);
    await p.tick(T0 + (i - 25) / FPS);
    worst = Math.max(worst, p.behind(T0 + (i - 25) / FPS));
  }
  check('... and stays there while playing on', worst <= FEED.maxBytes && p.ws.readyState === 1, mb(worst));
  p.player.destroy();
}

// ---------------------------------------------------------------- footage ahead of T (a server ignoring "hold")
{
  const most = (2 * FEED.maxBytes) / FRAME;
  const at = open();
  at.send(1, most);
  await flush();
  await at.tick(at.T);
  check('twice the cap ahead of T keeps the session', at.ws.readyState === 1, mb(at.player.bytes));
  at.player.destroy();
  const over = open();
  over.send(1, most + 1);
  await flush();
  await over.tick(over.T);
  check('more than twice the cap ahead of T ends it', over.ws.readyState === 3 && over.player.ended === true, mb(over.player.bytes));
  over.player.destroy();
}

console.log(`\n${passed}/${passed + failed} passed`);
process.exit(failed ? 1 : 0);
