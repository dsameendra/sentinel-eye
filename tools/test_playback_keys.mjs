// web/js/playback.js: Playback's jump keys bind to the physical number-row keys (U-81, B-001, K-005).
// With Shift held, e.key is "!@#$%^" on US and UK layouts, so the binding must go by e.code (Digit1..Digit6).
//    node tools/test_playback_keys.mjs
const define = (name, value) => Object.defineProperty(globalThis, name, { value, configurable: true, writable: true });
let modalOpen = false;
define('document', { getElementById: () => ({ firstChild: modalOpen ? {} : null }), addEventListener() {}, removeEventListener() {},
  documentElement: { classList: { contains: () => false, add() {}, remove() {}, toggle() {} } } });
define('window', { addEventListener() {}, removeEventListener() {} });
define('matchMedia', () => ({ matches: false, addEventListener() {} }));
define('ResizeObserver', class { observe() {} unobserve() {} disconnect() {} });
define('MutationObserver', class { observe() {} disconnect() {} });
define('requestAnimationFrame', () => 0);
define('addEventListener', () => {});
define('removeEventListener', () => {});

const { PlaybackView } = await import('../web/js/playback.js');

let passed = 0, failed = 0;
const check = (name, ok, extra = '') => {
  if (ok) passed++; else failed++;
  console.log(`${ok ? 'PASS' : 'FAIL'} ${name}${extra ? `  [${extra}]` : ''}`);
};
const NOW = 1_763_000_000;

/** Press one key in Playback and return everything the view did. */
function press(code, key, { shiftKey = false, inField = false, ...mods } = {}) {
  const did = [];
  const view = Object.create(PlaybackView.prototype);
  view.currentEpoch = NOW;
  view.seekTo = (t) => did.push(`seek ${t - NOW >= 0 ? '+' : ''}${t - NOW}`);
  view.togglePlay = () => did.push('togglePlay');
  view.jumpEvent = (d) => did.push(`event ${d}`);
  view.toggleSkipEmpty = () => did.push('skipEmpty');
  view.stepFrame = (d) => did.push(`step ${d}`);
  view.bookmarkHere = () => did.push('bookmark');
  view.toggleFullscreen = () => did.push('fullscreen');
  view.bookmarks = { isOpen: false, toggle: () => did.push('bookmarks') };
  view._key({ code, key, shiftKey, ctrlKey: false, metaKey: false, altKey: false, repeat: false, ...mods,
    target: { closest: () => (inField ? {} : null), tagName: inField ? 'INPUT' : 'BODY' }, preventDefault() {}, stopPropagation() {} });
  return did.join(', ');
}
const is = (name, got, want) => check(name, got === want, JSON.stringify(got));

const JUMPS = ['seek -5', 'seek -10', 'seek -30', 'seek +5', 'seek +10', 'seek +30'];
const LAYOUTS = {
  US: ['!', '@', '#', '$', '%', '^'],
  UK: ['!', '"', '£', '$', '%', '^'],
  German: ['!', '"', '§', '$', '%', '&'],
  'AZERTY (Shift gives the digit)': ['1', '2', '3', '4', '5', '6'],
};
for (const [layout, keys] of Object.entries(LAYOUTS)) {
  keys.forEach((key, i) => is(`${layout}: Shift+Digit${i + 1} (types "${key}") -> ${JUMPS[i]}`,
    press(`Digit${i + 1}`, key, { shiftKey: true }), JUMPS[i]));
}

// The physical key decides, whatever character it types.
is('code wins over key: Digit2 typing "1" jumps back 10 s', press('Digit2', '1', { shiftKey: true }), 'seek -10');
is('code wins over key: Digit5 typing "." jumps forward 10 s, no frame step', press('Digit5', '.', { shiftKey: true }), 'seek +10');
is('a letter key that types "1" with Shift does not jump', press('KeyQ', '1', { shiftKey: true }), '');
is('a number-pad key is not the number row', press('Numpad1', '1', { shiftKey: true }), '');

// Negatives
for (const [code, key] of [['Digit7', '&'], ['Digit8', '*'], ['Digit0', ')']]) is(`Shift+${code} does nothing`, press(code, key, { shiftKey: true }), '');
for (let i = 1; i <= 6; i++) is(`Digit${i} without Shift does nothing`, press(`Digit${i}`, String(i)), '');
for (const mod of ['ctrlKey', 'metaKey', 'altKey']) is(`${mod} + Shift+Digit1 is left to the browser`, press('Digit1', '!', { shiftKey: true, [mod]: true }), '');
is('Shift+Digit1 typed into a text field does nothing', press('Digit1', '!', { shiftKey: true, inField: true }), '');
modalOpen = true;
is('Shift+Digit1 behind a dialog does nothing', press('Digit1', '!', { shiftKey: true }), '');
modalOpen = false;

// The other Playback keys (K-004) keep working.
is('Space plays or pauses', press('Space', ' '), 'togglePlay');
is('[ is the previous event', press('BracketLeft', '['), 'event -1');
is('] is the next event', press('BracketRight', ']'), 'event 1');
is(', steps a frame back', press('Comma', ','), 'step -1');
is('. steps a frame forward', press('Period', '.'), 'step 1');
is('s toggles Skip empty', press('KeyS', 's'), 'skipEmpty');
is('l opens the bookmarks list', press('KeyL', 'l'), 'bookmarks');
is('b bookmarks', press('KeyB', 'b'), 'bookmark');
is('f is full screen', press('KeyF', 'f'), 'fullscreen');

console.log(`\n${passed}/${passed + failed} passed`);
process.exit(failed ? 1 : 0);
