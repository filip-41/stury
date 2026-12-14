import type {
  AccessLevel,
  ActivityEntry,
  ConvertRequest,
  ConvertResponse,
  DirectoryBrowseResponse,
  EditCommitResponse,
  EditPreviewResponse,
  ExposureRule,
  FileDataResponse,
  FileEntry,
  FileRawResponse,
  FormatRequest,
  InspectInfo,
  McpConfigResponse,
  QueryLang,
  QueryResponse,
  SavedQuery,
  SaveFileRequest,
  SaveFileResponse,
  SchemaCheckResponse,
  SchemaInferResponse,
  SearchResultItem,
  SourceInfo,
  SourceKind,
  StagedOp,
  WorkspaceInfo,
} from './types';

export class ApiClientError extends Error {
  status: number;
  code: string;
  currentEtag?: string;
  formulaProtected?: boolean;

  constructor(
    status: number,
    code: string,
    message: string,
    currentEtag?: string,
    formulaProtected?: boolean,
  ) {
    super(message);
    this.status = status;
    this.code = code;
    this.currentEtag = currentEtag;
    this.formulaProtected = formulaProtected;
  }
}

export interface EditPayload {
  etag: string;
  sheet?: string;
  table?: string;
  range?: string;
  ops?: Array<{ op: 'set' | 'del'; pointer: string; value?: unknown }>;
  jq_expr?: string;
  reflow?: boolean;
  edit_anchors?: boolean;
  overwrite_formulas?: boolean;
}

function encodePath(path: string): string {
  return path.split('/').map(encodeURIComponent).join('/');
}

async function reqJson<T>(url: string, init?: RequestInit): Promise<T> {
  const res = await fetch(url, init);
  const text = await res.text();
  let data: Record<string, unknown> = {};
  try {
    data = text ? (JSON.parse(text) as Record<string, unknown>) : {};
  } catch {
    data = { message: text || res.statusText };
  }
  if (!res.ok) {
    throw new ApiClientError(
      res.status,
      String(data.error ?? 'error'),
      String(data.message ?? res.statusText),
      typeof data.current_etag === 'string' ? data.current_etag : undefined,
      data.formula_protected === true,
    );
  }
  return data as unknown as T;
}

function postJson<T>(
  url: string,
  body?: unknown,
  signal?: AbortSignal,
): Promise<T> {
  return reqJson<T>(url, {
    method: 'POST',
    headers: body !== undefined ? { 'Content-Type': 'application/json' } : undefined,
    body: body !== undefined ? JSON.stringify(body) : undefined,
    signal,
  });
}

function putJson<T>(url: string, body: unknown): Promise<T> {
  return reqJson<T>(url, {
    method: 'PUT',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  });
}

function deleteJson<T>(url: string): Promise<T> {
  return reqJson<T>(url, { method: 'DELETE' });
}

export function fetchWorkspace(): Promise<WorkspaceInfo> {
  return reqJson<WorkspaceInfo>('/api/v1/workspace');
}

export function browseDirectories(
  path?: string,
  showHidden = false,
  signal?: AbortSignal,
): Promise<DirectoryBrowseResponse> {
  const params = new URLSearchParams();
  if (path) params.set('path', path);
  if (showHidden) params.set('show_hidden', 'true');
  const qs = params.toString();
  return reqJson<DirectoryBrowseResponse>(
    `/api/v1/fs/browse${qs ? `?${qs}` : ''}`,
    { signal },
  );
}

export async function fetchFiles(): Promise<FileEntry[]> {
  const res = await reqJson<{ files: FileEntry[] }>('/api/v1/files');
  return res.files;
}

// ---- Knowledge Pool: Sources, Rules, MCP Config, Activity, Search

export async function fetchSources(): Promise<SourceInfo[]> {
  const res = await reqJson<{ sources: SourceInfo[] }>('/api/v1/sources');
  return res.sources;
}

export function createSource(body: {
  path: string;
  name?: string;
  id?: string;
  kind?: SourceKind;
  schema?: string;
}): Promise<{ source: SourceInfo; sources: SourceInfo[] }> {
  return postJson<{ source: SourceInfo; sources: SourceInfo[] }>(
    '/api/v1/sources',
    body,
  );
}

export function updateSource(
  id: string,
  body: { status?: 'active' | 'paused' },
): Promise<{ source: SourceInfo }> {
  return putJson<{ source: SourceInfo }>(
    `/api/v1/sources/${encodeURIComponent(id)}`,
    body,
  );
}

export function deleteSource(
  id: string,
): Promise<{ ok: boolean; sources: SourceInfo[] }> {
  return deleteJson<{ ok: boolean; sources: SourceInfo[] }>(
    `/api/v1/sources/${encodeURIComponent(id)}`,
  );
}

