import { useMemo } from 'react';
import {
  Activity,
  ArrowRight,
  ArrowUpRight,
  Check,
  Copy,
  FolderInput,
  FolderPlus,
  Radio,
  RefreshCw,
} from 'lucide-react';
import type { ExposureRule, FileEntry, SourceInfo } from '../../types';
import { formatBytes } from '../../api';
import { compileGlob, formatDotColor } from '../../formats';
import { useCopyFeedback } from '../../hooks/useCopyFeedback';
import { useActivity } from '../../state/ActivityContext';
import { useHub } from '../../state/HubContext';
import { RelativeTime } from '../ui/RelativeTime';
import {
  ruleSourceKey,
  type FormatDistributionItem,
  type PoolViewId,
} from './poolUtils';

/** Isolated leaf so high-frequency SSE activity only re-renders this section. */
function RecentActivitySection({
  onJumpMcp,
}: {
  onJumpMcp: (sub: 'gateway' | 'activity') => void;
}) {
  const { activity } = useActivity();
  const recentActivity = activity.slice(0, 6);

  return (
    <section className="lg:col-span-5 flex flex-col">
      <div className="flex items-center justify-between gap-2 pb-2.5 border-b border-outline-variant/60">
        <h2 className="text-xs font-semibold text-on-surface">
          Recent Agent Activity
        </h2>
        <button
          type="button"
          onClick={() => onJumpMcp('activity')}
          className="text-[11px] font-medium text-on-surface-variant hover:text-primary transition-colors"
        >
          View all →
        </button>
      </div>

      {recentActivity.length === 0 ? (
        <div className="py-10 text-center text-xs text-on-surface-variant flex flex-col items-center justify-center gap-1.5">
          <Activity className="w-4 h-4 opacity-50" />
          <span>No recent tool invocations</span>
        </div>
      ) : (
        <div className="divide-y divide-outline-variant/50">
          {recentActivity.map((item) => {
            const isErr = item.status !== 'ok';
            return (
              <div
                key={item.id}
                className="py-2.5 flex items-center justify-between gap-2 text-xs"
              >
                <div className="min-w-0 flex-1">
                  <div className="flex items-center gap-2">
                    <span
                      className={`w-1.5 h-1.5 rounded-full shrink-0 ${
                        isErr ? 'bg-error' : 'bg-success'
                      }`}
                    />
                    <span className="font-mono text-[11.5px] text-on-surface font-medium truncate">
                      {item.tool}
                    </span>
                    {item.target && (
                      <span className="font-mono text-[11px] text-on-surface-variant truncate">
                        {item.target}
                      </span>
                    )}
                  </div>
                  <div className="text-[11px] text-on-surface-variant truncate mt-0.5 pl-3.5">
                    {item.summary}
                  </div>
                </div>
                <RelativeTime
                  timestamp={item.timestamp}
                  className="font-mono text-[10.5px] text-on-surface-variant tabular-nums shrink-0"
                />
              </div>
            );
          })}
        </div>
      )}
    </section>
  );
}

