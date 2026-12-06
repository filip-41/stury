// Runs every example of a built playground under Node through the built site's scripts and Wasm module,
// verifying the asset wiring, WASI import coverage, and that every example command succeeds as expected.
//
//   node playground/check.mjs [build/playground]

import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const site = path.resolve(process.argv[2] ?? 'build/playground');
const versions = fs.readdirSync(site, { withFileTypes: true }).filter((entry) => entry.isDirectory());
if (versions.length !== 1) throw new Error(`${site} should hold one directory beside index.html, found ${versions.length}`);
const dir = path.join(site, versions[0].name);
const indexHtml = fs.readFileSync(path.join(site, 'index.html'), 'utf8');
if (!indexHtml.includes(`src="${versions[0].name}/playground.js"`) || !indexHtml.includes(`href="${versions[0].name}/playground.css"`)) {
  throw new Error('index.html does not load the scripts and styles of the built directory');
}

const { createHost, Tree } = await import(pathToFileURL(path.join(dir, 'wasi.js')));
const { execute } = await import(pathToFileURL(path.join(dir, 'shell.js')));
const { EXAMPLES } = await import(pathToFileURL(path.join(dir, 'examples.js')));
const module = new WebAssembly.Module(fs.readFileSync(path.join(dir, 'stury.wasm')));

const hostImports = new Set(Object.keys(createHost({ args: [], tree: new Tree() }).imports));
const missing = WebAssembly.Module.imports(module)
  .filter((imp) => imp.module !== 'wasi_snapshot_preview1' || !hostImports.has(imp.name))
  .map((imp) => `${imp.module}.${imp.name}`);
if (missing.length > 0) throw new Error(`stury.wasm imports unsupported host functions: ${missing.join(', ')}`);

// Exit 1 (failed check / diff) and exit 5 (bad record / parse error) are demonstrated on purpose.
const EXPECTED_EXITS = new Set([0, 1, 5]);
const problems = [];
let commands = 0;
for (const example of EXAMPLES) {
  const files = example.files.map((name) => [name, new Uint8Array(fs.readFileSync(path.join(dir, 'files', example.base ?? '', name)))]);
  for (const result of execute(module, example.script, files).results) {
    if (result.kind === 'comment') continue;
    commands += 1;
    const where = `${example.id}, line ${result.line}`;
    if (result.kind === 'error') problems.push(`${where}: ${result.message}`);
    else if (result.fault) problems.push(`${where}: ${result.fault}`);
    else if (!EXPECTED_EXITS.has(result.exit)) problems.push(`${where}: exit ${result.exit} from ${result.source}`);
  }
}

if (problems.length > 0) {
  console.error(problems.join('\n'));
  process.exit(1);
}
console.log(`${EXAMPLES.length} examples, ${commands} commands, all run`);
