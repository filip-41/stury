import { createSturyApi } from "./shared.mjs";

const api = createSturyApi(
  new URL("../pkg-all/stury_wasm_bg.wasm", import.meta.url),
  (gen) =>
    gen === 0 ? import("../pkg-all/stury_wasm.js") : import(`../pkg-all/stury_wasm.js?gen=${gen}`),
);

export const load = () => Promise.resolve(api);
api.load = load;

export const {
  SturyError,
  CompiledQuery,
  CompiledSchema,
  init,
  version,
  sniff,
  validate,
  format,
  convert,
  query,
  diff,
  merge,
  outline,
  compileQuery,
  compileSchema,
  schema,
} = api;

export default api;