function DashboardLoadingSkeleton() {
  return (
    <div className="h-full overflow-y-auto bg-surface">
      <div className="w-full px-5 md:px-7 py-5 md:py-6 space-y-7">
        <div className="flex items-end justify-between gap-3">
          <div className="space-y-2">
            <div className="h-6 w-36 rounded-xs animate-shimmer" />
            <div className="h-3.5 w-72 max-w-[70vw] rounded-xs animate-shimmer" />
          </div>
          <div className="flex items-center gap-2">
            <div className="h-8 w-24 rounded-sm animate-shimmer" />
            <div className="h-8 w-28 rounded-sm animate-shimmer" />
          </div>
        </div>

        <div className="grid grid-cols-2 lg:grid-cols-5 border-y border-outline-variant/60 divide-y lg:divide-y-0 lg:divide-x divide-outline-variant/60">
          {[0, 1, 2, 3, 4].map((i) => (
            <div
              key={i}
              className={`py-4 px-4 space-y-3 ${
                i === 4 ? 'col-span-2 lg:col-span-1' : ''
              }`}
            >
              <div className="h-3 w-20 rounded-xs animate-shimmer" />
              <div className="h-7 w-16 rounded-xs animate-shimmer" />
              <div className="h-3 w-24 rounded-xs animate-shimmer" />
            </div>
          ))}
        </div>

        <div className="space-y-3">
          <div className="h-3.5 w-36 rounded-xs animate-shimmer" />
          <div className="h-2 w-full rounded-full animate-shimmer" />
          <div className="flex gap-3">
            <div className="h-4 w-16 rounded-xs animate-shimmer" />
            <div className="h-4 w-16 rounded-xs animate-shimmer" />
            <div className="h-4 w-16 rounded-xs animate-shimmer" />
          </div>
        </div>

        <div className="grid grid-cols-1 lg:grid-cols-12 gap-8">
          <div className="lg:col-span-7 space-y-3">
            <div className="h-3.5 w-32 rounded-xs animate-shimmer" />
            <div className="h-12 rounded-xs animate-shimmer" />
            <div className="h-12 rounded-xs animate-shimmer" />
          </div>
          <div className="lg:col-span-5 space-y-3">
            <div className="h-3.5 w-36 rounded-xs animate-shimmer" />
            <div className="h-10 rounded-xs animate-shimmer" />
            <div className="h-10 rounded-xs animate-shimmer" />
          </div>
        </div>
      </div>
    </div>
  );
}

interface PoolDashboardProps {
  initialLoading?: boolean;
  files: FileEntry[];
  schemaFiles: FileEntry[];
  sources: SourceInfo[];
  rules: ExposureRule[];
  formatDistribution: FormatDistributionItem[];
  sizeBySource: Map<string, number>;
  enabledMcpTools: number;
  totalMcpTools: number;
  readOnly: boolean;
  autoSync: boolean;
  sseConnected: boolean;
  syncingAll: boolean;
  onTriggerSyncAll: () => void;
  onOpenConnectModal: () => void;
  onNavigatePool: (view: PoolViewId, sourceId?: string | null) => void;
  onSelectFormatFilter: (fmt: string) => void;
  onJumpMcp: (sub: 'gateway' | 'activity') => void;
}

