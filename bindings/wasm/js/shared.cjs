"use strict";

// Shared CommonJS bridge factory delegating the full `@stury/wasm` API to an ESM entrypoint.
// `SturyError`, `CompiledQuery`, and `CompiledSchema` are safe to import/destructure
// before `await init()` (or `await load()`).
function createCjsBridge(esmPath) {
  let loadedMod = null;
  let loadedPromise = null;

  class SturyError extends Error {
    constructor(code, message) {
      super(message);
      this.name = "SturyError";
      this.code = code;
    }

    static [Symbol.hasInstance](instance) {
      if (this === SturyError && loadedMod && instance instanceof loadedMod.SturyError) return true;
      return Function.prototype[Symbol.hasInstance].call(this, instance);
    }
  }

  function makeHandleProxy(name, factory) {
    const cls = {
      [name]: class {
        constructor() {
          throw new SturyError("usage", `use ${factory}() after await init()`);
        }

        static [Symbol.hasInstance](instance) {
          if (this === cls && loadedMod && instance instanceof loadedMod[name]) return true;
          return Function.prototype[Symbol.hasInstance].call(this, instance);
        }
      },
    }[name];
    return cls;
  }

  const CompiledQuery = makeHandleProxy("CompiledQuery", "compileQuery");
  const CompiledSchema = makeHandleProxy("CompiledSchema", "compileSchema");

  function load() {
    if (!loadedPromise) {
      loadedPromise = import(esmPath)
        .then((m) => {
          loadedMod = m;
          return m;
        })
        .catch((err) => {
          loadedPromise = null;
          throw err;
        });
    }
    return loadedPromise;
  }

  function reqMod() {
    if (!loadedMod) {
      throw new SturyError(
        "runtime",
        "stury WASM module is not initialized; await init() or load() first"
      );
    }
    return loadedMod;
  }

  const api = {
    load,
    async init(input) {
      return (await load()).init(input);
    },
    SturyError,
    CompiledQuery,
    CompiledSchema,
    schema: Object.fromEntries(
      ["infer", "validate", "codegen", "diff"].map((k) => [k, (...a) => reqMod().schema[k](...a)]),
    ),
  };
  for (const k of [
    "version", "sniff", "validate", "format", "convert", "query",
    "diff", "merge", "outline", "compileQuery", "compileSchema",
  ]) {
    api[k] = (...a) => reqMod()[k](...a);
  }
  return api;
}

module.exports = { createCjsBridge };
