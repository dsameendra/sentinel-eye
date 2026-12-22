// web/js/wcplayer.js: what the player counts against the feed's byte cap (U-80, F-075, AC-404, D-03). Only the
// encoded bytes AHEAD of the master time T may hold the recorder's feed; footage kept behind T for stepping back
// must not. Drives the real WCPlayer with a fake recorder socket and a fake decoder, ticked like Playback ticks it.
//    node tools/test_wcplayer_feed.mjs
import { setImmediate as nextTurn } from 'node:timers/promises';

const sockets = [];
class FakeWebSocket {
  static OPEN = 1;
  constructor(url) { this.url = url; this.readyState = 0; this.sent = []; this.handlers = {}; this.onSend = null; sockets.push(this); }
  addEventListener(type, fn) { (this.handlers[type] ||= []).push(fn); }
  send(text) { const msg = JSON.parse(text); this.sent.push(msg); this.onSend?.(msg); }
  close() { this.readyState = 3; }
  emit(type, ev) { for (const fn of this.handlers[type] || []) fn(ev); }
  open() { this.readyState = 1; this.emit('open', {}); }
  json(msg) { this.emit('message', { data: JSON.stringify(msg) }); }
  frame(t, key, bytes) {   // AC-402: byte 0 key flag, bytes 1-8 big-endian float64 epoch seconds, rest Annex-B
    const buf = new ArrayBuffer(9 + bytes);
    const view = new DataView(buf);
    view.setUint8(0, key ? 1 : 0);
    view.setFloat64(1, t, false);
    this.emit('message', { data: buf });
  }
}
let decoded = [];   // outputs are delivered on a later turn, as a real decoder does
class FakeDecoder {
  static async isConfigSupported() { return { supported: true }; }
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
const { FEED, MasterClock, aheadWall, feedPlan, gapJump, paneState, shouldWait } = await import('../web/js/masterclock.js');

let passed = 0, failed = 0;
const check = (name, ok, extra = '') => {
  if (ok) passed++; else failed++;
  console.log(`${ok ? 'PASS' : 'FAIL'} ${name}${extra ? `  [${extra}]` : ''}`);
};
const T0 = 1_763_000_000;
const canvas = () => ({ width: 0, height: 0, getContext: () => ({ drawImage() {} }) });
const flush = async () => {
  await nextTurn();                                  // the async decoder configure
  for (let guard = 0; decoded.length && guard < 200; guard++) { const run = decoded; decoded = []; for (const fn of run) fn(); }
};

// ---------------------------------------------------------------- one pane, one decision at a time
const FPS = 5, FRAME = 240_000;                      // 1.2 MB of footage per second
const capFrames = Math.floor(FEED.maxBytes / FRAME); // most frames that fit under the byte cap

/** A player holding `behind` frames at or before T and `ahead` frames after it (T falls between two frames). */
async function loaded(behind, ahead, speed) {
  let now = 0;
  const clock = new MasterClock(() => now);
  const T = T0 + 0.5 / FPS;
  clock.seek(T);
  clock.setSpeed(speed);
  const player = new WCPlayer(canvas(), { clock, maxSpeed: () => String(speed) });
  player.connect('1', new Date(T0 * 1000).toISOString(), String(speed));
  const ws = sockets.at(-1);
  ws.open();
  ws.json({ type: 'playing', codec: 'hevc', scale: String(speed), display_from: T0 });
  for (let i = 1 - behind; i <= ahead; i++) ws.frame(T0 + i / FPS, (i + behind - 1) % 25 === 0, FRAME);
  await flush();
  const tick = async (at = clock.time()) => { clock.seek(at); player.render(at); await flush(); };
  return { player, ws, clock, tick, T, holds: () => ws.sent.filter((m) => m.type === 'hold' || m.type === 'resume').map((m) => m.type) };
}

{
  const p = await loaded(10, 50, 1);
  await p.tick();
  check('baseline: a small buffer either side of T does not hold the feed', p.holds().length === 0, p.holds().join());
}
{
  const p = await loaded(270, 25, 1);                // 64.8 MB behind T (54 s), 6 MB (5 s) ahead
  await p.tick();
  check('more than the byte cap BEHIND T with little ahead does not hold the feed', p.holds().length === 0, p.holds().join());
}
{
  const p = await loaded(0, capFrames + 1, 4);       // just over the cap ahead, about 10 s of playing time
  await p.tick();
  check('just over the byte cap AHEAD of T holds the feed', p.holds().join() === 'hold', p.holds().join());
}
{
  const p = await loaded(100, capFrames + 1, 4);
  await p.tick();
  check('over the cap ahead still holds when there is footage behind too', p.holds().join() === 'hold', p.holds().join());
}
{
  const p = await loaded(100, capFrames, 4);         // exactly at (not over) the cap ahead, 24 MB behind
  await p.tick();
  check('at the cap ahead (not over it) with footage behind does not hold', p.holds().length === 0, p.holds().join());
}
{
  const p = await loaded(100, capFrames + 1, 4);
  await p.tick();
  await p.tick(p.T + 25);                            // T moves on: about 17 MB and 4 s of playing time left ahead
  check('the feed held by the byte cap resumes once the bytes ahead of T fall under it',
    p.holds().join() === 'hold,resume', p.holds().join());
}

// ---------------------------------------------------------------- four panes at 4x, 4 Mbit/s each
// The recorder sends `scale` media seconds per second unless held; keyframes every 50 s; Playback's tick is one
// status() per pane, then the shared clock waits or runs, then render(T) per pane.
const SIM = { panes: 4, speed: 4, wall: 82, hz: 60, fps: 15, rate: 500_000, gop: 50, seed: 16 };
const simFrame = Math.round(SIM.rate / SIM.fps);
const isKey = (n) => n % (SIM.gop * SIM.fps) === 0;

async function simulatePlayers() {
  let now = 0, waitingTicks = 0;
  const clock = new MasterClock(() => now);
  clock.seek(T0);
  clock.setSpeed(SIM.speed);
  const panes = [];
  for (let k = 0; k < SIM.panes; k++) {
    const player = new WCPlayer(canvas(), { clock, maxSpeed: () => '4' });
    player.connect(String(k + 1), new Date(T0 * 1000).toISOString(), '4');
    const pane = { player, ws: sockets.at(-1), n: 0, owed: 0, hold: false, scale: 4, holds: 0 };
    pane.ws.onSend = (m) => {
      if (m.type === 'hold') { pane.hold = true; pane.holds++; }
      if (m.type === 'resume') pane.hold = false;
      if (m.type === 'speed') pane.scale = +m.scale;
    };
    pane.ws.open();
    pane.ws.json({ type: 'playing', codec: 'hevc', scale: '4', display_from: T0 });
    panes.push(pane);
  }
  const deliver = (pane, seconds) => {
    pane.owed += seconds * SIM.fps;
    for (; pane.owed >= 1; pane.owed--, pane.n++) pane.ws.frame(T0 + pane.n / SIM.fps, isKey(pane.n), simFrame);
  };
  for (const pane of panes) deliver(pane, SIM.seed);
  await flush();
  clock.play();
  const ticks = SIM.wall * SIM.hz;
  for (let i = 0; i < ticks; i++) {
    now += 1000 / SIM.hz;
    let T = clock.time();
    const st = panes.map((p) => p.player.status(T));
    const jump = gapJump(st, T);
    if (jump != null) { clock.seek(jump); T = jump; }
    clock.setWaiting(shouldWait(st, clock.waiting));
    if (clock.waiting) waitingTicks++;
    T = clock.time();
    for (const p of panes) p.player.render(T);
    await flush();
    for (const p of panes) if (!p.hold) deliver(p, p.scale / SIM.hz);
  }
  const out = { speed: (clock.time() - T0) / SIM.wall, waitingTicks, holds: panes.reduce((a, p) => a + p.holds, 0) };
  for (const p of panes) p.player.destroy();
  return out;
}

/** Control without the player: the same feeds and clock, the real feedPlan, and a chosen byte count. It shows the
 * simulation can tell the two rules apart, so a 4.00x result above means something. */
function simulateRule(countTotal) {
  let now = 0, waitingTicks = 0;
  const clock = new MasterClock(() => now);
  clock.seek(T0);
  clock.setSpeed(SIM.speed);
  const panes = Array.from({ length: SIM.panes }, () => ({ times: [], n: 0, owed: 0, feed: { hold: false, scale: '4' } }));
  const deliver = (p, seconds) => {
    p.owed += seconds * SIM.fps;
    for (; p.owed >= 1; p.owed--, p.n++) p.times.push({ t: T0 + p.n / SIM.fps, key: isKey(p.n) });
  };
  for (const p of panes) deliver(p, SIM.seed);
  clock.play();
  for (let i = 0; i < SIM.wall * SIM.hz; i++) {
    now += 1000 / SIM.hz;
    const T = clock.time();
    const st = panes.map((p) => {
      let cut = 0;
      for (let k = 1; k < p.times.length && p.times[k].t <= T - 60; k++) if (p.times[k].key) cut = k;
      if (cut) p.times.splice(0, cut);
      const newest = p.times.at(-1).t;
      const input = { off: false, first: p.times[0].t, newest, ended: false, cur: Math.min(newest, T), next: newest + 1 / SIM.fps, shownOk: true };
      return { state: paneState(input, T), ahead: aheadWall(input, T, SIM.speed), next: input.next };
    });
    clock.setWaiting(shouldWait(st, clock.waiting));
    if (clock.waiting) waitingTicks++;
    panes.forEach((p, k) => {
      let behind = 0;
      while (behind < p.times.length && p.times[behind].t <= T) behind++;
      const bytes = (countTotal ? p.times.length : p.times.length - behind) * simFrame;
      p.feed = feedPlan(st[k].ahead, p.feed, { speed: SIM.speed, maxSpeed: '4', bytes });
      if (!p.feed.hold) deliver(p, +p.feed.scale / SIM.hz);
    });
  }
  return { speed: (clock.time() - T0) / SIM.wall, waitingTicks };
}

const total = simulateRule(true), aheadOnly = simulateRule(false);
const show = (r) => `${r.speed.toFixed(2)}x, ${r.waitingTicks} waiting ticks`;
check('control: counting every buffered byte stalls four panes at 4x', total.waitingTicks > 0 && total.speed < 1.5, show(total));
check('control: counting bytes ahead of T runs them at 4.00x', Math.abs(aheadOnly.speed - 4) <= 0.08 && aheadOnly.waitingTicks === 0, show(aheadOnly));

const real = await simulatePlayers();
check('four WCPlayer panes at 4x and 4 Mbit/s reach 4.00x (within 2 %)', Math.abs(real.speed - 4) <= 0.08, show(real));
check('four WCPlayer panes at 4x never make the clock wait', real.waitingTicks === 0, show(real));
check('four WCPlayer panes at 4x never have their feed held', real.holds === 0, `${real.holds} holds`);

console.log(`\n${passed}/${passed + failed} passed`);
process.exit(failed ? 1 : 0);
