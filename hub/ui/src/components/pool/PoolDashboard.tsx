import { useMemo } from 'react';
import {
  Activity,
  ArrowUpRight,
  Database,
  FileCode2,
  FolderPlus,
  HardDrive,
  Radio,
  RefreshCw,
  ShieldCheck,
} from 'lucide-react';
import type {
  ExposureRule,
  FileEntry,
  SourceInfo,
} from '../../types';
import { formatBytes } from '../../api';
import { compileGlob, formatDotColor } from '../../formats';
import { useActivity } from '../../state/ActivityContext';
import { RelativeTime } from '../ui/RelativeTime';
import {
  ruleSourceKey,
  type FormatDistributionItem,
  type PoolViewId,
} from './poolUtils';

interface PoolDashboardProps {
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
  const { activity } = useActivity();
  const recentActivity = activity.slice(0, 6);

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

  return (
    <div className="animate-view-in h-full overflow-y-auto bg-surface">
      <div className="max-w-6xl px-4 md:px-8 py-6 space-y-6">
        {/* Header */}
        <div className="flex flex-wrap items-end justify-between gap-3">
          <div>
            <h1 className="font-headline text-headline-lg font-semibold text-on-surface tracking-tight">
              Dashboard
            </h1>
            <p className="text-xs text-on-surface-variant mt-1">
              Live health and telemetry across your mounted sources, structured formats, and MCP gateway.
            </p>
          </div>
          <div className="flex items-center gap-2 text-xs">
            <button
              type="button"
              onClick={onTriggerSyncAll}
              className="btn-press inline-flex items-center gap-1.5 px-3 py-1.5 rounded-sm bg-surface-container border border-outline-variant text-on-surface hover:text-primary font-medium"
            >
              <RefreshCw
                className={`w-3.5 h-3.5 ${
                  syncingAll ? 'animate-spin-smooth text-primary' : ''
                }`}
              />
              <span>Sync Pool</span>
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

        {/* KPI Cards Grid */}
        <div className="grid grid-cols-2 lg:grid-cols-5 gap-3">
          <button
            type="button"
            onClick={() => onNavigatePool('files')}
            className="group text-left rounded-md border border-outline-variant bg-surface-container-low hover:border-primary/40 hover:bg-surface-container/60 p-4 transition-all"
          >
            <div className="flex items-center justify-between text-on-surface-variant">
              <span className="text-[11px] font-medium">Indexed Files</span>
              <FileCode2 className="w-3.5 h-3.5 text-primary/80" />
            </div>
            <div className="mt-2 font-mono text-2xl font-semibold text-on-surface tabular-nums">
              {files.length.toLocaleString()}
            </div>
            <div className="mt-1 text-[11px] text-on-surface-variant tabular-nums">
              <span className="text-success font-medium">
                {exposedFilesCount}
              </span>{' '}
              MCP exposed
            </div>
          </button>

          <div className="rounded-md border border-outline-variant bg-surface-container-low p-4">
            <div className="flex items-center justify-between text-on-surface-variant">
              <span className="text-[11px] font-medium">Total Size</span>
              <HardDrive className="w-3.5 h-3.5 text-secondary/80" />
            </div>
            <div className="mt-2 font-mono text-2xl font-semibold text-on-surface tabular-nums">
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
            className="group text-left rounded-md border border-outline-variant bg-surface-container-low hover:border-primary/40 hover:bg-surface-container/60 p-4 transition-all"
          >
            <div className="flex items-center justify-between text-on-surface-variant">
              <span className="text-[11px] font-medium">Sources</span>
              <Database className="w-3.5 h-3.5 text-success/80" />
            </div>
            <div className="mt-2 font-mono text-2xl font-semibold text-on-surface tabular-nums">
              {sources.length}
            </div>
            <div className="mt-1 text-[11px] text-on-surface-variant tabular-nums">
              <span className="text-success font-medium">
                {activeSourcesCount}
              </span>{' '}
              active
              {pausedSourcesCount > 0 && (
                <>
                  {' · '}
                  <span className="text-warning">
                    {pausedSourcesCount} paused
                  </span>
                </>
              )}
            </div>
          </button>

          <div className="rounded-md border border-outline-variant bg-surface-container-low p-4">
            <div className="flex items-center justify-between text-on-surface-variant">
              <span className="text-[11px] font-medium">Schema Coverage</span>
              <ShieldCheck className="w-3.5 h-3.5 text-warning/85" />
            </div>
            <div className="mt-2 font-mono text-2xl font-semibold text-on-surface tabular-nums">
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
            className="col-span-2 lg:col-span-1 group text-left rounded-md border border-outline-variant bg-surface-container-low hover:border-secondary/50 hover:bg-surface-container/60 p-4 transition-all"
          >
            <div className="flex items-center justify-between text-on-surface-variant">
              <span className="text-[11px] font-medium">MCP Tools</span>
              <Radio className="w-3.5 h-3.5 text-secondary" />
            </div>
            <div className="mt-2 font-mono text-2xl font-semibold text-on-surface tabular-nums">
              {enabledMcpTools}
              <span className="text-sm text-on-surface-variant font-normal">
                /{totalMcpTools}
              </span>
            </div>
            <div className="mt-1 text-[11px] text-secondary group-hover:underline">
              Configure gateway →
            </div>
          </button>
        </div>

        {/* Format Distribution Bar + Clickable Chips */}
        <section className="rounded-md border border-outline-variant bg-surface-container-low p-4 space-y-3">
          <div className="flex items-center justify-between gap-2">
            <h2 className="text-xs font-semibold text-on-surface">
              Format Distribution
            </h2>
            <span className="font-mono text-[11px] text-on-surface-variant">
              Click a format to filter Indexed Files
            </span>
          </div>

          {formatDistribution.length === 0 ? (
            <div className="h-2.5 rounded-full bg-surface-container" />
          ) : (
            <>
              <div className="h-2.5 w-full rounded-full overflow-hidden flex bg-surface gap-0.5">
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
              <div className="flex flex-wrap gap-1.5">
                {formatDistribution.map((item) => (
                  <button
                    key={item.fmt}
                    type="button"
                    onClick={() => {
                      onSelectFormatFilter(item.fmt);
                      onNavigatePool('files');
                    }}
                    className="btn-press inline-flex items-center gap-1.5 px-2 py-1 rounded-sm bg-surface border border-outline-variant hover:border-outline text-xs transition-colors"
                  >
                    <span
                      className="w-2 h-2 rounded-full shrink-0"
                      style={{ backgroundColor: formatDotColor(item.fmt) }}
                    />
                    <span className="font-mono text-[11px] font-medium text-on-surface uppercase">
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

        {/* Bottom 2-column grid: Mounted Sources Health + Recent Activity */}
        <div className="grid grid-cols-1 lg:grid-cols-12 gap-4">
          <section className="lg:col-span-7 rounded-md border border-outline-variant bg-surface-container-low p-4 flex flex-col gap-3">
            <div className="flex items-center justify-between gap-2">
              <h2 className="text-xs font-semibold text-on-surface">
                Mounted Sources
              </h2>
              <button
                type="button"
                onClick={() => onNavigatePool('sources')}
                className="text-[11px] font-medium text-primary hover:underline"
              >
                Manage all →
              </button>
            </div>

            <div className="grid grid-cols-1 sm:grid-cols-2 gap-2.5">
              {sources.map((src) => {
                const srcSize = sizeBySource.get(src.id) ?? 0;
                const srcRuleCount = ruleCountBySource.get(src.id) ?? 0;
                return (
                  <button
                    key={src.id}
                    type="button"
                    onClick={() => onNavigatePool('source_config', src.id)}
                    className="group text-left rounded-sm border border-outline-variant bg-surface hover:border-primary/45 hover:bg-surface-container/50 p-3 transition-all flex flex-col justify-between gap-2.5"
                  >
                    <div className="flex items-start justify-between gap-2">
                      <div className="min-w-0">
                        <div className="flex items-center gap-1.5">
                          <span
                            className={`w-2 h-2 rounded-full shrink-0 ${
                              src.paused
                                ? 'bg-warning'
                                : src.watching && sseConnected && autoSync
                                  ? 'bg-success'
                                  : 'bg-primary'
                            }`}
                          />
                          <span className="font-medium text-xs text-on-surface truncate group-hover:text-primary transition-colors">
                            {src.name}
                          </span>
                        </div>
                        <div className="font-mono text-[10.5px] text-on-surface-variant truncate mt-0.5">
                          {src.path}
                        </div>
                      </div>
                      <ArrowUpRight className="w-3.5 h-3.5 text-on-surface-variant group-hover:text-primary shrink-0 transition-colors" />
                    </div>

                    <div className="flex items-center justify-between gap-2 text-[11px] font-mono text-on-surface-variant tabular-nums pt-1.5 border-t border-outline-variant/60">
                      <span>
                        {src.file_count} files · {formatBytes(srcSize)}
                      </span>
                      <span className="shrink-0">
                        {srcRuleCount > 0 ? (
                          `${srcRuleCount} rules`
                        ) : (
                          <RelativeTime timestamp={src.last_synced_at} />
                        )}
                      </span>
                    </div>
                  </button>
                );
              })}
            </div>
          </section>

          <section className="lg:col-span-5 rounded-md border border-outline-variant bg-surface-container-low p-4 flex flex-col gap-3">
            <div className="flex items-center justify-between gap-2">
              <div className="flex items-center gap-1.5">
                <Activity className="w-3.5 h-3.5 text-secondary" />
                <h2 className="text-xs font-semibold text-on-surface">
                  Recent Agent Activity
                </h2>
              </div>
              <button
                type="button"
                onClick={() => onJumpMcp('activity')}
                className="text-[11px] font-medium text-secondary hover:underline"
              >
                View all →
              </button>
            </div>

            {recentActivity.length === 0 ? (
              <div className="flex-1 py-8 text-center text-xs text-on-surface-variant flex flex-col items-center justify-center gap-1.5">
                <Activity className="w-4 h-4 opacity-60" />
                <span>No recent tool invocations</span>
              </div>
            ) : (
              <div className="divide-y divide-outline-variant/60">
                {recentActivity.map((item) => {
                  const isErr = item.status !== 'ok';
                  return (
                    <div
                      key={item.id}
                      className="py-2 flex items-center justify-between gap-2 text-xs"
                    >
                      <div className="min-w-0 flex-1">
                        <div className="flex items-center gap-1.5">
                          <span
                            className={`w-1.5 h-1.5 rounded-full shrink-0 ${
                              isErr ? 'bg-error' : 'bg-success'
                            }`}
                          />
                          <span className="font-mono text-[11.5px] text-primary font-medium truncate">
                            {item.tool}
                          </span>
                          {item.target && (
                            <span className="font-mono text-[11px] text-on-surface-variant truncate">
                              {item.target}
                            </span>
                          )}
                        </div>
                        <div className="text-[11px] text-on-surface-variant truncate mt-0.5 pl-3">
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
        </div>
      </div>
    </div>
  );
}
