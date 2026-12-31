// Shared ESM wrapper factory for `@stury/wasm` (core) and `@stury/wasm/all`.
// Keeps the compiled `WebAssembly.Module` after `init()` so a trapped
// `WebAssembly.RuntimeError` marks the instance poisoned, bumps `instanceEpoch`
// to invalidate existing compiled handles, and safely re-instantiates on demand.

const encoder = new TextEncoder();
const decoder = new TextDecoder("utf-8", { fatal: false });

const DEFAULT_MAX_INPUT_BYTES = 16 * 1024 * 1024;
const DEFAULT_MAX_OUTPUT_BYTES = 32 * 1024 * 1024;
const DEFAULT_MAX_DEPTH = 128;

const BINARY_FORMATS = new Set(
  "cbor msgpack mp mpk msgpk parquet pq parq orc arrow arrow:stream arrow:file arrow-ipc arrows ipc feather avro avro-ocf sty styf sqlite sqlite3 sqlite-db db xlsx xlsm excel ods odf opendocument protobuf proto-wire binpb pb".split(
    " ",
  ),
);

export class SturyError extends Error {
  constructor(code, message) {
    super(message);
    this.name = "SturyError";
    this.code = code;
  }
}

function toBytes(input) {
  if (typeof input === "string") return encoder.encode(input);
  if (input instanceof Uint8Array) return input;
  if (ArrayBuffer.isView(input)) {
    return new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
  }
  if (input instanceof ArrayBuffer) return new Uint8Array(input);
  throw new SturyError("usage", "expected string or Uint8Array input");
}

function parseWasmError(err) {
  if (err instanceof SturyError) return err;
  const raw = err instanceof Error ? err.message : String(err);
  try {
    const parsed = JSON.parse(raw);
    if (parsed && typeof parsed.code === "string" && typeof parsed.message === "string") {
      return new SturyError(parsed.code, parsed.message);
    }
  } catch {
    // Fall through to plain message.
  }
  return new SturyError("runtime", raw);
}

function isBinaryFormat(name) {
  return typeof name === "string" && BINARY_FORMATS.has(name.trim().toLowerCase());
}

function validateLimit(value, name, fallback) {
  if (value === undefined) return fallback;
  if (typeof value !== "number" || !Number.isInteger(value) || value < 0 || value > 0xffff_ffff) {
    throw new SturyError("usage", `${name} must be an integer in 0..=4294967295`);
  }
  return value;
}

function parseLimits(opts) {
  return [
    validateLimit(opts.maxInputBytes, "maxInputBytes", DEFAULT_MAX_INPUT_BYTES),
    validateLimit(opts.maxOutputBytes, "maxOutputBytes", DEFAULT_MAX_OUTPUT_BYTES),
    validateLimit(opts.maxDepth, "maxDepth", DEFAULT_MAX_DEPTH),
  ];
}

const maxInLimit = (value) => validateLimit(value, "maxInputBytes", DEFAULT_MAX_INPUT_BYTES);

function decodeOutput(out, format) {
  return isBinaryFormat(format) ? out : decoder.decode(out);
}

function validateIndent(value, fallback = 2) {
  if (value === undefined) return fallback;
  if (typeof value !== "number" || !Number.isInteger(value) || value < 0 || value > 8) {
    throw new SturyError("usage", "indent must be an integer in 0..=8");
  }
  return value;
}

const handleRegistry =
  typeof FinalizationRegistry === "function"
    ? new FinalizationRegistry(({ inner, isActive, state }) => {
        if (!state.freed && isActive(state.epoch)) {
          state.freed = true;
          try {
            inner.free();
          } catch {
            // Ignore double-free / poisoned-instance cleanup errors.
          }
        }
      })
    : null;

