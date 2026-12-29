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

  class CompiledQuery {
    constructor() {
      throw new SturyError("usage", "use compileQuery() after await init()");
    }

    static [Symbol.hasInstance](instance) {
      if (this === CompiledQuery && loadedMod && instance instanceof loadedMod.CompiledQuery) return true;
      return Function.prototype[Symbol.hasInstance].call(this, instance);
    }
  }

  class CompiledSchema {
    constructor() {
      throw new SturyError("usage", "use compileSchema() after await init()");
    }

    static [Symbol.hasInstance](instance) {
      if (this === CompiledSchema && loadedMod && instance instanceof loadedMod.CompiledSchema) return true;
      return Function.prototype[Symbol.hasInstance].call(this, instance);
    }
  }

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

  return {
    load,
    async init(input) {
      const m = await load();
      return m.init(input);
    },
    SturyError,
    CompiledQuery,
    CompiledSchema,
    version: () => reqMod().version(),
    sniff: (input) => reqMod().sniff(input),
    validate: (input, format, maxInputBytes) => reqMod().validate(input, format, maxInputBytes),
    format: (input, fmt, opts) => reqMod().format(input, fmt, opts),
    convert: (input, to, opts) => reqMod().convert(input, to, opts),
    query: (expr, input, opts) => reqMod().query(expr, input, opts),
    diff: (oldInput, newInput, opts) => reqMod().diff(oldInput, newInput, opts),
    merge: (base, ours, theirs, opts) => reqMod().merge(base, ours, theirs, opts),
    outline: (input, opts) => reqMod().outline(input, opts),
    compileQuery: (expr, lang, maxDepth) => reqMod().compileQuery(expr, lang, maxDepth),
    compileSchema: (schemaDoc, dialect, maxInputBytes) =>
      reqMod().compileSchema(schemaDoc, dialect, maxInputBytes),
    schema: {
      infer: (input, fmt, maxInputBytes) => reqMod().schema.infer(input, fmt, maxInputBytes),
      validate: (schemaDoc, input, opts) => reqMod().schema.validate(schemaDoc, input, opts),
      codegen: (schemaDoc, target, opts) => reqMod().schema.codegen(schemaDoc, target, opts),
      diff: (oldSchema, newSchema, opts) => reqMod().schema.diff(oldSchema, newSchema, opts),
    },
  };
}

module.exports = { createCjsBridge };
