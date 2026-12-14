import { useMemo } from 'react';
import {
  ArrowLeft,
  Check,
  Copy,
  FolderOpen,
  Pause,
  Play,
  RefreshCw,
  Terminal,
  Trash2,
} from 'lucide-react';
import type {
  AccessLevel,
  ExposureRule,
  FileEntry,
  SourceInfo,
} from '../../types';
import { formatBytes } from '../../api';
import { formatLabel } from '../../formats';
import { useCopyFeedback } from '../../hooks/useCopyFeedback';
import { ConfirmButton } from '../ui/ConfirmButton';
import { RelativeTime } from '../ui/RelativeTime';
import { ExposureRulesPanel } from './ExposureRulesPanel';
import type { PoolViewId } from './poolUtils';

interface SourceConfigViewProps {
  activeSource: SourceInfo | null;
  files: FileEntry[];
  schemaFiles: FileEntry[];
  rules: ExposureRule[];
  sizeBySource: Map<string, number>;
  readOnly: boolean;
  syncingAll: boolean;
  syncingIds: Record<string, boolean>;
  onNavigatePool: (view: PoolViewId, sourceId?: string | null) => void;
  onTriggerSourceSync: (id: string) => void;
  onToggleSourcePause: (source: SourceInfo) => Promise<void> | void;
  onRemoveSource: (id: string) => Promise<boolean>;
  onBrowseSource: (sourceId: string) => void;
  onQuerySource: (sourceId: string) => void;
  onCycleRuleAccess: (rule: ExposureRule) => Promise<void> | void;
  onAddRule: (body: {
    pattern: string;
    source: string;
    source_id?: string | null;
    access: AccessLevel;
    schema?: string;
  }) => Promise<void> | void;
  onUpdateRule: (
    id: string,
    body: {
      pattern?: string;
      source?: string;
      source_id?: string | null;
      access?: AccessLevel;
      schema?: string | null;
    },
  ) => Promise<void> | void;
  onDeleteRule: (id: string) => Promise<void> | void;
  onOpenFile: (path: string) => void;
  onNotify: (title: string, detail?: string) => void;
}

