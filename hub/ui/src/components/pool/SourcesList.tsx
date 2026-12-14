import { useMemo } from 'react';
import { Pause, Play, Plus, RefreshCw, Settings2, Trash2 } from 'lucide-react';
import type { ExposureRule, SourceInfo } from '../../types';
import { formatBytes } from '../../api';
import { formatLabel } from '../../formats';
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
      <div className="px-5 md:px-7 py-2.5 border-b border-outline-variant/60 bg-surface-container-low/40 flex flex-wrap items-center justify-between gap-2.5 shrink-0">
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
                ? 'bg-surface-container border-primary/40 text-on-surface'
                : 'bg-surface border-outline-variant text-on-surface-variant hover:text-on-surface'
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
        <div className="w-full px-5 md:px-7 py-5 md:py-6 space-y-4">
          <div className="flex flex-wrap items-baseline justify-between gap-2 pb-3 border-b border-outline-variant/60">
            <div>
              <h1 className="font-headline text-headline-md font-semibold text-on-surface">
                Sources
              </h1>
              <p className="text-xs text-on-surface-variant mt-0.5">
                Mount local directories, pause live indexing, or configure
                per-source MCP exposure rules.
              </p>
            </div>
            <span className="font-mono text-xs text-on-surface-variant tabular-nums">
              {activeSourcesCount}/{sources.length} active ·{' '}
              {fileCount.toLocaleString()} files
            </span>
          </div>

          {visibleSources.length === 0 ? (
            <div className="py-14 text-center text-xs text-on-surface-variant">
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
          ) : (
            <div className="divide-y divide-outline-variant/50 border-b border-outline-variant/50">
              {visibleSources.map((src) => {
                const isSyncing = syncingAll || Boolean(syncingIds[src.id]);
                const srcSize = sizeBySource.get(src.id) ?? 0;
                const srcRuleCount = ruleCountBySource.get(src.id) ?? 0;
                const statusLabel = src.paused
                  ? 'paused'
                  : !autoSync
                    ? 'manual'
                    : src.watching && sseConnected
                      ? 'watching'
                      : 'indexed';
                const statusDotCls = src.paused
                  ? 'bg-warning'
                  : src.watching && sseConnected && autoSync
                    ? 'bg-success'
                    : 'bg-outline';

                return (
                  <div
                    key={src.id}
                    className={`connected-source-row py-3.5 px-2 -mx-2 hover:bg-surface-container-low/70 flex flex-col sm:flex-row sm:items-center justify-between gap-3 ${
                      isSyncing ? 'is-syncing-row' : ''
                    }`}
                  >
                    <div className="min-w-0 space-y-1 flex-1">
                      <div className="flex flex-wrap items-center gap-x-2.5 gap-y-1">
                        <button
                          type="button"
                          onClick={() =>
                            onNavigatePool('source_config', src.id)
                          }
                          className="font-body text-sm font-medium text-on-surface hover:text-primary transition-colors text-left"
                        >
                          {src.name}
                        </button>
                        {!src.is_primary && (
                          <span className="font-mono text-[11px] text-on-surface-variant">
                            /{src.id}
                          </span>
                        )}
                        <span className="inline-flex items-center gap-1.5 text-[11px] text-on-surface-variant">
                          <span
                            className={`w-1.5 h-1.5 rounded-full ${statusDotCls}`}
                          />
                          <span>{statusLabel}</span>
                        </span>
                        <span className="text-[11px] text-on-surface-variant/75">
                          {getConnectorDescriptor(src.kind).kindLabel}
                        </span>
                      </div>

                      <div
                        className="font-mono text-xs text-on-surface-variant truncate"
                        title={src.path}
                      >
                        {src.path}
                      </div>

                      <div className="flex flex-wrap items-center gap-x-2 gap-y-0.5 text-[11px] font-mono text-on-surface-variant tabular-nums">
                        <span className="text-on-surface/90">
                          {src.file_count.toLocaleString()}{' '}
                          {src.file_count === 1 ? 'file' : 'files'}
                        </span>
                        <span className="text-outline">·</span>
                        <span>{formatBytes(srcSize)}</span>
                        <span className="text-outline">·</span>
                        <span>
                          {srcRuleCount}{' '}
                          {srcRuleCount === 1 ? 'rule' : 'rules'}
                        </span>
                        <span className="text-outline">·</span>
                        <span>
                          synced <RelativeTime timestamp={src.last_synced_at} />
                        </span>
                        {src.formats.length > 0 && (
                          <>
                            <span className="text-outline">·</span>
                            <span className="uppercase text-on-surface-variant/85">
                              {src.formats
                                .slice(0, 5)
                                .map((fmt) => formatLabel(fmt))
                                .join(', ')}
                            </span>
                          </>
                        )}
                      </div>
                    </div>

                    <div className="flex flex-wrap items-center gap-1.5 shrink-0">
                      <button
                        type="button"
                        disabled={isSyncing}
                        onClick={() => onTriggerSourceSync(src.id)}
                        className="btn-press inline-flex items-center gap-1 px-2.5 py-1 rounded-sm text-xs font-medium text-on-surface-variant hover:text-on-surface hover:bg-surface-container transition-colors disabled:opacity-50"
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
                        className="btn-press inline-flex items-center gap-1 px-2.5 py-1 rounded-sm text-xs font-medium text-on-surface-variant hover:text-on-surface hover:bg-surface-container transition-colors disabled:opacity-40 disabled:cursor-not-allowed"
                      >
                        {src.paused ? (
                          <Play className="w-3 h-3" />
                        ) : (
                          <Pause className="w-3 h-3" />
                        )}
                        <span>{src.paused ? 'Resume' : 'Pause'}</span>
                      </button>

                      <button
                        type="button"
                        onClick={() => onNavigatePool('source_config', src.id)}
                        className="btn-press inline-flex items-center gap-1 px-2.5 py-1 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-on-surface hover:border-outline hover:text-primary transition-colors"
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
                          className="btn-press min-w-[30px] min-h-[30px] p-1.5 rounded-sm text-on-surface-variant hover:text-error hover:bg-error-container/50 disabled:opacity-40 disabled:cursor-not-allowed flex items-center justify-center"
                        >
                          <Trash2 className="w-3.5 h-3.5" />
                        </ConfirmButton>
                      )}
                    </div>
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
