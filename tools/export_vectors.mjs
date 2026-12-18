// Export the Node suites' case names as vectors the Swift ports are checked against (U-20, AC-403, AC-412).
//    node tools/export_vectors.mjs [--out DIR | --check]
// Each vector is the PASS line of tools/test_<suite>.mjs, in order; a failing suite aborts the export.
import { spawnSync } from 'node:child_process';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const vecDir = join(here, 'vectors');
const SUITES = ['masterclock', 'eventspans'];

function fresh(suite) {
  const r = spawnSync(process.execPath, [join(here, `test_${suite}.mjs`)], { encoding: 'utf8' });
  const cases = [];
  for (const line of r.stdout.split('\n')) {
    if (!/^(PASS|FAIL) /.test(line)) continue;
    let name = line.slice(5);
    if (name.endsWith(']') && name.includes('  [')) name = name.slice(0, name.lastIndexOf('  ['));
    cases.push({ name, ok: line.startsWith('PASS') });
  }
  if (r.status !== 0 || cases.some((c) => !c.ok)) {
    console.error(`test_${suite}.mjs fails; refusing to export`);
    process.exit(1);
  }
  return `${JSON.stringify({ suite, cases }, null, 2)}\n`;
}

const args = process.argv.slice(2);
const check = args.includes('--check');
const oi = args.indexOf('--out');
const out = oi >= 0 ? args[oi + 1] : vecDir;
let stale = false;
for (const suite of SUITES) {
  const text = fresh(suite);
  const file = join(check ? vecDir : out, `${suite}.json`);
  if (check) {
    let have = '';
    try { have = readFileSync(file, 'utf8'); } catch { /* missing */ }
    if (have !== text) { console.error(`stale or missing ${file}. Regenerate with: node tools/export_vectors.mjs`); stale = true; }
  } else {
    mkdirSync(out, { recursive: true });
    writeFileSync(file, text);
  }
}
if (check) { if (stale) process.exit(1); console.log('vectors are current'); }
