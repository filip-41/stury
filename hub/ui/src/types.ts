export type AccessLevel = 'read_write' | 'read_only' | 'excluded';
export type SourceKind = 'local' | 'git' | 's3';

export interface WorkspaceInfo {
  name: string;
  root_path?: string;
  read_only: boolean;
  auto_sync?: boolean;
  mcp_endpoint?: string;
  stury_version: string;
  hub_version?: string;
  last_synced_at?: string | number | null;
  mcp_enabled_tools?: number;
  mcp_total_tools?: number;
  capabilities: {
    inspect: boolean;
    query_langs: string[];
    schema_langs: string[];
    schema_infer_langs: string[];
    edit: boolean;
    sse: boolean;
    mcp?: boolean;
  };
}

export interface FileEntry {
  path: string;
  source_id: string;
  format: string;
  format_id: number;
  size: number;
  mtime: number;
  editable: boolean;
  access: AccessLevel;
  is_binary: boolean;
  is_tabular: boolean;
  row_count?: number;
  sheets_count?: number;
  tables_count?: number;
  has_formulas?: boolean;
}

export interface SourceInfo {
  id: string;
  name: string;
  kind: SourceKind;
  path: string;
  paused: boolean;
  schema?: string | null;
  is_primary: boolean;
  file_count: number;
  formats: string[];
  last_synced_at: number;
  watching: boolean;
}

export interface ExposureRule {
  id: string;
  pattern: string;
  source: string;
  source_id?: string | null;
  access: AccessLevel;
  schema?: string | null;
}

export interface McpToolInfo {
  id: string;
  description: string;
  enabled: boolean;
}

export interface McpConfigResponse {
  auto_sync: boolean;
  enabled_tools: string[];
  tools: McpToolInfo[];
  endpoint_path: string;
  stdio_command: string;
}

export interface ActivityEntry {
  id: string;
  timestamp: number;
  actor: string;
  tool: string;
  target?: string | null;
  summary: string;
  status: 'ok' | 'error' | string;
  elapsed_ms: number;
}

export interface SearchResultItem {
  kind: 'file' | 'sheet' | 'table' | 'column' | 'key' | string;
  path: string;
  source_id: string;
  format: string;
  name: string;
  sheet?: string | null;
  table?: string | null;
  access: AccessLevel;
}

export interface TableInspect {
  name: string;
  display_name?: string;
  ref: string;
  columns: string[];
}

export interface DefinedNameInspect {
  name: string;
  value: string;
}

export interface SheetInspect {
  name: string;
  index: number;
  state: string;
  hidden: boolean;
  row_count: number;
  col_count: number;
  headers: string[];
  has_formulas: boolean;
  missing_cached_formulas: number;
  tables?: TableInspect[];
}

export interface InspectInfo {
  path?: string;
  source_id?: string;
  etag?: string;
  access?: AccessLevel;
  format: string;
  size_bytes: number;
  node_count?: number;
  root_kind?: string;
  num_rows?: number;
  num_row_groups?: number;
  has_macros?: boolean;
  pivot_cache_count?: number;
  defined_names?: DefinedNameInspect[];
  sheets?: SheetInspect[];
  columns?: Array<string | Record<string, unknown>>;
  keys?: string[];
  facts?: string[];
}

export interface CellFact {
  formula?: string;
  comment?: string;
  merge?: string;
}

export interface PagePayload {
  total_rows: number;
  offset: number;
  limit: number;
  headers: string[];
  rows: unknown[];
  cell_facts?: Record<string, CellFact>;
}

export interface FileDataResponse {
  kind: 'table' | 'binary_projected' | 'document';
  path: string;
  format: string;
  etag: string;
  size: number;
  sheet?: string | null;
  page?: PagePayload;
  projected_format?: string;
  raw_text?: string | null;
  truncated?: boolean;
  parsed?: unknown;
}