export function createSturyApi(wasmModuleUrl, loader) {
  let compiledModule = null;
  let mod = null;
  let prevWasmExports = null;
  let initPromise = null;
  let poisoned = false;
  let generation = 0;
  let instanceEpoch = 0;

  async function resolveModule(input) {
    const target = input && typeof input === "object" && "module" in input ? input.module : input;
    if (target instanceof WebAssembly.Module) return target;
    if (target instanceof Uint8Array || target instanceof ArrayBuffer || ArrayBuffer.isView(target)) {
      return WebAssembly.compile(toBytes(target));
    }
    if (target && typeof target.arrayBuffer === "function") {
      const buf = await target.arrayBuffer();
      return WebAssembly.compile(buf);
    }
    const base = typeof globalThis.location?.href === "string" ? globalThis.location.href : undefined;
    const url = target ? new URL(String(target), base) : new URL(wasmModuleUrl);
    if (url.protocol === "file:" && typeof process !== "undefined" && process.versions?.node) {
      const { readFile } = await import("node:fs/promises");
      const bytes = await readFile(url);
      return WebAssembly.compile(bytes);
    }
    const resp = await fetch(url);
    if (!resp.ok) {
      throw new SturyError("runtime", `failed to fetch wasm module (${resp.status})`);
    }
    if (typeof WebAssembly.compileStreaming === "function") {
      try {
        return await WebAssembly.compileStreaming(resp.clone());
      } catch {
        // Fallback when MIME type is not application/wasm.
      }
    }
    return WebAssembly.compile(await resp.arrayBuffer());
  }

  async function instantiateFresh() {
    if (!compiledModule) {
      throw new SturyError("runtime", "stury WASM module is not initialized; call init() first");
    }
    const gen = generation;
    generation += 1;
    const loaded = await loader(gen);
    const exports = await loaded.default({ module_or_path: compiledModule });
    if (prevWasmExports !== null && exports === prevWasmExports) {
      throw new SturyError(
        "runtime",
        "WASM re-instantiation returned the cached module instance; reload required",
      );
    }
    if (mod !== null) {
      instanceEpoch += 1;
    }
    prevWasmExports = exports ?? null;
    mod = loaded;
    poisoned = false;
  }

  async function init(input) {
    if (mod && !poisoned && !input) return;
    if (!initPromise || input) {
      const p = (async () => {
        if (!compiledModule || input) {
          compiledModule = await resolveModule(input);
        }
        await instantiateFresh();
      })().catch((err) => {
        if (initPromise === p) {
          initPromise = null;
        }
        throw err;
      });
      initPromise = p;
    }
    return initPromise;
  }

  function ensureReady() {
    if (!mod) {
      throw new SturyError("runtime", "stury WASM module is not initialized; call init() first");
    }
    if (poisoned) {
      throw new SturyError(
        "runtime",
        "stury WASM instance trapped (poisoned); await init() to re-instantiate safely",
      );
    }
    return mod;
  }

  function callGuarded(fn) {
    const m = ensureReady();
    try {
      return fn(m);
    } catch (err) {
      if (err instanceof WebAssembly.RuntimeError) {
        poisoned = true;
        initPromise = null;
        instanceEpoch += 1;
        throw new SturyError("runtime", `WebAssembly trap (instance reset required): ${err.message}`);
      }
      throw parseWasmError(err);
    }
  }

  function checkHandleEpoch(epoch, freed) {
    if (freed) {
      throw new SturyError("runtime", "compiled handle has already been freed");
    }
    if (epoch !== instanceEpoch || poisoned) {
      throw new SturyError(
        "runtime",
        "compiled handle was invalidated after a WebAssembly trap; recompile after init()",
      );
    }
  }

  function isActiveEpoch(epoch) {
    return epoch === instanceEpoch && !poisoned;
  }

  function callJson(fn) {
    return JSON.parse(callGuarded(fn));
  }

  class WasmHandle {
    #state;

    constructor(inner, epoch) {
      const state = { inner, epoch, freed: false };
      this.#state = state;
      if (handleRegistry) {
        // Detached heldValue holds zero reference to `this` so GC can collect handles.
        handleRegistry.register(this, { inner, isActive: isActiveEpoch, state }, state);
      }
    }

    _inner() {
      checkHandleEpoch(this.#state.epoch, this.#state.freed);
      return this.#state.inner;
    }

    free() {
      const state = this.#state;
      if (state.freed) return;
      state.freed = true;
      if (handleRegistry) handleRegistry.unregister(state);
      if (isActiveEpoch(state.epoch)) {
        callGuarded(() => state.inner.free());
      }
    }
  }

  class CompiledQuery extends WasmHandle {
    eval(input, opts = {}) {
      const inner = this._inner();
      const bytes = toBytes(input);
      const from = opts.from ?? "auto";
      const to = opts.to ?? "json";
      const limits = parseLimits(opts);
      const out = callGuarded(() => inner.eval(bytes, from, to, ...limits));
      return decodeOutput(out, to);
    }
  }

  class CompiledSchema extends WasmHandle {
    validate(input, format = "auto", maxInputBytes = DEFAULT_MAX_INPUT_BYTES) {
      const inner = this._inner();
      const bytes = toBytes(input);
      const maxIn = maxInLimit(maxInputBytes);
      return callJson(() => inner.validate(bytes, format, maxIn));
    }
  }

  return {
    SturyError,
    CompiledQuery,
    CompiledSchema,
    init,
    version: () => callGuarded((m) => m.version()),
    sniff: (input) => callJson((m) => m.sniff_json(toBytes(input))),
    validate: (input, format = "auto", maxInputBytes = DEFAULT_MAX_INPUT_BYTES) => {
      const maxIn = maxInLimit(maxInputBytes);
      return callGuarded((m) => m.validate(toBytes(input), format, maxIn));
    },
    format: (input, fmt = "auto", opts = {}) => {
      const isStr = typeof input === "string";
      const limits = parseLimits(opts);
      const indent = validateIndent(opts.indent, 2);
      const out = callGuarded((m) =>
        m.format_bytes(
          toBytes(input), fmt, indent, Boolean(opts.compact), Boolean(opts.sortKeys), ...limits,
        ),
      );
      return isStr && !isBinaryFormat(fmt) ? decoder.decode(out) : out;
    },
    convert: (input, to, opts = {}) => {
      const limits = parseLimits(opts);
      const indent = validateIndent(opts.indent, 2);
      const out = callGuarded((m) =>
        m.convert_bytes(
          toBytes(input), opts.from ?? "auto", to, indent, Boolean(opts.compact), Boolean(opts.sortKeys), ...limits,
        ),
      );
      return decodeOutput(out, to);
    },
    query: (expr, input, opts = {}) => {
      const to = opts.to ?? "json";
      const limits = parseLimits(opts);
      const out = callGuarded((m) =>
        m.query_bytes(opts.lang ?? "jq", expr, toBytes(input), opts.from ?? "auto", to, ...limits),
      );
      return decodeOutput(out, to);
    },
    diff: (oldInput, newInput, opts = {}) => {
      const limits = parseLimits(opts);
      return callJson((m) =>
        m.diff_bytes(
          toBytes(oldInput), toBytes(newInput), opts.oldFormat ?? "auto", opts.newFormat ?? "auto", ...limits,
        ),
      );
    },
    merge: (base, ours, theirs, opts = {}) => {
      const limits = parseLimits(opts);
      return callJson((m) =>
        m.merge_bytes(
          toBytes(base), toBytes(ours), toBytes(theirs), opts.format ?? "auto", opts.strategy ?? "strict", ...limits,
        ),
      );
    },
    outline: (input, opts = {}) => {
      const limits = parseLimits(opts);
      const budgetBytes = validateLimit(opts.budgetBytes, "budgetBytes", 4096);
      return callJson((m) =>
        m.outline_bytes_json(toBytes(input), opts.format ?? "auto", budgetBytes, opts.pathStyle ?? "jq", ...limits),
      );
    },
    compileQuery: (expr, lang = "jq", maxDepth = DEFAULT_MAX_DEPTH) => {
      const depth = validateLimit(maxDepth, "maxDepth", DEFAULT_MAX_DEPTH);
      const epoch = instanceEpoch;
      return new CompiledQuery(callGuarded((m) => new m.CompiledQuery(lang, expr, depth)), epoch);
    },
    compileSchema: (schemaDoc, dialect = "auto", maxInputBytes = DEFAULT_MAX_INPUT_BYTES) => {
      const maxIn = maxInLimit(maxInputBytes);
      const epoch = instanceEpoch;
      return new CompiledSchema(callGuarded((m) => new m.CompiledSchema(toBytes(schemaDoc), dialect, maxIn)), epoch);
    },
    schema: {
      infer: (input, fmt = "auto", maxInputBytes = DEFAULT_MAX_INPUT_BYTES) => {
        const maxIn = maxInLimit(maxInputBytes);
        return callJson((m) => m.schema_infer_json(toBytes(input), fmt, maxIn));
      },
      validate: (schemaDoc, input, opts = {}) => {
        const maxIn = maxInLimit(opts.maxInputBytes);
        return callJson((m) =>
          m.schema_validate_json(toBytes(schemaDoc), toBytes(input), opts.format ?? "auto", opts.dialect ?? "auto", maxIn),
        );
      },
      codegen: (schemaDoc, target, opts = {}) => {
        const maxIn = maxInLimit(opts.maxInputBytes);
        return callGuarded((m) =>
          m.schema_codegen(toBytes(schemaDoc), target, opts.name ?? "", opts.dialect ?? "auto", maxIn),
        );
      },
      diff: (oldSchema, newSchema, opts = {}) => {
        const maxIn = maxInLimit(opts.maxInputBytes);
        return callJson((m) =>
          m.schema_diff_json(toBytes(oldSchema), toBytes(newSchema), opts.mode ?? "backward", opts.dialect ?? "auto", maxIn),
        );
      },
    },
  };
}
