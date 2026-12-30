export type ErrorCode =
  | "usage"
  | "parse"
  | "compile"
  | "schema"
  | "limit"
  | "conflict"
  | "runtime"
  | "unsupported";

export type QueryLang = "jq" | "sq" | "sql";
export type SchemaDialect = "auto" | "json" | "ddl" | "xsd" | "dtd";
export type CodegenTarget = "rust" | "typescript" | "python" | "sql" | "json-schema";
export type CompatMode = "backward" | "forward" | "full";
export type MergeStrategy = "strict" | "ours" | "theirs" | "conflict-markers";
export type PathStyle = "jq" | "sq" | "pointer";

export type TextFormat =
  | "auto"
  | "json"
  | "jsonc"
  | "json5"
  | "ndjson"
  | "json-seq"
  | "csv"
  | "tsv"
  | "yaml"
  | "toml"
  | "hcl"
  | "xml"
  | "html"
  | "markdown"
  | "ini"
  | "dotenv"
  | "properties"
  | "lua"
  | "logfmt"
  | "textproto";

export type BinaryFormat =
  | "cbor"
  | "msgpack"
  | "parquet"
  | "orc"
  | "arrow"
  | "arrow:file"
  | "arrow:stream"
  | "avro"
  | "sqlite"
  | "protobuf"
  | "sty"
  | "xlsx"
  | "xlsm"
  | "ods";

export type DataFormat = TextFormat | BinaryFormat | (string & {});

export interface LimitOptions {
  /** Maximum input byte length (default: 16 MiB, cap: 128 MiB). */
  maxInputBytes?: number;
  /** Maximum output byte length (default: 32 MiB, cap: 128 MiB). */
  maxOutputBytes?: number;
  /** Maximum container nesting depth (default: 128). */
  maxDepth?: number;
}

export interface FormatOptions extends LimitOptions {
  /** Indentation width (0 for compact, 1-8 for pretty). */
  indent?: number;
  /** Emit compact single-line output. */
  compact?: boolean;
  /** Sort object/map keys lexicographically. */
  sortKeys?: boolean;
}

export interface ConvertOptions extends FormatOptions {
  /** Input format name or `"auto"` to sniff. */
  from?: DataFormat;
}

export interface QueryOptions extends LimitOptions {
  /** Query language (default: `"jq"`). */
  lang?: QueryLang;
  /** Input format name or `"auto"` to sniff. */
  from?: DataFormat;
  /** Output format name (default: `"json"`). */
  to?: DataFormat;
}

export interface DiffOptions extends LimitOptions {
  /** Input format for `oldInput` (default: `"auto"`). */
  oldFormat?: DataFormat;
  /** Input format for `newInput` (default: `"auto"`). */
  newFormat?: DataFormat;
}

export interface MergeOptions extends LimitOptions {
  /** Input format (default: `"auto"`). */
  format?: DataFormat;
  /** Conflict handling strategy (default: `"strict"`). */
  strategy?: MergeStrategy;
}

export interface OutlineOptions extends LimitOptions {
  /** Input format (default: `"auto"`). */
  format?: DataFormat;
  /** Target output budget in bytes (default: 4096). */
  budgetBytes?: number;
  /** Copyable path notation (default: `"jq"`). */
  pathStyle?: PathStyle;
}

export interface InitInput {
  /** Pre-compiled `WebAssembly.Module`, raw WASM bytes, URL, or fetch Response. */
  module?: WebAssembly.Module | BufferSource | URL | string | Response;
}

export class SturyError extends Error {
  readonly code: ErrorCode;
  constructor(code: ErrorCode, message: string);
}

export interface SniffResult {
  format: string | null;
  confidence: string;
  encoding: string;
  compression: string;
  ambiguous: boolean;
}

export interface ValidationDetail {
  pointer: string;
  message: string;
}

export interface ValidationReport {
  valid: boolean;
  truncated: boolean;
  errors: ValidationDetail[];
}

export interface MergeConflict {
  pointer: string;
  kind: string;
}

export interface MergeResult {
  merged: string;
  has_conflicts: boolean;
  conflicts: MergeConflict[];
}

export interface SchemaDiffFinding {
  pointer: string;
  change_kind: string;
  classification: "compatible" | "review_required" | "breaking";
  summary: string;
  witness?: string;
  violated_rule?: string;
  failing_path?: string;
}