export interface FileRawResponse {
  path: string;
  format: string;
  size: number;
  is_binary: boolean;
  content?: string | null;
  truncated: boolean;
  line_count?: number | null;
  encoding: 'utf-8' | 'binary';
}

export interface SaveFileRequest {
  path: string;
  content: string;
  is_base64?: boolean;
  overwrite?: boolean;
}

export interface SaveFileResponse {
  path: string;
  byte_len: number;
  created: boolean;
  format: string;
}

export type QueryLang = 'sql' | 'jq' | 'jsonpath' | 'xpath' | 'css';

export interface QueryResponse {
  lang: string;
  count: number;
  truncated: boolean;
  elapsed_ms: number;
  columns: string[];
  rows: unknown[];
}

export interface SavedQuery {
  id: string;
  name: string;
  lang: QueryLang;
  expr: string;
  file?: string | null;
  description: string;
  updated_at: string;
}

export interface SchemaErrorItem {
  path: string;
  line: number;
  col: number;
  at: number | null;
  keyword: string;
  message: string;
}

export interface SchemaCheckResponse {
  valid: boolean;
  error_count: number;
  errors: SchemaErrorItem[];
}

export interface SchemaInferResponse {
  lang: string;
  schema: string;
}

export interface ConvertRequest {
  path: string;
  sheet?: string;
  table?: string;
  range?: string;
  defined_name?: string;
  to: string;
  compact?: boolean;
  indent?: number;
  tab?: boolean;
  sort_keys?: boolean;
  ascii?: boolean;
  delim?: string;
  no_header?: boolean;
  crlf?: boolean;
  grow_header?: boolean;
  yaml_dialect?: 'core' | 'json' | 'failsafe' | '1.1';
  xml_root?: string;
  allow_mixed?: boolean;
  out_sheet?: string;
  infer?: boolean;
}

export interface FormatRequest {
  value: unknown;
  to: string;
  compact?: boolean;
  indent?: number;
  tab?: boolean;
  sort_keys?: boolean;
  ascii?: boolean;
  delim?: string;
  no_header?: boolean;
  crlf?: boolean;
  grow_header?: boolean;
  yaml_dialect?: 'core' | 'json' | 'failsafe' | '1.1';
  xml_root?: string;
  allow_mixed?: boolean;
  out_sheet?: string;
}

export interface ConvertResponse {
  to: string;
  is_binary: boolean;
  byte_len: number;
  content?: string | null;
  base64?: string;
  dropped_facts: string[];
}

export interface StagedOp {
  id: string;
  op: 'set' | 'del';
  pointer: string;
  value?: unknown;
  label?: string;
}

export interface CellDiffItem {
  sheet: string;
  row: number | null;
  column: string;
  pointer: string;
  op: string;
  old: unknown;
  new: unknown;
}

export interface EditPreviewResponse {
  path: string;
  etag: string;
  new_etag: string;
  diff: string;
  cell_diffs?: CellDiffItem[] | null;
  dropped_facts: string[];
  preview_bytes_len: number;
}

export interface EditCommitResponse {
  ok: boolean;
  path: string;
  etag: string;
  bytes_written: number;
  dropped_facts: string[];
  diff: string;
  cell_diffs?: CellDiffItem[] | null;
}

export interface DirectoryEntry {
  name: string;
  path: string;
  is_mounted?: boolean;
  has_children?: boolean;
}

export interface DirectoryBrowseResponse {
  current: string;
  parent?: string | null;
  home?: string | null;
  workspace_root?: string | null;
  workspace_parent?: string | null;
  exists?: boolean;
  prefix_filter?: string | null;
  truncated?: boolean;
  entries: DirectoryEntry[];
}

export interface ToastItem {
  id: string;
  kind: 'success' | 'info' | 'warning' | 'error';
  title: string;
  detail?: string;
  durationMs?: number;
  closing?: boolean;
  action?: {
    label: string;
    onClick: () => void;
  };
}