export function syncAllSources(): Promise<{ ok: boolean; sources: SourceInfo[] }> {
  return postJson<{ ok: boolean; sources: SourceInfo[] }>('/api/v1/sources/sync');
}

export function syncSource(
  id: string,
): Promise<{ ok: boolean; source: SourceInfo }> {
  return postJson<{ ok: boolean; source: SourceInfo }>(
    `/api/v1/sources/${encodeURIComponent(id)}/sync`,
  );
}

export function toggleSourcePause(
  id: string,
  paused?: boolean,
): Promise<{ ok: boolean; source: SourceInfo }> {
  return postJson<{ ok: boolean; source: SourceInfo }>(
    `/api/v1/sources/${encodeURIComponent(id)}/pause`,
    paused !== undefined ? { paused } : undefined,
  );
}

export async function fetchRules(): Promise<ExposureRule[]> {
  const res = await reqJson<{ rules: ExposureRule[] }>('/api/v1/rules');
  return res.rules;
}

export function createRule(body: {
  pattern: string;
  source?: string;
  source_id?: string | null;
  access: AccessLevel;
  schema?: string;
}): Promise<{ rule: ExposureRule; rules: ExposureRule[] }> {
  return postJson<{ rule: ExposureRule; rules: ExposureRule[] }>(
    '/api/v1/rules',
    body,
  );
}

export function updateRule(
  id: string,
  body: {
    pattern?: string;
    source?: string;
    source_id?: string | null;
    access?: AccessLevel;
    schema?: string | null;
  },
): Promise<{ rule: ExposureRule; rules: ExposureRule[] }> {
  return putJson<{ rule: ExposureRule; rules: ExposureRule[] }>(
    `/api/v1/rules/${encodeURIComponent(id)}`,
    body,
  );
}

export function deleteRule(
  id: string,
): Promise<{ ok: boolean; rules: ExposureRule[] }> {
  return deleteJson<{ ok: boolean; rules: ExposureRule[] }>(
    `/api/v1/rules/${encodeURIComponent(id)}`,
  );
}

export function fetchMcpConfig(): Promise<McpConfigResponse> {
  return reqJson<McpConfigResponse>('/api/v1/mcp/config');
}

export function updateMcpConfig(body: {
  auto_sync?: boolean;
  enabled_tools?: string[];
}): Promise<McpConfigResponse> {
  return putJson<McpConfigResponse>('/api/v1/mcp/config', body);
}

export async function fetchActivity(limit = 100): Promise<ActivityEntry[]> {
  const res = await reqJson<{ activity: ActivityEntry[] }>(
    `/api/v1/activity?limit=${limit}`,
  );
  return res.activity;
}

export async function searchIndex(
  q: string,
  limit = 20,
  signal?: AbortSignal,
): Promise<SearchResultItem[]> {
  const params = new URLSearchParams({ q, limit: String(limit) });
  const res = await reqJson<{ query: string; results: SearchResultItem[] }>(
    `/api/v1/search?${params.toString()}`,
    { signal },
  );
  return res.results;
}

// ---- Saved Queries

export async function fetchSavedQueries(): Promise<SavedQuery[]> {
  const res = await reqJson<{ queries: SavedQuery[] }>('/api/v1/queries');
  return res.queries ?? [];
}

export async function createSavedQuery(body: {
  name: string;
  lang: QueryLang;
  expr: string;
  file?: string | null;
  description?: string;
}): Promise<SavedQuery> {
  const res = await postJson<{ query: SavedQuery }>('/api/v1/queries', body);
  return res.query;
}

export async function updateSavedQuery(
  id: string,
  body: {
    name?: string;
    lang?: QueryLang;
    expr?: string;
    file?: string | null;
    description?: string;
  },
): Promise<SavedQuery> {
  const res = await putJson<{ query: SavedQuery }>(
    `/api/v1/queries/${encodeURIComponent(id)}`,
    body,
  );
  return res.query;
}

export function deleteSavedQuery(
  id: string,
): Promise<{ deleted: true; id: string }> {
  return deleteJson<{ deleted: true; id: string }>(
    `/api/v1/queries/${encodeURIComponent(id)}`,
  );
}

// ---- File Inspection, Raw, Save, Data, Query, Format, Schema, Convert, Surgical Edit

export function inspectFile(
  path: string,
  signal?: AbortSignal,
): Promise<InspectInfo> {
  return reqJson<InspectInfo>(`/api/v1/files/${encodePath(path)}/inspect`, {
    signal,
  });
}

export function fetchFileRaw(
  path: string,
  signal?: AbortSignal,
): Promise<FileRawResponse> {
  return reqJson<FileRawResponse>(`/api/v1/files/${encodePath(path)}/raw`, {
    signal,
  });
}

