import { useEffect, useMemo, useRef, useState, type CSSProperties } from 'react';
import {
  Activity,
  Check,
  ChevronDown,
  ChevronRight,
  Copy,
  FileCode2,
  Link2,
  Lock,
  Radio,
  Search,
  ShieldAlert,
  ShieldCheck,
  Terminal,
  Wrench,
} from 'lucide-react';
import type {
  ActivityEntry,
  FileEntry,
  McpConfigResponse,
  WorkspaceInfo,
} from '../types';
import { useCopyFeedback } from '../hooks/useCopyFeedback';
import { RelativeTime } from './ui/RelativeTime';
import { SegmentedControl } from './ui/SegmentedControl';

export type McpSubView = 'gateway' | 'activity';

interface ToolDocMeta {
  title: string;
  summary: string;
  mode: 'read' | 'write';
  argsHint: string;
}

const TOOL_DOCS: Record<string, ToolDocMeta> = {
  list_files: {
    title: 'List Workspace Files',
    summary:
      'Returns all indexed, MCP-exposed files across mounted sources with detected format, byte size, row/sheet counts, and access permissions.',
    mode: 'read',
    argsHint: 'Optional source or format filter',
  },
  search_index: {
    title: 'Search Index & Symbols',
    summary:
      'Fast full-text lookup across file paths, Excel/ODS sheet names, table names, column headers, and top-level config keys.',
    mode: 'read',
    argsHint: 'q (search term), limit',
  },
  inspect_file: {
    title: 'Inspect File Structure',
    summary:
      'Reads rich structural metadata without transferring the whole file: root type, tape node count, Parquet/CSV columns, workbook sheets, formulas, and preserved facts.',
    mode: 'read',
    argsHint: 'path',
  },
  read_file: {
    title: 'Read File Contents',
    summary:
      'Retrieves paginated tabular rows (with sheet/table/range scoping and formula metadata) or structured document contents for any supported format.',
    mode: 'read',
    argsHint: 'path, sheet?, table?, offset?, limit?',
  },
  query_files: {
    title: 'Query Across Files',
    summary:
      'Executes DuckDB SQL (including cross-file JOINs across CSV, Parquet, JSON, YAML, Excel), jq filters, JSONPath, XPath, or CSS selectors.',
    mode: 'read',
    argsHint: 'lang (sql|jq|jsonpath|xpath|css), expr, path?',
  },
  query: {
    title: 'Query Data (SQL / jq / XPath / CSS)',
    summary:
      'Runs analytical SQL, jq transforms, JSONPath, XPath, or CSS queries directly against one or more indexed files in the pool.',
    mode: 'read',
    argsHint: 'lang, expr, path?, sheet?, limit?',
  },
  convert_file: {
    title: 'Convert Between Formats',
    summary:
      'Transcodes any workspace file across 29 stury format specs (JSON, YAML, TOML, CSV, TSV, Plain DSV, XML, HTML, XLSX, ODS, Parquet, Arrow, CBOR, MsgPack) while reporting dropped facts.',
    mode: 'read',
    argsHint: 'path, to, indent?, delim?, xml_root?, sheet?',
  },
  validate_schema: {
    title: 'Validate Against Schema',
    summary:
      'Checks any structured file against a JSON Schema, SQL DDL, XSD, or DTD and returns line/column diagnostics with exact JSON Pointer paths.',
    mode: 'read',
    argsHint: 'path, schema_path | schema_text, schema_lang?',
  },
  infer_schema: {
    title: 'Infer Schema',
    summary:
      'Automatically infers a clean JSON Schema or SQL CREATE TABLE DDL from any CSV, JSON, YAML, Parquet, or spreadsheet file.',
    mode: 'read',
    argsHint: 'path, target_lang (json|ddl), sheet?',
  },
  edit_preview: {
    title: 'Preview Surgical Edit',
    summary:
      'Simulates JSON Pointer patches or jq updates without touching disk, returning a format- and comment-preserving unified diff or spreadsheet cell diff.',
    mode: 'read',
    argsHint: 'path, etag, ops[] | jq_expr, sheet?',
  },
  edit_file: {
    title: 'Apply Surgical Edit',
    summary:
      'Atomically writes format-preserving JSON Pointer or jq edits to disk with SHA-256 ETag concurrency checks, exposure-rule enforcement, and formula cell protection.',
    mode: 'write',
    argsHint: 'path, etag, ops[] | jq_expr, overwrite_formulas?',
  },
  edit_commit: {
    title: 'Commit Surgical Edit',
    summary:
      'Commits verified surgical patches or jq updates atomically to disk, preserving YAML/TOML comments, key order, and Excel formulas.',
    mode: 'write',
    argsHint: 'path, etag, ops[] | jq_expr, overwrite_formulas?',
  },
  save_file: {
    title: 'Save / Create File',
    summary:
      'Writes a new file (or overwrites an existing one when confirmed) into the workspace and immediately indexes it into the Knowledge Pool.',
    mode: 'write',
    argsHint: 'path, content, is_base64?, overwrite?',
  },
};