export interface SchemaDiffReport {
  mode: "backward" | "forward" | "full";
  verdict: "compatible" | "review_required" | "breaking";
  requires_data_scan: boolean;
  findings: SchemaDiffFinding[];
}

/** Pre-compiled reusable query handle backed by `FinalizationRegistry` + manual `.free()`. */
export class CompiledQuery {
  eval(input: string | Uint8Array, opts?: Omit<QueryOptions, "lang"> & { to?: TextFormat }): string;
  eval(input: string | Uint8Array, opts: Omit<QueryOptions, "lang"> & { to: BinaryFormat }): Uint8Array;
  eval(input: string | Uint8Array, opts?: Omit<QueryOptions, "lang">): string | Uint8Array;
  free(): void;
}

/** Pre-compiled reusable schema handle backed by `FinalizationRegistry` + manual `.free()`. */
export class CompiledSchema {
  validate(input: string | Uint8Array, format?: DataFormat, maxInputBytes?: number): ValidationReport;
  free(): void;
}

export function load(): Promise<SturyApi>;
export function init(
  input?: InitInput | WebAssembly.Module | BufferSource | URL | string | Response,
): Promise<void>;
export function version(): string;
export function sniff(input: string | Uint8Array): SniffResult;
export function validate(input: string | Uint8Array, format?: DataFormat, maxInputBytes?: number): void;
export function format(input: string, format?: TextFormat, opts?: FormatOptions): string;
export function format(input: Uint8Array, format?: DataFormat, opts?: FormatOptions): Uint8Array;
export function format(input: string | Uint8Array, format?: DataFormat, opts?: FormatOptions): string | Uint8Array;

export function convert(
  input: string | Uint8Array,
  to: TextFormat,
  opts?: ConvertOptions,
): string;
export function convert(
  input: string | Uint8Array,
  to: BinaryFormat,
  opts?: ConvertOptions,
): Uint8Array;
export function convert(
  input: string | Uint8Array,
  to: DataFormat,
  opts?: ConvertOptions,
): string | Uint8Array;

export function query(
  expr: string,
  input: string | Uint8Array,
  opts?: QueryOptions & { to?: TextFormat },
): string;
export function query(
  expr: string,
  input: string | Uint8Array,
  opts: QueryOptions & { to: BinaryFormat },
): Uint8Array;
export function query(
  expr: string,
  input: string | Uint8Array,
  opts?: QueryOptions,
): string | Uint8Array;

export function diff(
  oldInput: string | Uint8Array,
  newInput: string | Uint8Array,
  opts?: DiffOptions,
): unknown[];

export function merge(
  base: string | Uint8Array,
  ours: string | Uint8Array,
  theirs: string | Uint8Array,
  opts?: MergeOptions,
): MergeResult;

export function outline(
  input: string | Uint8Array,
  opts?: OutlineOptions,
): Record<string, unknown>;

export function compileQuery(expr: string, lang?: QueryLang, maxDepth?: number): CompiledQuery;
export function compileSchema(
  schema: string | Uint8Array,
  dialect?: SchemaDialect,
  maxInputBytes?: number,
): CompiledSchema;

export const schema: {
  infer(input: string | Uint8Array, format?: DataFormat, maxInputBytes?: number): Record<string, unknown>;
  validate(
    schemaDoc: string | Uint8Array,
    input: string | Uint8Array,
    opts?: { format?: DataFormat; dialect?: SchemaDialect; maxInputBytes?: number },
  ): ValidationReport;
  codegen(
    schemaDoc: string | Uint8Array,
    target: CodegenTarget,
    opts?: { name?: string; dialect?: SchemaDialect; maxInputBytes?: number },
  ): string;
  diff(
    oldSchema: string | Uint8Array,
    newSchema: string | Uint8Array,
    opts?: { mode?: CompatMode; dialect?: SchemaDialect; maxInputBytes?: number },
  ): SchemaDiffReport;
};

export interface SturyApi {
  SturyError: typeof SturyError;
  CompiledQuery: typeof CompiledQuery;
  CompiledSchema: typeof CompiledSchema;
  load: typeof load;
  init: typeof init;
  version: typeof version;
  sniff: typeof sniff;
  validate: typeof validate;
  format: typeof format;
  convert: typeof convert;
  query: typeof query;
  diff: typeof diff;
  merge: typeof merge;
  outline: typeof outline;
  compileQuery: typeof compileQuery;
  compileSchema: typeof compileSchema;
  schema: typeof schema;
}

declare const api: SturyApi;

export default api;