export function PoolDashboard({
  initialLoading = false,
  files,
  schemaFiles,
  sources,
  rules,
  formatDistribution,
  sizeBySource,
  enabledMcpTools,
  totalMcpTools,
  readOnly,
  autoSync,
  sseConnected,
  syncingAll,
  onTriggerSyncAll,
  onOpenConnectModal,
  onNavigatePool,
  onSelectFormatFilter,
  onJumpMcp,
}: PoolDashboardProps) {
  const { workspace, mcpConfig } = useHub();
  const { isCopied: isPathCopied, copy: copyPath } = useCopyFeedback(1600);
  const { copied: copiedMcp, copy: copyMcp } = useCopyFeedback(1600);

  const wsName = workspace?.name ?? 'workspace';
  const primaryPath =
    workspace?.root_path ||
    sources.find((s) => s.is_primary)?.path ||
    sources[0]?.path ||
    '';
  const mcpUrl = `${window.location.origin}${mcpConfig?.endpoint_path ?? workspace?.mcp_endpoint ?? '/mcp'}`;

  const totalSize = useMemo(
    () => files.reduce((acc, f) => acc + (f.size || 0), 0),
    [files],
  );

  const activeSourcesCount = useMemo(
    () => sources.filter((s) => !s.paused).length,
    [sources],
  );
  const pausedSourcesCount = sources.length - activeSourcesCount;

  const exposedFilesCount = useMemo(
    () => files.filter((f) => f.access !== 'excluded').length,
    [files],
  );

  const schemaCoveredCount = useMemo(() => {
    const schemaRules = rules
      .filter((r) => Boolean(r.schema))
      .map((r) => ({ sk: ruleSourceKey(r), match: compileGlob(r.pattern) }));
    if (schemaRules.length === 0) return schemaFiles.length;
    let covered = 0;
    for (const f of files) {
      for (const r of schemaRules) {
        if ((r.sk === '*' || r.sk === f.source_id) && r.match(f.path)) {
          covered += 1;
          break;
        }
      }
    }
    return covered;
  }, [files, rules, schemaFiles.length]);

  const ruleCountBySource = useMemo(() => {
    const counts = new Map<string, number>();
    for (const r of rules) {
      const sk = ruleSourceKey(r);
      counts.set(sk, (counts.get(sk) ?? 0) + 1);
    }
    return counts;
  }, [rules]);

  if (initialLoading) {
    return <DashboardLoadingSkeleton />;
  }

  if (files.length === 0) {
    const watchStatusText = !autoSync
      ? 'Manual sync'
      : sseConnected
        ? 'Watching'
        : 'Reconnecting';

    return (
      <div
        key="empty"
        className="animate-content-fade h-full overflow-y-auto bg-surface"
      >
        <div className="w-full max-w-4xl px-5 md:px-7 py-8 md:py-12 space-y-7">
          {/* Focal Workspace Header */}
          <div className="space-y-4">
            <div className="space-y-1.5">
              <h1 className="font-headline text-2xl font-semibold text-on-surface tracking-tight">
                {wsName} has no indexed files yet
              </h1>
              <p className="text-xs text-on-surface-variant max-w-xl leading-relaxed">
                Mount a local folder, drop structured files directly into your
                workspace directory, or connect an AI agent via MCP.
              </p>
            </div>

            {primaryPath && (
              <div className="py-3 border-y border-outline-variant/60 flex flex-wrap items-center justify-between gap-3">
                <div className="min-w-0 flex-1 flex flex-wrap items-center gap-x-3 gap-y-1">
                  <code
                    title={primaryPath}
                    className="font-mono text-xs text-on-surface truncate max-w-full"
                  >
                    {primaryPath}
                  </code>
                  <span className="inline-flex items-center gap-1.5 text-[11px] text-on-surface-variant shrink-0">
                    <span
                      className={`w-1.5 h-1.5 rounded-full ${
                        sseConnected && autoSync ? 'bg-success' : 'bg-warning'
                      }`}
                    />
                    <span>{watchStatusText}</span>
                  </span>
                </div>

                <div className="flex items-center gap-1.5 shrink-0">
                  <button
                    type="button"
                    onClick={() => void copyPath(primaryPath, 'bar')}
                    className="btn-press inline-flex items-center gap-1.5 px-2.5 py-1 rounded-sm text-xs text-on-surface-variant hover:text-on-surface hover:bg-surface-container transition-colors"
                  >
                    {isPathCopied('bar') ? (
                      <>
                        <Check className="animate-check-pop w-3.5 h-3.5 text-primary" />
                        <span className="text-on-surface">Copied</span>
                      </>
                    ) : (
                      <>
                        <Copy className="w-3.5 h-3.5" />
                        <span>Copy Path</span>
                      </>
                    )}
                  </button>
                  <button
                    type="button"
                    disabled={syncingAll}
                    onClick={onTriggerSyncAll}
                    className="btn-press inline-flex items-center gap-1.5 px-2.5 py-1 rounded-sm text-xs text-on-surface-variant hover:text-on-surface hover:bg-surface-container transition-colors disabled:opacity-50"
                  >
                    <RefreshCw
                      className={`w-3.5 h-3.5 ${
                        syncingAll ? 'animate-spin-smooth text-primary' : ''
                      }`}
                    />
                    <span>{syncingAll ? 'Scanning' : 'Rescan'}</span>
                  </button>
                </div>
              </div>
            )}

            <div className="flex flex-wrap items-center gap-2.5 pt-0.5">
              <button
                type="button"
                disabled={readOnly}
                onClick={onOpenConnectModal}
                title={readOnly ? 'Read-only workspace' : 'Mount local folder'}
                className="btn-press inline-flex items-center gap-2 px-3.5 py-2 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90 disabled:opacity-40"
              >
                <FolderPlus className="w-3.5 h-3.5" />
                <span>Mount Folder</span>
              </button>
              <button
                type="button"
                onClick={() => onJumpMcp('gateway')}
                className="btn-press inline-flex items-center gap-2 px-3.5 py-2 rounded-sm bg-surface-container border border-outline-variant text-on-surface hover:border-outline text-xs font-medium"
              >
                <Radio className="w-3.5 h-3.5 text-on-surface-variant" />
                <span>Connect MCP Client</span>
              </button>
            </div>
          </div>

          {/* Flat Hairline-Divided 3-Row Action List */}
          <div className="border-t border-outline-variant/60 divide-y divide-outline-variant/50">
            <button
              type="button"
              disabled={readOnly}
              onClick={onOpenConnectModal}
              className="group w-full py-3.5 px-2 -mx-2 flex items-center justify-between gap-4 text-left hover:bg-surface-container-low/60 transition-colors disabled:opacity-50"
            >
              <div className="flex items-start gap-3 min-w-0">
                <FolderPlus className="w-4 h-4 mt-0.5 text-primary shrink-0" />
                <div className="min-w-0">
                  <div className="text-xs font-medium text-on-surface">
                    Mount a local folder
                  </div>
                  <p className="text-xs text-on-surface-variant mt-0.5">
                    Link an existing directory to index its files and set MCP
                    exposure rules per source.
                  </p>
                </div>
              </div>
              <span className="inline-flex items-center gap-1 text-xs font-medium text-on-surface-variant group-hover:text-primary shrink-0 transition-colors">
                <span>{readOnly ? 'Read-only' : 'Mount'}</span>
                {!readOnly && (
                  <ArrowRight className="w-3.5 h-3.5 transition-transform group-hover:translate-x-0.5" />
                )}
              </span>
            </button>

            <button
              type="button"
              disabled={!primaryPath}
              onClick={() => primaryPath && void copyPath(primaryPath, 'row')}
              className="group w-full py-3.5 px-2 -mx-2 flex items-center justify-between gap-4 text-left hover:bg-surface-container-low/60 transition-colors disabled:opacity-50"
            >
              <div className="flex items-start gap-3 min-w-0">
                <FolderInput className="w-4 h-4 mt-0.5 text-on-surface-variant shrink-0" />
                <div className="min-w-0">
                  <div className="text-xs font-medium text-on-surface">
                    Add files directly to {wsName}
                  </div>
                  <p className="text-xs text-on-surface-variant mt-0.5">
                    Drop or save CSV, JSON, YAML, Excel, or Parquet files into
                    the workspace folder for live indexing.
                  </p>
                </div>
              </div>
              <span className="inline-flex items-center gap-1 text-xs font-medium text-on-surface-variant group-hover:text-on-surface shrink-0 transition-colors">
                {isPathCopied('row') ? (
                  <>
                    <Check className="animate-check-pop w-3.5 h-3.5 text-primary" />
                    <span className="text-on-surface">Path copied</span>
                  </>
                ) : (
                  <>
                    <span>Copy path</span>
                    <ArrowRight className="w-3.5 h-3.5 transition-transform group-hover:translate-x-0.5" />
                  </>
                )}
              </span>
            </button>

            <div className="py-3.5 px-2 -mx-2 flex flex-wrap items-center justify-between gap-4 hover:bg-surface-container-low/60 transition-colors">
              <div className="flex items-start gap-3 min-w-0 flex-1">
                <Radio className="w-4 h-4 mt-0.5 text-on-surface-variant shrink-0" />
                <div className="min-w-0">
                  <div className="text-xs font-medium text-on-surface">
                    Connect an AI agent over MCP
                  </div>
                  <p className="text-xs text-on-surface-variant mt-0.5">
                    Expose this workspace to Claude Code, Cursor, or Codex over
                    Streamable HTTP or stdio.
                  </p>
                </div>
              </div>
              <div className="flex items-center gap-3 shrink-0">
                <button
                  type="button"
                  onClick={() => void copyMcp(mcpUrl)}
                  className="inline-flex items-center gap-1 text-xs font-medium text-on-surface-variant hover:text-primary transition-colors"
                >
                  {copiedMcp ? (
                    <>
                      <Check className="animate-check-pop w-3.5 h-3.5 text-primary" />
                      <span className="text-on-surface">URL copied</span>
                    </>
                  ) : (
                    <>
                      <Copy className="w-3 h-3" />
                      <span>Copy URL</span>
                    </>
                  )}
                </button>
                <button
                  type="button"
                  onClick={() => onJumpMcp('gateway')}
                  className="inline-flex items-center gap-0.5 text-xs font-medium text-on-surface-variant hover:text-on-surface transition-colors"
                >
                  <span>Gateway</span>
                  <ArrowUpRight className="w-3.5 h-3.5" />
                </button>
              </div>
            </div>
          </div>
        </div>
      </div>
    );
  }

  return (
    <div
      key="populated"
      className="animate-content-fade h-full overflow-y-auto bg-surface"
    >
      <div className="w-full px-5 md:px-7 py-5 md:py-6 space-y-7">
        {/* Header */}
        <div className="flex flex-wrap items-end justify-between gap-3">
          <div>
            <h1 className="font-headline text-headline-lg font-semibold text-on-surface tracking-tight">
              Dashboard
            </h1>
            <p className="text-xs text-on-surface-variant mt-0.5">
              Live health and telemetry across mounted sources, structured
              formats, and the MCP gateway.
            </p>
          </div>
          <div className="flex items-center gap-2 text-xs">
            <button
              type="button"
              disabled={syncingAll}
              onClick={onTriggerSyncAll}
              className="btn-press inline-flex items-center gap-1.5 px-3 py-1.5 rounded-sm bg-surface-container border border-outline-variant text-on-surface hover:text-primary font-medium disabled:opacity-50"
            >
              <RefreshCw
                className={`w-3.5 h-3.5 ${
                  syncingAll ? 'animate-spin-smooth text-primary' : ''
                }`}
              />
              <span>{syncingAll ? 'Syncing...' : 'Sync Pool'}</span>
            </button>
            <button
              type="button"
              disabled={readOnly}
              onClick={onOpenConnectModal}
              title={readOnly ? 'Read-only mount' : 'Mount local folder'}
              className="btn-press inline-flex items-center gap-1.5 px-3 py-1.5 rounded-sm bg-primary text-on-primary font-semibold hover:opacity-90 disabled:opacity-40"
            >
              <FolderPlus className="w-3.5 h-3.5" />
              <span>Mount Folder</span>
            </button>
          </div>
        </div>

        {/* Full-Width Flush Architectural Stat Strip */}
        <div className="grid grid-cols-2 lg:grid-cols-5 border-y border-outline-variant/60 divide-y lg:divide-y-0 lg:divide-x divide-outline-variant/60">
          <button
            type="button"
            onClick={() => onNavigatePool('files')}
            className="group text-left py-4 px-4 first:lg:pl-1 hover:bg-surface-container-low/60 transition-colors"
          >
            <div className="text-[11px] font-medium text-on-surface-variant">
              Indexed Files
            </div>
            <div className="mt-1.5 font-mono text-2xl font-semibold text-on-surface tabular-nums">
              {files.length.toLocaleString()}
            </div>
            <div className="mt-1 text-[11px] text-on-surface-variant tabular-nums">
              {exposedFilesCount.toLocaleString()} MCP exposed
            </div>
          </button>

          <div className="py-4 px-4">
            <div className="text-[11px] font-medium text-on-surface-variant">
              Total Size
            </div>
            <div className="mt-1.5 font-mono text-2xl font-semibold text-on-surface tabular-nums">
              {formatBytes(totalSize)}
            </div>
            <div className="mt-1 text-[11px] text-on-surface-variant tabular-nums">
              {formatDistribution.length}{' '}
              {formatDistribution.length === 1 ? 'format' : 'formats'} detected
            </div>
          </div>

          <button
            type="button"
            onClick={() => onNavigatePool('sources')}
            className="group text-left py-4 px-4 hover:bg-surface-container-low/60 transition-colors"
          >
            <div className="text-[11px] font-medium text-on-surface-variant">
              Sources
            </div>
            <div className="mt-1.5 font-mono text-2xl font-semibold text-on-surface tabular-nums">
              {sources.length}
            </div>
            <div className="mt-1 text-[11px] text-on-surface-variant tabular-nums">
              {activeSourcesCount} active
              {pausedSourcesCount > 0 && (
                <>
                  {' · '}
                  <span className="text-warning/90">
                    {pausedSourcesCount} paused
                  </span>
                </>
              )}
            </div>
          </button>

          <div className="py-4 px-4">
            <div className="text-[11px] font-medium text-on-surface-variant">
              Schema Coverage
            </div>
            <div className="mt-1.5 font-mono text-2xl font-semibold text-on-surface tabular-nums">
              {files.length > 0
                ? `${Math.min(100, Math.round((schemaCoveredCount / files.length) * 100))}%`
                : '0%'}
            </div>
            <div className="mt-1 text-[11px] text-on-surface-variant tabular-nums">
              {schemaFiles.length}{' '}
              {schemaFiles.length === 1 ? 'schema file' : 'schema files'}
            </div>
          </div>

          <button
            type="button"
            onClick={() => onJumpMcp('gateway')}
            className="col-span-2 lg:col-span-1 group text-left py-4 px-4 last:lg:pr-1 hover:bg-surface-container-low/60 transition-colors"
          >
            <div className="text-[11px] font-medium text-on-surface-variant">
              MCP Tools
            </div>
            <div className="mt-1.5 font-mono text-2xl font-semibold text-on-surface tabular-nums">
              {enabledMcpTools}
              <span className="text-sm text-on-surface-variant font-normal">
                /{totalMcpTools}
              </span>
            </div>
            <div className="mt-1 text-[11px] text-on-surface-variant group-hover:text-primary transition-colors">
              Configure gateway →
            </div>
          </button>
        </div>

        {/* Flat Format Distribution Section */}
        <section className="space-y-3">
          <div className="flex flex-wrap items-center justify-between gap-2 pb-2 border-b border-outline-variant/60">
            <h2 className="text-xs font-semibold text-on-surface">
              Format Distribution
            </h2>
            <span className="text-[11px] text-on-surface-variant">
              Click a format to filter Indexed Files
            </span>
          </div>

          {formatDistribution.length === 0 ? (
            <div className="h-2 rounded-full bg-surface-container" />
          ) : (
            <>
              <div className="h-2 w-full rounded-full overflow-hidden flex bg-surface-container-low gap-0.5">
                {formatDistribution.map((item) => {
                  const pct = Math.max(
                    2,
                    (item.count / Math.max(1, files.length)) * 100,
                  );
                  return (
                    <button
                      key={item.fmt}
                      type="button"
                      title={`${item.fmt.toUpperCase()}: ${item.count} files (${formatBytes(item.bytes)})`}
                      onClick={() => {
                        onSelectFormatFilter(item.fmt);
                        onNavigatePool('files');
                      }}
                      style={{
                        width: `${pct}%`,
                        backgroundColor: formatDotColor(item.fmt),
                      }}
                      className="h-full first:rounded-l-full last:rounded-r-full hover:opacity-80 transition-opacity cursor-pointer"
                    />
                  );
                })}
              </div>
              <div className="flex flex-wrap gap-x-5 gap-y-1.5 pt-0.5">
                {formatDistribution.map((item) => (
                  <button
                    key={item.fmt}
                    type="button"
                    onClick={() => {
                      onSelectFormatFilter(item.fmt);
                      onNavigatePool('files');
                    }}
                    className="group inline-flex items-center gap-1.5 text-xs text-on-surface-variant hover:text-on-surface transition-colors"
                  >
                    <span
                      className="w-2 h-2 rounded-full shrink-0"
                      style={{ backgroundColor: formatDotColor(item.fmt) }}
                    />
                    <span className="font-mono text-[11px] font-medium text-on-surface uppercase group-hover:text-primary transition-colors">
                      {item.fmt}
                    </span>
                    <span className="font-mono text-[11px] text-on-surface-variant tabular-nums">
                      {item.count}
                    </span>
                  </button>
                ))}
              </div>
            </>
          )}
        </section>

        {/* Bottom 2-column flat architectural grid */}
        <div className="grid grid-cols-1 lg:grid-cols-12 gap-8">
          <section className="lg:col-span-7 flex flex-col">
            <div className="flex items-center justify-between gap-2 pb-2.5 border-b border-outline-variant/60">
              <h2 className="text-xs font-semibold text-on-surface">
                Mounted Sources
              </h2>
              <button
                type="button"
                onClick={() => onNavigatePool('sources')}
                className="text-[11px] font-medium text-on-surface-variant hover:text-primary transition-colors"
              >
                Manage all →
              </button>
            </div>

            <div className="divide-y divide-outline-variant/50">
              {sources.map((src) => {
                const srcSize = sizeBySource.get(src.id) ?? 0;
                const srcRuleCount = ruleCountBySource.get(src.id) ?? 0;
                return (
                  <button
                    key={src.id}
                    type="button"
                    onClick={() => onNavigatePool('source_config', src.id)}
                    className="group w-full text-left py-3 px-2 -mx-2 hover:bg-surface-container-low/60 transition-colors flex items-center justify-between gap-4"
                  >
                    <div className="min-w-0 flex-1">
                      <div className="flex items-center gap-2">
                        <span
                          className={`w-1.5 h-1.5 rounded-full shrink-0 ${
                            src.paused
                              ? 'bg-warning'
                              : src.watching && sseConnected && autoSync
                                ? 'bg-success'
                                : 'bg-outline'
                          }`}
                        />
                        <span className="font-medium text-xs text-on-surface truncate group-hover:text-primary transition-colors">
                          {src.name}
                        </span>
                        {!src.is_primary && (
                          <span className="font-mono text-[10.5px] text-on-surface-variant shrink-0">
                            /{src.id}
                          </span>
                        )}
                      </div>
                      <div className="font-mono text-[11px] text-on-surface-variant truncate mt-0.5 pl-3.5">
                        {src.path}
                      </div>
                    </div>

                    <div className="flex items-center gap-3 shrink-0 font-mono text-[11px] text-on-surface-variant tabular-nums">
                      <span>
                        {src.file_count} files · {formatBytes(srcSize)}
                        {srcRuleCount > 0 ? ` · ${srcRuleCount} rules` : ''}
                      </span>
                      <ArrowUpRight className="w-3.5 h-3.5 text-on-surface-variant/70 group-hover:text-primary transition-colors" />
                    </div>
                  </button>
                );
              })}
            </div>
          </section>

          <RecentActivitySection onJumpMcp={onJumpMcp} />
        </div>
      </div>
    </div>
  );
}
