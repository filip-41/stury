import { useEffect, useMemo, useState } from 'react';
import {
  Activity,
  ChevronDown,
  ChevronRight,
  FileCode2,
  Link2,
  Lock,
  Radio,
  Search,
  Terminal,
} from 'lucide-react';
import type {
  ActivityEntry,
  FileEntry,
  McpConfigResponse,
  WorkspaceInfo,
} from '../types';
import { getMcpHttpUrl } from '../api';
import { CopyButton } from './ui/CopyButton';
import { RelativeTime } from './ui/RelativeTime';
import { SegmentedControl } from './ui/SegmentedControl';

export type McpSubView = 'gateway' | 'activity';

interface ToolDocMeta {
  title: string;
  mode: 'read' | 'write';
  argsHint: string;
}

const TOOL_DOCS: Record<string, ToolDocMeta> = {
  stury_list_sources: {
    title: 'List Connected Sources',
    mode: 'read',
    argsHint: 'none',
  },
  stury_list_files: {
    title: 'List Exposed Files',
    mode: 'read',
    argsHint: 'source?, format?, search?, limit?',
  },
  stury_inspect: {
    title: 'Inspect File Structure',
    mode: 'read',
    argsHint: 'path',
  },
  stury_query: {
    title: 'Query Data (SQL / jq / XPath / CSS)',
    mode: 'read',
    argsHint: 'expr, lang?, path?, sheet?, table?, range?, where?, limit?',
  },
  stury_check: {
    title: 'Validate Against Schema',
    mode: 'read',
    argsHint: 'path, schema_path?, schema_text?, schema_lang?, sheet?, table?',
  },
  stury_diff: {
    title: 'Diff Files or Schemas',
    mode: 'read',
    argsHint: 'path_a & path_b (mode?), or old_schema & new_schema',
  },
  stury_edit: {
    title: 'Apply Surgical Edit',
    mode: 'write',
    argsHint:
      'path, ops[] | jq_expr, etag?, sheet?, table?, range?, overwrite_formulas?, dry_run?',
  },
};

const ACTIVITY_STATUS_OPTIONS = [
  { id: 'all' as const, label: 'All' },
  { id: 'ok' as const, label: 'Success' },
  { id: 'error' as const, label: 'Errors' },
];

const SETUP_TAB_OPTIONS = [
  { id: 'http' as const, label: 'Streamable HTTP (.mcp.json)' },
  { id: 'stdio' as const, label: 'stdio (stury-hub mcp)' },
];

const TOOL_MODE_OPTIONS = [
  { id: 'all' as const, label: 'All' },
  { id: 'read' as const, label: 'Read' },
  { id: 'write' as const, label: 'Write' },
];

