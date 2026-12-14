import { useEffect, useMemo, useRef, type CSSProperties } from 'react';
import { Pause, Play, Plus, RefreshCw, Settings2, Trash2 } from 'lucide-react';
import type { ExposureRule, SourceInfo } from '../../types';
import { formatBytes } from '../../api';
import { formatBadgeClass, formatLabel } from '../../formats';
import {
  SOURCE_FILTER_TABS,
  getConnectorDescriptor,
  type SourceTypeFilter,
} from '../../connectors/registry';
import { ConfirmButton } from '../ui/ConfirmButton';
import { RelativeTime } from '../ui/RelativeTime';
import { SegmentedControl } from '../ui/SegmentedControl';
import { ruleSourceKey, type PoolViewId } from './poolUtils';

interface SourcesListProps {
  sources: SourceInfo[];
  rules: ExposureRule[];
  fileCount: number;
  sizeBySource: Map<string, number>;
  sourceFilter: SourceTypeFilter;
  readOnly: boolean;
  autoSync: boolean;
  sseConnected: boolean;
  syncingAll: boolean;
  syncingIds: Record<string, boolean>;
  onSourceFilterChange: (filter: SourceTypeFilter) => void;
  onToggleAutoSync: () => Promise<void> | void;
  onTriggerSyncAll: () => void;
  onTriggerSourceSync: (id: string) => void;
  onToggleSourcePause: (source: SourceInfo) => Promise<void> | void;
  onRemoveSource: (id: string) => Promise<boolean>;
  onOpenConnectModal: () => void;
  onNavigatePool: (view: PoolViewId, sourceId?: string | null) => void;
}

