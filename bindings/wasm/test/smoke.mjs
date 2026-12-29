import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";

const wasmPath = fileURLToPath(new URL("../pkg/stury_wasm_bg.wasm", import.meta.url));
if (!existsSync(wasmPath)) {
  console.log("smoke: skipping runtime assertions (pkg/stury_wasm_bg.wasm not built yet)");
  process.exit(0);
}

const stury = await import("../js/index.mjs");
await stury.init();

assert.equal(typeof stury.version(), "string");

const s = stury.sniff('{"hello":"world"}');
assert.equal(s.format, "json");

stury.validate('{"a":1}', "json");
assert.equal(stury.query(".items | map(. * 2)", '{"items":[1,2,3]}'), "[2,4,6]");
assert.equal(stury.format('{"b":1,"a":2}', "json", { compact: true, sortKeys: true }), '{"a":2,"b":1}');

const yaml = stury.convert('{"k":"v"}', "yaml");
assert.match(yaml, /k:\s*v/);

const patch = stury.diff('{"a":1}', '{"a":2}');
assert.ok(Array.isArray(patch) && patch.length === 1);

const merged = stury.merge('{"a":1,"b":2}', '{"a":10,"b":2}', '{"a":1,"b":20}', { format: "json" });
assert.equal(merged.has_conflicts, false);
assert.match(merged.merged, /10/);
assert.match(merged.merged, /20/);

const outline = stury.outline('{"user":{"id":1}}', { budgetBytes: 512 });
assert.ok(outline && typeof outline === "object");

const inferred = stury.schema.infer('{"id":1,"name":"ada"}');
assert.equal(inferred.type, "object");

const cq = stury.compileQuery(".x + 1", "jq");
try {
  assert.equal(cq.eval('{"x":41}'), "42");
} finally {
  cq.free();
}

assert.throws(() => cq.eval('{"x":1}'), (err) => err instanceof stury.SturyError);
console.log("smoke: ok");