export function saveFile(
  body: SaveFileRequest,
  signal?: AbortSignal,
): Promise<SaveFileResponse> {
  return postJson<SaveFileResponse>('/api/v1/files/save', body, signal);
}

export function fetchFileData(
  path: string,
  opts: {
    sheet?: string;
    table?: string;
    range?: string;
    offset?: number;
    limit?: number;
    raw?: boolean;
  } = {},
  signal?: AbortSignal,
): Promise<FileDataResponse> {
  const params = new URLSearchParams();
  if (opts.sheet) params.set('sheet', opts.sheet);
  if (opts.table) params.set('table', opts.table);
  if (opts.range) params.set('range', opts.range);
  if (opts.offset !== undefined) params.set('offset', String(opts.offset));
  if (opts.limit !== undefined) params.set('limit', String(opts.limit));
  if (opts.raw) params.set('raw', 'true');
  const qs = params.toString();
  return reqJson<FileDataResponse>(
    `/api/v1/files/${encodePath(path)}/data${qs ? `?${qs}` : ''}`,
    { signal },
  );
}

export function runQuery(
  body: {
    lang: QueryLang;
    expr: string;
    path?: string;
    sheet?: string;
    table?: string;
    limit?: number;
  },
  signal?: AbortSignal,
): Promise<QueryResponse> {
  return postJson<QueryResponse>('/api/v1/query', body, signal);
}

export function formatValue(
  body: FormatRequest,
  signal?: AbortSignal,
): Promise<ConvertResponse> {
  return postJson<ConvertResponse>('/api/v1/format', body, signal);
}

export function checkSchema(
  body: {
    path: string;
    schema_path?: string;
    schema_text?: string;
    schema_lang?: string;
    sheet?: string;
    table?: string;
  },
  signal?: AbortSignal,
): Promise<SchemaCheckResponse> {
  return postJson<SchemaCheckResponse>('/api/v1/schema/check', body, signal);
}

export function inferSchema(
  body: {
    path: string;
    sheet?: string;
    table?: string;
    target_lang: 'json' | 'ddl';
  },
  signal?: AbortSignal,
): Promise<SchemaInferResponse> {
  return postJson<SchemaInferResponse>('/api/v1/schema/infer', body, signal);
}

export function convertFile(
  body: ConvertRequest,
  signal?: AbortSignal,
): Promise<ConvertResponse> {
  return postJson<ConvertResponse>('/api/v1/convert', body, signal);
}

export function previewEdit(
  path: string,
  body: EditPayload,
  signal?: AbortSignal,
): Promise<EditPreviewResponse> {
  return postJson<EditPreviewResponse>(
    `/api/v1/files/${encodePath(path)}/edit/preview`,
    body,
    signal,
  );
}

export function commitEdit(
  path: string,
  body: EditPayload,
): Promise<EditCommitResponse> {
  return postJson<EditCommitResponse>(
    `/api/v1/files/${encodePath(path)}/edit/commit`,
    body,
  );
}

export function formatBytes(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  if (bytes < 1024 * 1024 * 1024) {
    return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
  }
  return `${(bytes / (1024 * 1024 * 1024)).toFixed(2)} GB`;
}

export function formatRelativeTime(
  timestamp: string | number | null | undefined,
  nowMs: number = Date.now(),
): string {
  if (!timestamp) return '—';
  const tsMs =
    typeof timestamp === 'string'
      ? Date.parse(timestamp)
      : timestamp < 1e12
        ? timestamp * 1000
        : timestamp;
  if (!Number.isFinite(tsMs) || tsMs <= 0) return '—';
  const diffSec = Math.max(0, Math.floor((nowMs - tsMs) / 1000));
  if (diffSec < 5) return 'just now';
  if (diffSec < 60) return `${diffSec}s ago`;
  const diffMin = Math.floor(diffSec / 60);
  if (diffMin < 60) return `${diffMin}m ago`;
  const diffHr = Math.floor(diffMin / 60);
  if (diffHr < 24) return `${diffHr}h ago`;
  const diffDay = Math.floor(diffHr / 24);
  return `${diffDay}d ago`;
}

export function escapeJsonPointer(segment: string): string {
  return segment.replace(/~/g, '~0').replace(/\//g, '~1');
}

export function opsToPayload(ops: StagedOp[]) {
  return ops.map(({ op, pointer, value }) => ({ op, pointer, value }));
}

export async function copyText(text: string): Promise<boolean> {
  try {
    if (navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(text);
      return true;
    }
  } catch {
    // Fallback below
  }
  try {
    const ta = document.createElement('textarea');
    ta.value = text;
    ta.setAttribute('readonly', '');
    ta.style.position = 'fixed';
    ta.style.opacity = '0';
    document.body.appendChild(ta);
    ta.select();
    document.execCommand('copy');
    document.body.removeChild(ta);
    return true;
  } catch {
    return false;
  }
}