export function SourcesList({
  sources,
  rules,
  fileCount,
  sizeBySource,
  sourceFilter,
  readOnly,
  autoSync,
  sseConnected,
  syncingAll,
  syncingIds,
  onSourceFilterChange,
  onToggleAutoSync,
  onTriggerSyncAll,
  onTriggerSourceSync,
  onToggleSourcePause,
  onRemoveSource,
  onOpenConnectModal,
  onNavigatePool,
}: SourcesListProps) {
  // Only stagger source rows on initial mount, never when switching filter tabs
  const hasMountedRef = useRef(false);
  useEffect(() => {
    if (sources.length > 0) hasMountedRef.current = true;
  }, [sources.length]);
  const shouldStagger = !hasMountedRef.current;

  const activeSourcesCount = useMemo(
    () => sources.filter((s) => !s.paused).length,
    [sources],
  );

  const visibleSources = useMemo(
    () =>
      sources.filter((src) =>
        sourceFilter === 'all' ? true : src.kind === sourceFilter,
      ),
    [sources, sourceFilter],
  );

  const ruleCountBySource = useMemo(() => {
    const counts = new Map<string, number>();
    for (const r of rules) {
      const sk = ruleSourceKey(r);
      counts.set(sk, (counts.get(sk) ?? 0) + 1);
    }
    return counts;
  }, [rules]);

  return (
    <div className="animate-view-in h-full flex flex-col bg-surface overflow-hidden">
      {/* Sub-toolbar */}
      <div className="px-4 md:px-6 py-2.5 border-b border-outline-variant bg-surface-container-low/50 flex flex-wrap items-center justify-between gap-2.5 shrink-0">
        <SegmentedControl
          ariaLabel="Filter sources by type"
          accent="neutral"
          options={SOURCE_FILTER_TABS}
          value={sourceFilter}
          onChange={onSourceFilterChange}
        />

        <div className="flex flex-wrap items-center gap-2">
          <button
            type="button"
            disabled={readOnly}
            onClick={() => void onToggleAutoSync()}
            className={`btn-press px-2.5 py-1 rounded-sm border text-xs font-medium disabled:opacity-40 disabled:cursor-not-allowed ${
              autoSync
                ? 'bg-primary-container/50 border-primary/40 text-on-primary-container'
                : 'bg-surface-container border-outline-variant text-on-surface-variant hover:text-on-surface'
            }`}
          >
            {autoSync ? 'Auto-sync On' : 'Auto-sync Off'}
          </button>
          <button
            type="button"
            disabled={syncingAll}
            onClick={onTriggerSyncAll}
            className="btn-press inline-flex items-center gap-1.5 px-2.5 py-1 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-on-surface hover:text-primary disabled:opacity-50"
          >
            <RefreshCw
              className={`w-3.5 h-3.5 ${
                syncingAll ? 'animate-spin-smooth text-primary' : ''
              }`}
            />
            <span>{syncingAll ? 'Syncing...' : 'Sync All'}</span>
          </button>
          <button
            type="button"
            disabled={readOnly}
            onClick={onOpenConnectModal}
            title={readOnly ? 'Read-only mount' : 'Mount local folder'}
            className="btn-press inline-flex items-center gap-1.5 px-3 py-1 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90 disabled:opacity-40 disabled:cursor-not-allowed"
          >
            <Plus className="w-3.5 h-3.5" />
            <span>Mount Folder</span>
          </button>
        </div>
      </div>

      <div className="flex-1 overflow-y-auto">
        <div className="max-w-5xl px-4 md:px-8 py-6 space-y-4">
          <div className="flex flex-wrap items-baseline justify-between gap-2 pb-2 border-b border-outline-variant">
            <div>
              <h1 className="font-headline text-headline-md font-semibold text-on-surface">
                Sources
              </h1>
              <p className="text-xs text-on-surface-variant mt-0.5">
                Mount local directories, pause live indexing, or configure per-source MCP exposure rules.
              </p>
            </div>
            <span className="font-mono text-xs text-on-surface-variant tabular-nums">
              {activeSourcesCount}/{sources.length} active ·{' '}
              {fileCount.toLocaleString()} files
            </span>
          </div>

          <div className="space-y-2.5">
            {visibleSources.map((src, idx) => {
              const isSyncing = syncingAll || Boolean(syncingIds[src.id]);
              const srcSize = sizeBySource.get(src.id) ?? 0;
              const srcRuleCount = ruleCountBySource.get(src.id) ?? 0;
              const statusLabel = src.paused
                ? 'Paused'
                : !autoSync
                  ? 'Manual'
                  : src.watching && sseConnected
                    ? 'Watching'
                    : 'Indexed';
              const statusCls = src.paused
                ? 'bg-warning-container/80 text-on-warning-container border-warning/35'
                : src.watching && sseConnected && autoSync
                  ? 'bg-success-container/80 text-on-success-container border-success/35'
                  : 'bg-surface-container-high text-on-surface-variant border-outline-variant';

              return (
                <div
                  key={src.id}
                  style={
                    shouldStagger
                      ? ({ '--stagger-idx': Math.min(idx, 7) } as CSSProperties)
                      : undefined
                  }
                  className={`${
                    shouldStagger ? 'animate-stagger-in ' : ''
                  }connected-source-row rounded-md border border-outline-variant bg-surface-container-low hover:border-outline p-4 flex flex-col sm:flex-row sm:items-center justify-between gap-3 ${
                    isSyncing ? 'is-syncing-row' : ''
                  }`}
                >
                  <div className="min-w-0 space-y-1.5 flex-1">
                    <div className="flex flex-wrap items-center gap-2">
                      <button
                        type="button"
                        onClick={() => onNavigatePool('source_config', src.id)}
                        className="font-body text-sm font-semibold text-on-surface hover:text-primary transition-colors text-left"
                      >
                        {src.name}
                      </button>
                      {!src.is_primary && (
                        <span className="font-mono text-[10.5px] px-1.5 py-0.5 rounded-xs bg-surface border border-outline-variant text-secondary">
                          /{src.id}
                        </span>
                      )}
                      <span
                        className={`font-mono text-[10.5px] px-1.5 py-0.5 rounded-xs border ${statusCls}`}
                      >
                        {statusLabel}
                      </span>
                      <span className="text-[11px] text-on-surface-variant">
                        {getConnectorDescriptor(src.kind).kindLabel}
                      </span>
                    </div>

                    <div
                      className="font-mono text-xs text-on-surface-variant truncate"
                      title={src.path}
                    >
                      {src.path}
                    </div>

                    <div className="flex flex-wrap items-center gap-2 text-[11px] font-mono text-on-surface-variant tabular-nums">
                      <span className="text-on-surface">
                        {src.file_count.toLocaleString()} files
                      </span>
                      <span>·</span>
                      <span>{formatBytes(srcSize)}</span>
                      <span>·</span>
                      <span>
                        {srcRuleCount}{' '}
                        {srcRuleCount === 1 ? 'rule' : 'rules'}
                      </span>
                      <span>·</span>
                      <span>
                        synced <RelativeTime timestamp={src.last_synced_at} />
                      </span>
                      {src.formats.slice(0, 5).map((fmt) => (
                        <span
                          key={fmt}
                          className={`text-[10px] px-1.5 py-[1px] rounded-xs border uppercase ${formatBadgeClass(
                            fmt,
                          )}`}
                        >
                          {formatLabel(fmt)}
                        </span>
                      ))}
                    </div>
                  </div>

                  <div className="flex flex-wrap items-center gap-1.5 shrink-0">
                    <button
                      type="button"
                      disabled={isSyncing}
                      onClick={() => onTriggerSourceSync(src.id)}
                      className="btn-press inline-flex items-center gap-1 px-2.5 py-1.5 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-on-surface-variant hover:text-primary disabled:opacity-50"
                    >
                      <RefreshCw
                        className={`w-3.5 h-3.5 ${
                          isSyncing ? 'animate-spin-smooth text-primary' : ''
                        }`}
                      />
                      <span>{isSyncing ? 'Syncing' : 'Sync'}</span>
                    </button>

                    <button
                      type="button"
                      disabled={readOnly}
                      onClick={() => void onToggleSourcePause(src)}
                      className="btn-press inline-flex items-center gap-1 px-2.5 py-1.5 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-on-surface-variant hover:text-on-surface disabled:opacity-40 disabled:cursor-not-allowed"
                    >
                      {src.paused ? (
                        <Play className="w-3 h-3 text-success" />
                      ) : (
                        <Pause className="w-3 h-3 text-warning" />
                      )}
                      <span>{src.paused ? 'Resume' : 'Pause'}</span>
                    </button>

                    <button
                      type="button"
                      onClick={() => onNavigatePool('source_config', src.id)}
                      className="btn-press inline-flex items-center gap-1 px-2.5 py-1.5 rounded-sm bg-surface-container border border-primary/35 text-xs font-medium text-primary hover:bg-primary-container/50"
                    >
                      <Settings2 className="w-3.5 h-3.5" />
                      <span>Configure</span>
                    </button>

                    {!src.is_primary && (
                      <ConfirmButton
                        disabled={readOnly}
                        title={`Remove source '${src.name}'`}
                        ariaLabel={`Remove source ${src.name}`}
                        confirmLabel="Remove?"
                        onConfirm={() => onRemoveSource(src.id)}
                        className="btn-press min-w-[32px] min-h-[32px] p-1.5 rounded-sm text-on-surface-variant hover:text-error hover:bg-error-container/50 disabled:opacity-40 disabled:cursor-not-allowed flex items-center justify-center"
                      >
                        <Trash2 className="w-3.5 h-3.5" />
                      </ConfirmButton>
                    )}
                  </div>
                </div>
              );
            })}

            {visibleSources.length === 0 && (
              <div className="py-12 rounded-md border border-dashed border-outline-variant text-center text-xs text-on-surface-variant">
                {readOnly ? (
                  <span>No sources match this filter.</span>
                ) : (
                  <>
                    No sources match this filter. Click{' '}
                    <button
                      type="button"
                      onClick={onOpenConnectModal}
                      className="text-primary hover:underline font-medium"
                    >
                      Mount Folder
                    </button>{' '}
                    to add one.
                  </>
                )}
              </div>
            )}
          </div>
        </div>
      </div>
    </div>
  );
}
