import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";

const requireBuilt = process.env.STURY_WASM_REQUIRE_BUILT === "1";
const coreWasmPath = fileURLToPath(new URL("../pkg/stury_wasm_bg.wasm", import.meta.url));
const allWasmPath = fileURLToPath(new URL("../pkg-all/stury_wasm_bg.wasm", import.meta.url));

if (!existsSync(coreWasmPath)) {
  if (requireBuilt) {
    throw new Error(`missing required wasm artifact: ${coreWasmPath}`);
  }
  console.log("smoke: skipping runtime assertions (pkg/stury_wasm_bg.wasm not built yet)");
  process.exit(0);
}

async function verifyCore(label, mod) {
  await mod.init();
  assert.equal(typeof mod.version(), "string");

  const s = mod.sniff('{"hello":"world"}');
  assert.equal(s.format, "json");

  mod.validate('{"a":1}', "json");
  assert.equal(mod.query(".items | map(. * 2)", '{"items":[1,2,3]}'), "[2,4,6]");
  assert.equal(
    mod.query("SELECT id FROM _ WHERE id = 2", "id\n1\n2\n", { lang: "sql", from: "csv" }),
    '{"id":2}',
  );
  assert.equal(
    mod.convert('{"b":1,"a":2}', "json", { indent: 0, sortKeys: true }).trim(),
    '{"a":2,"b":1}',
  );

  const yaml = mod.convert('{"k":"v"}', "yaml");
  assert.match(yaml, /k:\s*v/);

  const mdJson = mod.convert("# Title\n\nHello **world**.\n", "json", { from: "markdown" });
  assert.match(mdJson, /Title/);

  const lfJson = mod.convert("level=info status=200 msg=\"ok\"\n", "json", { from: "logfmt" });
  assert.match(lfJson, /200/);

  const tpJson = mod.convert('name: "api"\nport: 8080\n', "json", { from: "textproto" });
  assert.match(tpJson, /8080/);

  const patch = mod.diff('{"a":1}', '{"a":2}');
  assert.ok(Array.isArray(patch) && patch.length === 1);

  const merged = mod.merge('{"a":1,"b":2}', '{"a":10,"b":2}', '{"a":1,"b":20}', {
    format: "json",
    strategy: "fail",
  });
  assert.equal(merged.has_conflicts, false);
  assert.match(merged.merged, /10/);
  assert.match(merged.merged, /20/);

  const outline = mod.outline('{"user":{"id":1}}', { budgetBytes: 512, pathStyle: "json-pointer" });
  assert.ok(outline && typeof outline === "object");

  const inferred = mod.schema.infer('{"id":1,"name":"ada"}');
  assert.equal(inferred.type, "object");

  const cq = mod.compileQuery(".x + 1", "jq");
  try {
    assert.equal(cq.eval('{"x":41}'), "42");
  } finally {
    cq.free();
  }
  assert.throws(() => cq.eval('{"x":1}'), (err) => err instanceof mod.SturyError);

  const cs = mod.compileSchema('{"type":"object","required":["x"]}', "json-schema");
  try {
    assert.equal(cs.validate('{"x":1}').valid, true);
    assert.equal(cs.validate("{}").valid, false);
  } finally {
    cs.free();
  }
  assert.throws(() => cs.validate("{}"), (err) => err instanceof mod.SturyError);
  console.log(`smoke (${label}): ok`);
}

const core = await import("../js/index.mjs");
await verifyCore("core", core);

if (!existsSync(allWasmPath)) {
  if (requireBuilt) {
    throw new Error(`missing required wasm artifact: ${allWasmPath}`);
  }
  console.log("smoke: skipping all-formats assertions (pkg-all/stury_wasm_bg.wasm not built yet)");
  process.exit(0);
}

const all = await import("../js/index-all.mjs");
await verifyCore("all", all);

// Verify columnar/spreadsheet conversion works in the `all` build (CSV -> Parquet -> CSV).
const csv = "id,name\n1,ada\n2,grace\n";
const pq = all.convert(csv, "parquet", { from: "csv" });
assert.ok(pq instanceof Uint8Array && pq.byteLength > 8, "expected non-empty Parquet bytes");
assert.equal(all.sniff(pq).format, "parquet");
const backCsv = all.convert(pq, "csv", { from: "parquet" });
assert.match(backCsv, /grace/);
console.log("smoke (all formats): ok");