function enrichTool(id: string, fallbackDescription: string): ToolDocMeta {
  const exact = TOOL_DOCS[id];
  if (exact) return exact;
  const lower = id.toLowerCase();
  const isWrite =
    lower.includes('edit') ||
    lower.includes('write') ||
    lower.includes('commit') ||
    lower.includes('save') ||
    lower.includes('delete') ||
    lower.includes('mutate') ||
    lower.includes('apply');
  return {
    title: id
      .split(/[_-]/g)
      .map((s) => (s ? s[0].toUpperCase() + s.slice(1) : ''))
      .join(' '),
    summary: fallbackDescription || 'MCP tool exposed by stury-hub.',
    mode: isWrite && !lower.includes('preview') ? 'write' : 'read',
    argsHint: 'See MCP tools/list JSON schema',
  };
}

interface McpViewProps {
  subView: McpSubView;
  workspace: WorkspaceInfo | null;
  mcpConfig: McpConfigResponse | null;
  activity: ActivityEntry[];
  files: FileEntry[];
  sseConnected: boolean;
  onToggleAutoSync: () => Promise<void> | void;
  onToggleTool: (toolId: string) => Promise<void> | void;
  onOpenFile: (path: string) => void;
  onNotify: (title: string, detail?: string) => void;
}

export function McpView({
  subView,
  workspace,
  mcpConfig,
  activity,
  files,
  sseConnected,
  onToggleAutoSync,
  onToggleTool,
  onOpenFile,
  onNotify,
}: McpViewProps) {
  const { copiedKey, copy } = useCopyFeedback(1600);
  const [setupOpen, setSetupOpen] = useState(false);
  const [setupTab, setSetupTab] = useState<'http' | 'stdio'>('http');
  const [toolSearch, setToolSearch] = useState('');
  const [toolModeFilter, setToolModeFilter] = useState<'all' | 'read' | 'write'>(
    'all',
  );

  // Activity state
  const [activitySearch, setActivitySearch] = useState('');
  const [activityToolFilter, setActivityToolFilter] = useState<string>('all');
  const [activityStatusFilter, setActivityStatusFilter] = useState<
    'all' | 'ok' | 'error'
  >('all');
  const [expandedActivityId, setExpandedActivityId] = useState<string | null>(
    null,
  );

  const readOnly = workspace?.read_only ?? false;
  const autoSync = mcpConfig?.auto_sync ?? workspace?.auto_sync ?? true;
  const mcpTools = mcpConfig?.tools ?? [];
  const enabledCount = mcpTools.filter((t) => t.enabled).length;

  // Only stagger tool cards on initial gateway reveal, never on filter/search updates
  const hasMountedGatewayRef = useRef(false);
  useEffect(() => {
    if (subView === 'gateway') {
      if (mcpTools.length > 0) hasMountedGatewayRef.current = true;
    } else {
      hasMountedGatewayRef.current = false;
    }
  }, [subView, mcpTools.length]);
  const shouldStaggerTools = !hasMountedGatewayRef.current;
  const mcpHttpUrl = `${window.location.origin}${mcpConfig?.endpoint_path ?? workspace?.mcp_endpoint ?? '/mcp'}`;
  const mcpStdioCmd =
    mcpConfig?.stdio_command ??
    `stury-hub mcp ${workspace?.root_path ?? '.'}`;

  const httpSnippet = useMemo(
    () =>
      JSON.stringify(
        {
          mcpServers: {
            'stury-hub': {
              url: mcpHttpUrl,
            },
          },
        },
        null,
        2,
      ),
    [mcpHttpUrl],
  );

  const stdioSnippet = useMemo(
    () =>
      JSON.stringify(
        {
          mcpServers: {
            'stury-hub': {
              command: 'stury-hub',
              args: ['mcp', workspace?.root_path ?? '.'],
            },
          },
        },
        null,
        2,
      ),
    [workspace?.root_path],
  );

  const handleCopy = async (key: string, text: string, label: string) => {
    const ok = await copy(text, key);
    if (ok) {
      onNotify(`Copied ${label}`, text.length > 64 ? undefined : text);
    }
  };

  const filteredTools = useMemo(() => {
    const q = toolSearch.trim().toLowerCase();
    return mcpTools
      .map((t) => ({ raw: t, doc: enrichTool(t.id, t.description) }))
      .filter(({ raw, doc }) => {
        if (toolModeFilter !== 'all' && doc.mode !== toolModeFilter) return false;
        if (!q) return true;
        return (
          raw.id.toLowerCase().includes(q) ||
          doc.title.toLowerCase().includes(q) ||
          doc.summary.toLowerCase().includes(q)
        );
      });
  }, [mcpTools, toolSearch, toolModeFilter]);

  const activityTools = useMemo(() => {
    const set = new Set<string>();
    for (const a of activity) set.add(a.tool);
    return Array.from(set).sort();
  }, [activity]);

  // Reset stale activityToolFilter if the tool ages out of the ring buffer
  useEffect(() => {
    if (
      activityToolFilter !== 'all' &&
      !activityTools.includes(activityToolFilter)
    ) {
      setActivityToolFilter('all');
    }
  }, [activityToolFilter, activityTools]);

  const filteredActivity = useMemo(() => {
    const q = activitySearch.trim().toLowerCase();
    return activity.filter((a) => {
      if (activityToolFilter !== 'all' && a.tool !== activityToolFilter) {
        return false;
      }
      if (activityStatusFilter === 'ok' && a.status !== 'ok') return false;
      if (activityStatusFilter === 'error' && a.status === 'ok') return false;
      if (!q) return true;
      return (
        a.tool.toLowerCase().includes(q) ||
        a.actor.toLowerCase().includes(q) ||
        (a.target?.toLowerCase().includes(q) ?? false) ||
        a.summary.toLowerCase().includes(q)
      );
    });
  }, [activity, activityToolFilter, activityStatusFilter, activitySearch]);

  const filePathSet = useMemo(() => new Set(files.map((f) => f.path)), [files]);

  if (subView === 'activity') {
    return (
      <div
        key="activity"
        className="animate-view-in h-full flex flex-col bg-surface overflow-hidden"
      >
        {/* Filter Sub-bar */}
        <div className="px-4 md:px-6 py-2.5 border-b border-outline-variant bg-surface-container-low/50 flex flex-wrap items-center justify-between gap-2.5 shrink-0">
          <div className="flex flex-wrap items-center gap-2">
            <div className="inline-flex items-center gap-1.5 px-2 py-1 rounded-sm bg-surface-container border border-outline-variant text-[11px] font-mono">
              <span
                className={`w-1.5 h-1.5 rounded-full ${
                  sseConnected ? 'bg-success animate-pulse' : 'bg-warning'
                }`}
              />
              <span className="text-on-surface">
                {sseConnected ? 'Live SSE' : 'Reconnecting'}
              </span>
            </div>

            <SegmentedControl
              ariaLabel="Filter activity by status"
              size="xs"
              accent="neutral"
              options={[
                { id: 'all', label: 'All' },
                { id: 'ok', label: 'Success' },
                { id: 'error', label: 'Errors' },
              ]}
              value={activityStatusFilter}
              onChange={setActivityStatusFilter}
            />

            <select
              aria-label="Filter by tool"
              value={activityToolFilter}
              onChange={(e) => setActivityToolFilter(e.target.value)}
              className="px-2 py-1 rounded-sm bg-surface border border-outline-variant text-xs font-mono text-on-surface focus:outline-none focus:border-primary"
            >
              <option value="all">All tools ({activityTools.length})</option>
              {activityTools.map((t) => (
                <option key={t} value={t}>
                  {t}
                </option>
              ))}
            </select>
          </div>

          <div className="relative w-full sm:w-56">
            <Search className="w-3.5 h-3.5 text-on-surface-variant absolute left-2.5 top-1/2 -translate-y-1/2 pointer-events-none" />
            <input
              type="text"
              value={activitySearch}
              onChange={(e) => setActivitySearch(e.target.value)}
              placeholder="Filter activity..."
              className="w-full pl-8 pr-2.5 py-1 text-xs bg-surface border border-outline-variant rounded-sm text-on-surface placeholder:text-on-surface-variant/70 focus:outline-none focus:border-primary"
            />
          </div>
        </div>

        {/* Feed */}
        <div className="flex-1 overflow-y-auto">
          <div className="max-w-5xl px-4 md:px-8 py-5 space-y-4">
            <div className="flex items-baseline justify-between gap-3 pb-2 border-b border-outline-variant">
              <div>
                <h1 className="font-headline text-headline-md font-semibold text-on-surface">
                  Agent Activity
                </h1>
                <p className="text-xs text-on-surface-variant mt-0.5">
                  Real-time audit trail of MCP tool invocations and workspace operations.
                </p>
              </div>
              <span className="font-mono text-xs text-on-surface-variant tabular-nums shrink-0">
                {filteredActivity.length} / {activity.length} events
              </span>
            </div>

            {filteredActivity.length === 0 ? (
              <div className="py-14 rounded-md border border-dashed border-outline-variant bg-surface-container-low/40 flex flex-col items-center justify-center gap-2 text-center px-4">
                <Activity className="w-5 h-5 text-on-surface-variant/70" />
                <p className="text-sm font-medium text-on-surface">
                  {activity.length === 0
                    ? 'No agent activity yet'
                    : 'No events match your filters'}
                </p>
                <p className="text-xs text-on-surface-variant max-w-md">
                  Connect an MCP client to{' '}
                  <code className="font-mono text-primary">{mcpHttpUrl}</code> or
                  run <code className="font-mono text-on-surface">stury-hub mcp</code>{' '}
                  to see live calls stream here.
                </p>
              </div>
            ) : (
              <div className="rounded-md border border-outline-variant bg-surface-container-low/50 divide-y divide-outline-variant/60 overflow-hidden">
                {filteredActivity.map((item) => {
                  const isErr = item.status !== 'ok';
                  const expanded = expandedActivityId === item.id;
                  const targetExists = Boolean(
                    item.target && filePathSet.has(item.target),
                  );
                  return (
                    <div key={item.id} className="transition-colors hover:bg-surface-container-low">
                      <div
                        role="button"
                        tabIndex={0}
                        onClick={() =>
                          setExpandedActivityId(expanded ? null : item.id)
                        }
                        onKeyDown={(e) => {
                          if (e.key === 'Enter' || e.key === ' ') {
                            e.preventDefault();
                            setExpandedActivityId(expanded ? null : item.id);
                          }
                        }}
                        className="px-3.5 py-2.5 flex flex-wrap items-center justify-between gap-2 cursor-pointer"
                      >
                        <div className="flex items-start gap-2.5 min-w-0 flex-1">
                          <span className="mt-1 text-on-surface-variant shrink-0">
                            {expanded ? (
                              <ChevronDown className="w-3.5 h-3.5" />
                            ) : (
                              <ChevronRight className="w-3.5 h-3.5" />
                            )}
                          </span>
                          <div className="min-w-0 flex-1">
                            <div className="flex flex-wrap items-center gap-2">
                              <span
                                className={`inline-flex items-center gap-1 px-1.5 py-0.5 rounded-xs font-mono text-[10px] border ${
                                  isErr
                                    ? 'bg-error-container text-on-error-container border-error/35'
                                    : 'bg-success-container text-on-success-container border-success/35'
                                }`}
                              >
                                <span
                                  className={`w-1.5 h-1.5 rounded-full ${
                                    isErr ? 'bg-error' : 'bg-success'
                                  }`}
                                />
                                {isErr ? 'error' : 'ok'}
                              </span>
                              <span className="font-mono text-xs font-semibold text-primary">
                                {item.tool}
                              </span>
                              <span className="font-mono text-[11px] px-1.5 py-0.5 rounded-xs bg-surface-container text-secondary">
                                {item.actor}
                              </span>
                              {item.target &&
                                (targetExists ? (
                                    <button
                                      type="button"
                                      onClick={(e) => {
                                        e.stopPropagation();
                                        onOpenFile(item.target!);
                                      }}
                                      className="inline-flex items-center gap-1 font-mono text-xs text-on-surface hover:text-primary hover:underline truncate max-w-[200px] sm:max-w-xs"
                                    >
                                      <FileCode2 className="w-3 h-3 shrink-0 text-on-surface-variant" />
                                      <span className="truncate">{item.target}</span>
                                    </button>
                                  ) : (
                                    <span className="font-mono text-xs text-on-surface-variant truncate max-w-[200px] sm:max-w-xs">
                                      {item.target}
                                    </span>
                                  ))}
                            </div>
                            <p
                              className={`text-xs mt-1 truncate ${
                                isErr ? 'text-error' : 'text-on-surface-variant'
                              }`}
                            >
                              {item.summary}
                            </p>
                          </div>
                        </div>

                        <div className="flex items-center gap-3 shrink-0 font-mono text-[11px] text-on-surface-variant tabular-nums pl-6 sm:pl-0">
                          <span className="px-1.5 py-0.5 rounded-xs bg-surface border border-outline-variant/80">
                            {item.elapsed_ms.toFixed(1)} ms
                          </span>
                          <RelativeTime
                            timestamp={item.timestamp}
                            className="w-16 text-right"
                          />
                        </div>
                      </div>

                      {expanded && (
                        <div className="animate-view-in px-4 pb-3 pt-1 ml-6 border-t border-outline-variant/50 bg-surface/60 text-xs space-y-2">
                          <div className="grid grid-cols-1 sm:grid-cols-3 gap-2 font-mono text-[11px]">
                            <div>
                              <span className="text-on-surface-variant">Event ID: </span>
                              <span className="text-on-surface">{item.id}</span>
                            </div>
                            <div>
                              <span className="text-on-surface-variant">Timestamp: </span>
                              <span className="text-on-surface">
                                {new Date(
                                  item.timestamp < 1e12
                                    ? item.timestamp * 1000
                                    : item.timestamp,
                                ).toLocaleTimeString()}
                              </span>
                            </div>
                            <div>
                              <span className="text-on-surface-variant">Latency: </span>
                              <span className="text-primary">
                                {item.elapsed_ms.toFixed(2)} ms
                              </span>
                            </div>
                          </div>
                          <div className="rounded-sm bg-surface-container-low border border-outline-variant p-2.5 font-mono text-[11.5px] text-on-surface whitespace-pre-wrap break-words">
                            {item.summary}
                          </div>
                        </div>
                      )}
                    </div>
                  );
                })}
              </div>
            )}
          </div>
        </div>
      </div>
    );
  }

  // ---- Gateway & Tools Subview (Item 7)
  return (
    <div
      key="gateway"
      className="animate-view-in h-full overflow-y-auto bg-surface"
    >
      <div className="max-w-5xl px-4 md:px-8 py-6 space-y-6">
        {/* Hero MCP Endpoint Banner */}
        <section className="rounded-md border border-outline-variant bg-surface-container-low p-4 md:p-5 space-y-4">
          <div className="flex flex-wrap items-start justify-between gap-3">
            <div className="space-y-1">
              <div className="flex flex-wrap items-center gap-2">
                <h1 className="font-headline text-headline-md font-semibold text-on-surface">
                  MCP Gateway
                </h1>
                <span className="inline-flex items-center gap-1.5 px-2 py-0.5 rounded-full bg-success-container text-on-success-container border border-success/35 font-mono text-[11px]">
                  <span className="w-1.5 h-1.5 rounded-full bg-success" />
                  Streamable HTTP + stdio
                </span>
                {readOnly && (
                  <span className="inline-flex items-center gap-1 px-2 py-0.5 rounded-full bg-warning-container text-on-warning-container border border-warning/35 font-mono text-[11px]">
                    <Lock className="w-3 h-3" />
                    Read-Only Workspace
                  </span>
                )}
              </div>
              <p className="text-xs text-on-surface-variant max-w-2xl">
                Connect Claude Code, Cursor, Codex, or any MCP-compatible agent directly to your Knowledge Pool. Exposure rules and formula protection apply automatically to every tool call.
              </p>
            </div>

            <div className="flex flex-wrap items-center gap-2">
              <button
                type="button"
                onClick={() =>
                  void handleCopy('hero-url', mcpHttpUrl, 'MCP URL')
                }
                className="btn-press inline-flex items-center gap-1.5 px-3.5 py-2 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90 shadow-sm"
              >
                {copiedKey === 'hero-url' ? (
                  <Check className="animate-check-pop w-3.5 h-3.5" />
                ) : (
                  <Link2 className="w-3.5 h-3.5" />
                )}
                <span>
                  {copiedKey === 'hero-url' ? 'Copied MCP URL' : 'Copy MCP URL'}
                </span>
              </button>

              <button
                type="button"
                disabled={readOnly}
                onClick={() => void onToggleAutoSync()}
                className={`btn-press inline-flex items-center gap-1.5 px-3 py-2 rounded-sm border text-xs font-medium disabled:opacity-40 disabled:cursor-not-allowed ${
                  autoSync
                    ? 'bg-primary-container/60 border-primary/40 text-on-primary-container'
                    : 'bg-surface-container border-outline-variant text-on-surface-variant hover:text-on-surface'
                }`}
              >
                <Radio className="w-3.5 h-3.5" />
                <span>{autoSync ? 'Auto-sync On' : 'Auto-sync Off'}</span>
              </button>
            </div>
          </div>

          {/* Endpoint URL + stdio preview strip */}
          <div className="grid grid-cols-1 md:grid-cols-2 gap-2.5">
            <div className="rounded-sm bg-surface border border-outline-variant px-3 py-2 flex items-center justify-between gap-2 min-w-0">
              <div className="min-w-0">
                <div className="text-[10.5px] font-medium text-on-surface-variant">
                  Streamable HTTP Endpoint (JSON-RPC 2.0)
                </div>
                <code className="font-mono text-xs text-primary truncate block mt-0.5">
                  {mcpHttpUrl}
                </code>
              </div>
              <button
                type="button"
                onClick={() => void handleCopy('http', mcpHttpUrl, 'HTTP endpoint')}
                className="btn-press shrink-0 inline-flex items-center gap-1 px-2 py-1 rounded-xs bg-surface-container border border-outline-variant text-xs text-on-surface-variant hover:text-primary"
              >
                {copiedKey === 'http' ? (
                  <Check className="animate-check-pop w-3.5 h-3.5 text-success" />
                ) : (
                  <Copy className="w-3.5 h-3.5" />
                )}
                <span>{copiedKey === 'http' ? 'Copied' : 'Copy'}</span>
              </button>
            </div>

            <div className="rounded-sm bg-surface border border-outline-variant px-3 py-2 flex items-center justify-between gap-2 min-w-0">
              <div className="min-w-0">
                <div className="text-[10.5px] font-medium text-on-surface-variant flex items-center gap-1">
                  <Terminal className="w-3 h-3" />
                  <span>Local stdio Command</span>
                </div>
                <code className="font-mono text-xs text-on-surface truncate block mt-0.5">
                  {mcpStdioCmd}
                </code>
              </div>
              <button
                type="button"
                onClick={() => void handleCopy('stdio', mcpStdioCmd, 'stdio command')}
                className="btn-press shrink-0 inline-flex items-center gap-1 px-2 py-1 rounded-xs bg-surface-container border border-outline-variant text-xs text-on-surface-variant hover:text-primary"
              >
                {copiedKey === 'stdio' ? (
                  <Check className="animate-check-pop w-3.5 h-3.5 text-success" />
                ) : (
                  <Copy className="w-3.5 h-3.5" />
                )}
                <span>{copiedKey === 'stdio' ? 'Copied' : 'Copy'}</span>
              </button>
            </div>
          </div>

          {/* Collapsible Quick Setup Snippets */}
          <div className="border-t border-outline-variant/80 pt-3">
            <button
              type="button"
              onClick={() => setSetupOpen((v) => !v)}
              className="inline-flex items-center gap-1.5 text-xs font-medium text-on-surface-variant hover:text-primary transition-colors"
            >
              {setupOpen ? (
                <ChevronDown className="w-3.5 h-3.5" />
              ) : (
                <ChevronRight className="w-3.5 h-3.5" />
              )}
              <span>Quick Setup Snippets (Claude Desktop, Claude Code, Cursor)</span>
            </button>

            {setupOpen && (
              <div className="animate-view-in mt-3 rounded-sm border border-outline-variant bg-surface overflow-hidden">
                <div className="px-3 py-2 border-b border-outline-variant bg-surface-container-low/70 flex flex-wrap items-center justify-between gap-2">
                  <SegmentedControl
                    ariaLabel="MCP setup transport"
                    size="xs"
                    options={[
                      { id: 'http', label: 'Streamable HTTP (.mcp.json)' },
                      { id: 'stdio', label: 'stdio (stury-hub mcp)' },
                    ]}
                    value={setupTab}
                    onChange={setSetupTab}
                  />
                  <button
                    type="button"
                    onClick={() =>
                      void handleCopy(
                        'snippet',
                        setupTab === 'http' ? httpSnippet : stdioSnippet,
                        'MCP config JSON',
                      )
                    }
                    className="btn-press inline-flex items-center gap-1 px-2.5 py-1 rounded-xs bg-surface-container border border-outline-variant text-xs text-on-surface hover:text-primary"
                  >
                    {copiedKey === 'snippet' ? (
                      <Check className="animate-check-pop w-3 h-3 text-success" />
                    ) : (
                      <Copy className="w-3 h-3" />
                    )}
                    <span>{copiedKey === 'snippet' ? 'Copied' : 'Copy JSON'}</span>
                  </button>
                </div>
                <pre className="p-3 font-mono text-[11.5px] leading-5 text-on-surface overflow-x-auto">
                  {setupTab === 'http' ? httpSnippet : stdioSnippet}
                </pre>
              </div>
            )}
          </div>
        </section>

        {/* Exposed Tools Section */}
        <section className="space-y-3.5">
          <div className="flex flex-wrap items-center justify-between gap-3 pb-2 border-b border-outline-variant">
            <div className="flex items-center gap-2">
              <Wrench className="w-4 h-4 text-secondary" />
              <h2 className="font-headline text-headline-md font-semibold text-on-surface">
                Exposed MCP Tools
              </h2>
              <span className="font-mono text-xs px-2 py-0.5 rounded-full bg-surface-container border border-outline-variant text-primary tabular-nums">
                {enabledCount} / {mcpTools.length} enabled
              </span>
            </div>

            <div className="flex flex-wrap items-center gap-2">
              <SegmentedControl
                ariaLabel="Filter MCP tools by mode"
                size="xs"
                accent="neutral"
                options={[
                  { id: 'all', label: 'All' },
                  { id: 'read', label: 'Read-Only' },
                  { id: 'write', label: 'Write / Mutating' },
                ]}
                value={toolModeFilter}
                onChange={setToolModeFilter}
              />

              <div className="relative w-full sm:w-48">
                <Search className="w-3.5 h-3.5 text-on-surface-variant absolute left-2.5 top-1/2 -translate-y-1/2 pointer-events-none" />
                <input
                  type="text"
                  value={toolSearch}
                  onChange={(e) => setToolSearch(e.target.value)}
                  placeholder="Filter tools..."
                  className="w-full pl-8 pr-2.5 py-1 text-xs bg-surface-container-low border border-outline-variant rounded-sm text-on-surface placeholder:text-on-surface-variant/70 focus:outline-none focus:border-primary"
                />
              </div>
            </div>
          </div>

          {filteredTools.length === 0 ? (
            <div className="py-12 px-4 rounded-md border border-dashed border-outline-variant bg-surface-container-low/40 text-center text-xs text-on-surface-variant space-y-2.5">
              <div>
                {mcpTools.length === 0
                  ? 'No MCP tools available.'
                  : 'No MCP tools match your current filter.'}
              </div>
              {mcpTools.length > 0 &&
                (toolModeFilter !== 'all' || toolSearch.trim() !== '') && (
                  <button
                    type="button"
                    onClick={() => {
                      setToolModeFilter('all');
                      setToolSearch('');
                    }}
                    className="btn-press inline-flex items-center px-3 py-1 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-primary hover:bg-surface-container-high"
                  >
                    Reset filters
                  </button>
                )}
            </div>
          ) : (
            <div className="grid grid-cols-1 md:grid-cols-2 gap-3">
              {filteredTools.map(({ raw, doc }, idx) => {
                const isWrite = doc.mode === 'write';
                return (
                  <div
                    key={raw.id}
                    style={
                      shouldStaggerTools
                        ? ({ '--stagger-idx': Math.min(idx, 7) } as CSSProperties)
                        : undefined
                    }
                    className={`${
                      shouldStaggerTools ? 'animate-stagger-in ' : ''
                    }rounded-md border p-4 flex flex-col justify-between gap-3 transition-all ${
                      raw.enabled
                        ? 'bg-surface-container-low border-outline-variant hover:border-outline'
                        : 'bg-surface-container-low/40 border-outline-variant/60 opacity-75'
                    }`}
                  >
                  <div className="space-y-2">
                    <div className="flex items-start justify-between gap-2">
                      <div className="min-w-0">
                        <div className="flex flex-wrap items-center gap-2">
                          <code className="font-mono text-xs font-semibold text-primary">
                            {raw.id}
                          </code>
                          <span
                            className={`inline-flex items-center gap-1 px-1.5 py-0.5 rounded-xs text-[10px] font-medium border ${
                              isWrite
                                ? 'bg-warning-container/80 text-on-warning-container border-warning/35'
                                : 'bg-secondary-container/70 text-on-secondary-container border-secondary/30'
                            }`}
                          >
                            {isWrite ? (
                              <ShieldAlert className="w-2.5 h-2.5" />
                            ) : (
                              <ShieldCheck className="w-2.5 h-2.5" />
                            )}
                            {isWrite ? 'Write / Mutating' : 'Read-Only'}
                          </span>
                        </div>
                        <div className="text-xs font-semibold text-on-surface mt-1">
                          {doc.title}
                        </div>
                      </div>

                      {/* Switch Toggle */}
                      <button
                        type="button"
                        role="switch"
                        aria-checked={raw.enabled}
                        aria-label={`Toggle ${raw.id}`}
                        disabled={readOnly}
                        onClick={() => void onToggleTool(raw.id)}
                        className={`relative inline-flex h-5 w-9 shrink-0 items-center rounded-full border transition-colors disabled:opacity-40 disabled:cursor-not-allowed ${
                          raw.enabled
                            ? 'bg-primary/25 border-primary/60'
                            : 'bg-surface border-outline-variant'
                        }`}
                      >
                        <span
                          className={`inline-block h-3.5 w-3.5 rounded-full transition-transform ${
                            raw.enabled
                              ? 'translate-x-4 bg-primary'
                              : 'translate-x-0.5 bg-outline'
                          }`}
                        />
                      </button>
                    </div>

                    <p className="text-xs leading-relaxed text-on-surface-variant">
                      {doc.summary}
                    </p>
                  </div>

                  <div className="pt-2 border-t border-outline-variant/60 flex items-center justify-between gap-2 text-[11px]">
                    <span className="text-on-surface-variant truncate">
                      <span className="text-outline">Args: </span>
                      <span className="font-mono text-on-surface/90">
                        {doc.argsHint}
                      </span>
                    </span>
                    <span
                      className={`font-mono text-[10.5px] shrink-0 ${
                        raw.enabled ? 'text-success' : 'text-on-surface-variant'
                      }`}
                    >
                      {raw.enabled ? 'Active' : 'Disabled'}
                    </span>
                  </div>
                  </div>
                );
              })}
            </div>
          )}
        </section>
      </div>
    </div>
  );
}