export function SourceConfigView({
  activeSource,
  files,
  schemaFiles,
  rules,
  sizeBySource,
  readOnly,
  syncingAll,
  syncingIds,
  onNavigatePool,
  onTriggerSourceSync,
  onToggleSourcePause,
  onRemoveSource,
  onBrowseSource,
  onQuerySource,
  onCycleRuleAccess,
  onAddRule,
  onUpdateRule,
  onDeleteRule,
  onOpenFile,
  onNotify,
}: SourceConfigViewProps) {
  const { isCopied, copy } = useCopyFeedback();

  const activeSourceFiles = useMemo(
    () =>
      activeSource ? files.filter((f) => f.source_id === activeSource.id) : [],
    [files, activeSource],
  );

  if (!activeSource) {
    return (
      <div className="h-full flex flex-col items-center justify-center p-8 text-center text-xs text-on-surface-variant bg-surface gap-3">
        <p>Select a mounted source to view its settings and exposure rules.</p>
        <button
          type="button"
          onClick={() => onNavigatePool('sources')}
          className="px-3 py-1.5 rounded-sm bg-surface-container border border-outline-variant text-on-surface hover:text-primary font-medium"
        >
          Back to Sources
        </button>
      </div>
    );
  }

  const isSourceSyncing = syncingAll || Boolean(syncingIds[activeSource.id]);
  const activeSourceSize = sizeBySource.get(activeSource.id) ?? 0;

  return (
    <div className="animate-view-in h-full overflow-y-auto bg-surface">
      <div className="max-w-5xl px-4 md:px-8 py-6 space-y-6">
        {/* Back + Header */}
        <div className="space-y-3">
          <button
            type="button"
            onClick={() => onNavigatePool('sources')}
            className="inline-flex items-center gap-1 text-xs text-on-surface-variant hover:text-primary transition-colors"
          >
            <ArrowLeft className="w-3.5 h-3.5" />
            <span>All Sources</span>
          </button>

          <div className="rounded-md border border-outline-variant bg-surface-container-low p-4 md:p-5 space-y-4">
            <div className="flex flex-wrap items-start justify-between gap-3">
              <div className="min-w-0 space-y-1.5">
                <div className="flex flex-wrap items-center gap-2">
                  <h1 className="font-headline text-headline-md font-semibold text-on-surface">
                    {activeSource.name}
                  </h1>
                  <span className="font-mono text-[11px] px-1.5 py-0.5 rounded-xs bg-surface border border-outline-variant text-secondary">
                    {activeSource.is_primary ? 'primary' : `/${activeSource.id}`}
                  </span>
                  <span
                    className={`font-mono text-[11px] px-2 py-0.5 rounded-full border ${
                      activeSource.paused
                        ? 'bg-warning-container/80 text-on-warning-container border-warning/35'
                        : 'bg-success-container/80 text-on-success-container border-success/35'
                    }`}
                  >
                    {activeSource.paused ? 'Paused' : 'Active'}
                  </span>
                </div>

                <div className="flex items-center gap-2">
                  <code className="font-mono text-xs text-on-surface-variant break-all">
                    {activeSource.path}
                  </code>
                  <button
                    type="button"
                    title="Copy mount path"
                    aria-label="Copy mount path"
                    onClick={async () => {
                      const ok = await copy(activeSource.path, activeSource.id);
                      if (ok) onNotify('Copied mount path', activeSource.path);
                    }}
                    className="p-1 rounded-xs text-on-surface-variant hover:text-primary hover:bg-surface-container shrink-0"
                  >
                    {isCopied(activeSource.id) ? (
                      <Check className="animate-check-pop w-3.5 h-3.5 text-success" />
                    ) : (
                      <Copy className="w-3.5 h-3.5" />
                    )}
                  </button>
                </div>
              </div>

              <div className="flex flex-wrap items-center gap-1.5">
                <button
                  type="button"
                  disabled={isSourceSyncing}
                  onClick={() => onTriggerSourceSync(activeSource.id)}
                  className="btn-press inline-flex items-center gap-1.5 px-2.5 py-1.5 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-on-surface hover:text-primary disabled:opacity-50"
                >
                  <RefreshCw
                    className={`w-3.5 h-3.5 ${
                      isSourceSyncing ? 'animate-spin-smooth text-primary' : ''
                    }`}
                  />
                  <span>{isSourceSyncing ? 'Syncing...' : 'Sync'}</span>
                </button>
                <button
                  type="button"
                  disabled={readOnly}
                  onClick={() => void onToggleSourcePause(activeSource)}
                  className="btn-press inline-flex items-center gap-1.5 px-2.5 py-1.5 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-on-surface hover:bg-surface-container-high disabled:opacity-40"
                >
                  {activeSource.paused ? (
                    <Play className="w-3 h-3 text-success" />
                  ) : (
                    <Pause className="w-3 h-3 text-warning" />
                  )}
                  <span>{activeSource.paused ? 'Resume' : 'Pause'}</span>
                </button>
                <button
                  type="button"
                  onClick={() => onBrowseSource(activeSource.id)}
                  className="btn-press inline-flex items-center gap-1.5 px-2.5 py-1.5 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-primary hover:bg-surface-container-high"
                >
                  <FolderOpen className="w-3.5 h-3.5" />
                  <span>Browse</span>
                </button>
                <button
                  type="button"
                  onClick={() => onQuerySource(activeSource.id)}
                  className="btn-press inline-flex items-center gap-1.5 px-2.5 py-1.5 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-secondary hover:bg-surface-container-high"
                >
                  <Terminal className="w-3.5 h-3.5" />
                  <span>Query</span>
                </button>
                {!activeSource.is_primary && (
                  <ConfirmButton
                    disabled={readOnly}
                    ariaLabel={`Remove source ${activeSource.name}`}
                    confirmLabel="Confirm Remove"
                    onConfirm={async () => {
                      const ok = await onRemoveSource(activeSource.id);
                      if (ok) onNavigatePool('sources', null);
                    }}
                    className="btn-press inline-flex items-center gap-1 px-2.5 py-1.5 rounded-sm bg-error-container/70 border border-error/35 text-xs font-medium text-on-error-container hover:bg-error-container disabled:opacity-40"
                    confirmClassName="btn-press inline-flex items-center gap-1 px-2.5 py-1.5 rounded-sm bg-error text-on-error text-xs font-semibold hover:opacity-90 disabled:opacity-40"
                  >
                    <Trash2 className="w-3.5 h-3.5" />
                    <span>Remove</span>
                  </ConfirmButton>
                )}
              </div>
            </div>

            {/* Source Stats Row */}
            <div className="grid grid-cols-2 sm:grid-cols-4 gap-2.5 pt-3 border-t border-outline-variant/80">
              <div className="rounded-sm bg-surface border border-outline-variant/70 px-3 py-2">
                <div className="text-[10.5px] text-on-surface-variant">Files</div>
                <div className="font-mono text-sm font-semibold text-on-surface tabular-nums mt-0.5">
                  {activeSourceFiles.length.toLocaleString()}
                </div>
              </div>
              <div className="rounded-sm bg-surface border border-outline-variant/70 px-3 py-2">
                <div className="text-[10.5px] text-on-surface-variant">
                  Total Size
                </div>
                <div className="font-mono text-sm font-semibold text-on-surface tabular-nums mt-0.5">
                  {formatBytes(activeSourceSize)}
                </div>
              </div>
              <div className="rounded-sm bg-surface border border-outline-variant/70 px-3 py-2">
                <div className="text-[10.5px] text-on-surface-variant">
                  Formats
                </div>
                <div className="font-mono text-xs text-primary truncate mt-1">
                  {activeSource.formats.length > 0
                    ? activeSource.formats.map((f) => formatLabel(f)).join(', ')
                    : '—'}
                </div>
              </div>
              <div className="rounded-sm bg-surface border border-outline-variant/70 px-3 py-2">
                <div className="text-[10.5px] text-on-surface-variant">
                  Last Synced
                </div>
                <div className="font-mono text-sm font-medium text-on-surface-variant tabular-nums mt-0.5">
                  <RelativeTime timestamp={activeSource.last_synced_at} />
                </div>
              </div>
            </div>
          </div>
        </div>

        {/* Scoped Exposure Rules Section */}
        <ExposureRulesPanel
          activeSource={activeSource}
          files={files}
          activeSourceFiles={activeSourceFiles}
          schemaFiles={schemaFiles}
          rules={rules}
          readOnly={readOnly}
          onCycleRuleAccess={onCycleRuleAccess}
          onAddRule={onAddRule}
          onUpdateRule={onUpdateRule}
          onDeleteRule={onDeleteRule}
          onOpenFile={onOpenFile}
          onNotify={onNotify}
        />
      </div>
    </div>
  );
}