function enrichTool(id: string, description: string) {
  const doc = TOOL_DOCS[id];
  return {
    title:
      doc?.title ??
      id
        .replace(/^stury_/, '')
        .split(/[_-]/g)
        .map((s) => (s ? s[0].toUpperCase() + s.slice(1) : ''))
        .join(' '),
    summary: description || 'MCP tool exposed by stury-hub.',
    mode: doc?.mode ?? (id.includes('edit') ? 'write' : 'read'),
    argsHint: doc?.argsHint ?? 'See MCP tools/list JSON schema',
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

  const mcpHttpUrl = getMcpHttpUrl(mcpConfig, workspace);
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

  const notifyCopied = (label: string, text: string) => {
    onNotify(`Copied ${label}`, text.length > 64 ? undefined : text);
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
        <div className="px-5 md:px-7 py-2.5 border-b border-outline-variant/60 bg-surface-container-low/40 flex flex-wrap items-center justify-between gap-2.5 shrink-0">
          <div className="flex flex-wrap items-center gap-3">
            <span className="inline-flex items-center gap-1.5 text-xs text-on-surface-variant">
              <span
                className={`w-1.5 h-1.5 rounded-full ${
                  sseConnected ? 'bg-success animate-pulse' : 'bg-warning'
                }`}
              />
              <span>{sseConnected ? 'Live' : 'Reconnecting'}</span>
            </span>

            <SegmentedControl
              ariaLabel="Filter activity by status"
              size="xs"
              accent="neutral"
              options={ACTIVITY_STATUS_OPTIONS}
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

          <div className="relative w-full sm:w-60">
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

        {/* Full-width Flat Feed */}
        <div className="flex-1 overflow-y-auto">
          <div className="w-full px-5 md:px-7 py-5 md:py-6 space-y-4">
            <div className="flex items-baseline justify-between gap-3 pb-3 border-b border-outline-variant/60">
              <div>
                <h1 className="font-headline text-headline-md font-semibold text-on-surface">
                  Agent Activity
                </h1>
                <p className="text-xs text-on-surface-variant mt-0.5">
                  Real-time audit trail of MCP tool invocations and workspace
                  operations.
                </p>
              </div>
              <span className="font-mono text-xs text-on-surface-variant tabular-nums shrink-0">
                {filteredActivity.length} / {activity.length} events
              </span>
            </div>

            {filteredActivity.length === 0 ? (
              <div className="py-16 flex flex-col items-center justify-center gap-2 text-center px-4">
                <Activity className="w-5 h-5 text-on-surface-variant/60" />
                <p className="text-sm font-medium text-on-surface">
                  {activity.length === 0
                    ? 'No agent activity yet'
                    : 'No events match your filters'}
                </p>
                <p className="text-xs text-on-surface-variant max-w-md">
                  Connect an MCP client to{' '}
                  <code className="font-mono text-primary">{mcpHttpUrl}</code>{' '}
                  or run{' '}
                  <code className="font-mono text-on-surface">
                    stury-hub mcp
                  </code>{' '}
                  to see live calls stream here.
                </p>
              </div>
            ) : (
              <div className="divide-y divide-outline-variant/50 border-b border-outline-variant/50">
                {filteredActivity.map((item) => {
                  const isErr = item.status !== 'ok';
                  const expanded = expandedActivityId === item.id;
                  const targetExists = Boolean(
                    item.target && filePathSet.has(item.target),
                  );
                  return (
                    <div
                      key={item.id}
                      className="transition-colors hover:bg-surface-container-low/60"
                    >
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
                        className="py-3 px-2 -mx-2 flex flex-wrap items-center justify-between gap-2 cursor-pointer"
                      >
                        <div className="flex items-start gap-2.5 min-w-0 flex-1">
                          <span className="mt-0.5 text-on-surface-variant shrink-0">
                            {expanded ? (
                              <ChevronDown className="w-3.5 h-3.5" />
                            ) : (
                              <ChevronRight className="w-3.5 h-3.5" />
                            )}
                          </span>
                          <div className="min-w-0 flex-1">
                            <div className="flex flex-wrap items-center gap-x-2.5 gap-y-1">
                              <span
                                className={`w-1.5 h-1.5 rounded-full shrink-0 ${
                                  isErr ? 'bg-error' : 'bg-success'
                                }`}
                                title={isErr ? 'Error' : 'Success'}
                              />
                              <span className="font-mono text-xs font-medium text-on-surface">
                                {item.tool}
                              </span>
                              {isErr && (
                                <span className="font-mono text-[11px] text-error">
                                  error
                                </span>
                              )}
                              <span className="font-mono text-[11px] text-on-surface-variant">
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
                                    className="inline-flex items-center gap-1 font-mono text-xs text-primary/90 hover:text-primary hover:underline truncate max-w-[240px] sm:max-w-md"
                                  >
                                    <FileCode2 className="w-3 h-3 shrink-0 opacity-75" />
                                    <span className="truncate">
                                      {item.target}
                                    </span>
                                  </button>
                                ) : (
                                  <span className="font-mono text-xs text-on-surface-variant truncate max-w-[240px] sm:max-w-md">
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

                        <div className="flex items-center gap-4 shrink-0 font-mono text-[11px] text-on-surface-variant tabular-nums pl-6 sm:pl-0">
                          <span>{item.elapsed_ms.toFixed(1)} ms</span>
                          <RelativeTime
                            timestamp={item.timestamp}
                            className="w-16 text-right"
                          />
                        </div>
                      </div>

                      {expanded && (
                        <div className="animate-view-in px-4 pb-3 pt-2 ml-4 border-t border-outline-variant/50 text-xs space-y-2">
                          <div className="grid grid-cols-1 sm:grid-cols-3 gap-2 font-mono text-[11px]">
                            <div>
                              <span className="text-on-surface-variant">
                                Event ID:{' '}
                              </span>
                              <span className="text-on-surface">{item.id}</span>
                            </div>
                            <div>
                              <span className="text-on-surface-variant">
                                Timestamp:{' '}
                              </span>
                              <span className="text-on-surface">
                                {new Date(
                                  item.timestamp < 1e12
                                    ? item.timestamp * 1000
                                    : item.timestamp,
                                ).toLocaleTimeString()}
                              </span>
                            </div>
                            <div>
                              <span className="text-on-surface-variant">
                                Latency:{' '}
                              </span>
                              <span className="text-on-surface">
                                {item.elapsed_ms.toFixed(2)} ms
                              </span>
                            </div>
                          </div>
                          <div className="rounded-sm bg-surface-container-low/70 border border-outline-variant/70 p-2.5 font-mono text-[11.5px] text-on-surface whitespace-pre-wrap break-words">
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

  // ---- Gateway & Tools Subview
  return (
    <div
      key="gateway"
      className="animate-view-in h-full overflow-y-auto bg-surface"
    >
      <div className="w-full px-5 md:px-7 py-5 md:py-6 space-y-7">
        {/* Flat Full-Width Header */}
        <section className="space-y-4">
          <div className="flex flex-wrap items-start justify-between gap-3">
            <div className="space-y-1">
              <div className="flex flex-wrap items-baseline gap-2.5">
                <h1 className="font-headline text-headline-md font-semibold text-on-surface">
                  MCP Gateway
                </h1>
                <span className="font-mono text-xs text-on-surface-variant">
                  Streamable HTTP &amp; stdio
                </span>
                {readOnly && (
                  <span className="inline-flex items-center gap-1 text-xs text-warning/90">
                    <Lock className="w-3 h-3" />
                    <span>Read-only</span>
                  </span>
                )}
              </div>
              <p className="text-xs text-on-surface-variant max-w-2xl">
                Connect Claude Code, Cursor, Codex, or any MCP-compatible agent
                directly to your Knowledge Pool. Exposure rules and formula
                protection apply automatically to every tool call.
              </p>
            </div>

            <div className="flex flex-wrap items-center gap-2">
              <CopyButton
                text={mcpHttpUrl}
                label="Copy MCP URL"
                copiedLabel="Copied MCP URL"
                icon={<Link2 className="w-3.5 h-3.5" />}
                checkClassName=""
                durationMs={1600}
                onCopied={() => notifyCopied('MCP URL', mcpHttpUrl)}
                className="btn-press inline-flex items-center gap-1.5 px-3 py-1.5 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90"
              />

              <button
                type="button"
                disabled={readOnly}
                onClick={() => void onToggleAutoSync()}
                className={`btn-press inline-flex items-center gap-1.5 px-3 py-1.5 rounded-sm border text-xs font-medium disabled:opacity-40 disabled:cursor-not-allowed ${
                  autoSync
                    ? 'bg-surface-container border-primary/40 text-on-surface'
                    : 'bg-surface border-outline-variant text-on-surface-variant hover:text-on-surface'
                }`}
              >
                <Radio className="w-3.5 h-3.5 text-on-surface-variant" />
                <span>{autoSync ? 'Auto-sync On' : 'Auto-sync Off'}</span>
              </button>
            </div>
          </div>

          {/* Flat Hairline 2-Column Endpoint Strip */}
          <div className="grid grid-cols-1 md:grid-cols-2 border-y border-outline-variant/60 divide-y md:divide-y-0 md:divide-x divide-outline-variant/60">
            <div className="py-3.5 md:pr-6 flex items-center justify-between gap-3 min-w-0">
              <div className="min-w-0">
                <div className="text-[11px] font-medium text-on-surface-variant">
                  Streamable HTTP Endpoint (JSON-RPC 2.0)
                </div>
                <code className="font-mono text-xs text-primary truncate block mt-0.5">
                  {mcpHttpUrl}
                </code>
              </div>
              <CopyButton
                text={mcpHttpUrl}
                label="Copy"
                durationMs={1600}
                onCopied={() => notifyCopied('HTTP endpoint', mcpHttpUrl)}
                className="btn-press shrink-0 inline-flex items-center gap-1 px-2 py-1 rounded-xs text-xs text-on-surface-variant hover:text-on-surface hover:bg-surface-container transition-colors"
              />
            </div>

            <div className="py-3.5 md:pl-6 flex items-center justify-between gap-3 min-w-0">
              <div className="min-w-0">
                <div className="text-[11px] font-medium text-on-surface-variant flex items-center gap-1.5">
                  <Terminal className="w-3 h-3" />
                  <span>Local stdio Command</span>
                </div>
                <code className="font-mono text-xs text-on-surface truncate block mt-0.5">
                  {mcpStdioCmd}
                </code>
              </div>
              <CopyButton
                text={mcpStdioCmd}
                label="Copy"
                durationMs={1600}
                onCopied={() => notifyCopied('stdio command', mcpStdioCmd)}
                className="btn-press shrink-0 inline-flex items-center gap-1 px-2 py-1 rounded-xs text-xs text-on-surface-variant hover:text-on-surface hover:bg-surface-container transition-colors"
              />
            </div>
          </div>

          {/* Collapsible Quick Setup Snippets */}
          <div>
            <button
              type="button"
              onClick={() => setSetupOpen((v) => !v)}
              className="inline-flex items-center gap-1.5 text-xs font-medium text-on-surface-variant hover:text-on-surface transition-colors"
            >
              {setupOpen ? (
                <ChevronDown className="w-3.5 h-3.5" />
              ) : (
                <ChevronRight className="w-3.5 h-3.5" />
              )}
              <span>
                Quick Setup Snippets (Claude Desktop, Claude Code, Cursor)
              </span>
            </button>

            {setupOpen && (
              <div className="animate-view-in mt-3 rounded-sm border border-outline-variant/70 bg-surface-container-low/50 overflow-hidden">
                <div className="px-3 py-2 border-b border-outline-variant/60 flex flex-wrap items-center justify-between gap-2">
                  <SegmentedControl
                    ariaLabel="MCP setup transport"
                    size="xs"
                    options={SETUP_TAB_OPTIONS}
                    value={setupTab}
                    onChange={setSetupTab}
                  />
                  <CopyButton
                    text={setupTab === 'http' ? httpSnippet : stdioSnippet}
                    label="Copy JSON"
                    iconClassName="w-3 h-3"
                    durationMs={1600}
                    onCopied={() =>
                      notifyCopied(
                        'MCP config JSON',
                        setupTab === 'http' ? httpSnippet : stdioSnippet,
                      )
                    }
                    className="btn-press inline-flex items-center gap-1 px-2 py-1 rounded-xs text-xs text-on-surface-variant hover:text-on-surface hover:bg-surface-container transition-colors"
                  />
                </div>
                <pre className="p-3 font-mono text-[11.5px] leading-5 text-on-surface overflow-x-auto">
                  {setupTab === 'http' ? httpSnippet : stdioSnippet}
                </pre>
              </div>
            )}
          </div>
        </section>

        {/* Exposed Tools Section */}
        <section className="space-y-2">
          <div className="flex flex-wrap items-center justify-between gap-3 pb-3 border-b border-outline-variant/60">
            <div className="flex items-baseline gap-2.5">
              <h2 className="font-headline text-headline-md font-semibold text-on-surface">
                Exposed MCP Tools
              </h2>
              <span className="font-mono text-xs text-on-surface-variant tabular-nums">
                {enabledCount}/{mcpTools.length} enabled
              </span>
            </div>

            <div className="flex flex-wrap items-center gap-2">
              <SegmentedControl
                ariaLabel="Filter MCP tools by mode"
                size="xs"
                accent="neutral"
                options={TOOL_MODE_OPTIONS}
                value={toolModeFilter}
                onChange={setToolModeFilter}
              />

              <div className="relative w-full sm:w-52">
                <Search className="w-3.5 h-3.5 text-on-surface-variant absolute left-2.5 top-1/2 -translate-y-1/2 pointer-events-none" />
                <input
                  type="text"
                  value={toolSearch}
                  onChange={(e) => setToolSearch(e.target.value)}
                  placeholder="Filter tools..."
                  className="w-full pl-8 pr-2.5 py-1 text-xs bg-surface-container-low/80 border border-outline-variant rounded-sm text-on-surface placeholder:text-on-surface-variant/70 focus:outline-none focus:border-primary"
                />
              </div>
            </div>
          </div>

          {filteredTools.length === 0 ? (
            <div className="py-12 px-4 text-center text-xs text-on-surface-variant space-y-2.5">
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
            <div className="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-x-8">
              {filteredTools.map(({ raw, doc }) => {
                const isWrite = doc.mode === 'write';
                return (
                  <div
                    key={raw.id}
                    className={`py-4 border-b border-outline-variant/50 flex flex-col justify-between gap-2.5 transition-opacity ${
                      raw.enabled ? 'opacity-100' : 'opacity-50'
                    }`}
                  >
                    <div className="space-y-1.5">
                      <div className="flex items-start justify-between gap-3">
                        <div className="min-w-0">
                          <div className="flex items-baseline gap-2">
                            <code className="font-mono text-xs font-semibold text-on-surface">
                              {raw.id}
                            </code>
                            {isWrite && (
                              <span className="font-mono text-[10.5px] text-warning/85">
                                write
                              </span>
                            )}
                          </div>
                          <div className="text-xs text-on-surface-variant mt-0.5">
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
                          className={`relative mt-0.5 inline-flex h-5 w-9 shrink-0 items-center rounded-full border transition-colors disabled:opacity-40 disabled:cursor-not-allowed ${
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

                      <p className="text-xs leading-relaxed text-on-surface-variant/90">
                        {doc.summary}
                      </p>
                    </div>

                    <div className="text-[11px] text-on-surface-variant truncate">
                      <span className="text-outline">Args: </span>
                      <span className="font-mono text-on-surface-variant">
                        {doc.argsHint}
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
