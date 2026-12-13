import { useEffect, useRef, useState } from 'react';
import {
  Check,
  Copy,
  Cpu,
  Lock,
  Radio,
  RefreshCw,
  ShieldCheck,
} from 'lucide-react';
import type { McpConfigResponse, SourceInfo, WorkspaceInfo } from '../types';
import { useCopyFeedback } from '../hooks/useCopyFeedback';
import { RelativeTime } from './ui/RelativeTime';

type IndicatorKey = 'mcp' | 'engine' | 'sync';

interface StatusIndicatorsProps {
  workspace: WorkspaceInfo | null;
  mcpConfig: McpConfigResponse | null;
  sources: SourceInfo[];
  fileCount: number;
  sseConnected: boolean;
  onJumpMcp: () => void;
  onSyncAll: () => Promise<void> | void;
}

export function StatusIndicators({
  workspace,
  mcpConfig,
  sources,
  fileCount,
  sseConnected,
  onJumpMcp,
  onSyncAll,
}: StatusIndicatorsProps) {
  const [openKey, setOpenKey] = useState<IndicatorKey | null>(null);
  const [syncing, setSyncing] = useState(false);
  const { copied: copiedUrl, copy } = useCopyFeedback(1400);
  const closeTimerRef = useRef<number | null>(null);
  const syncTimerRef = useRef<number | null>(null);
  const wrapRef = useRef<HTMLDivElement | null>(null);

  useEffect(() => {
    const onDocClick = (e: MouseEvent) => {
      if (wrapRef.current && !wrapRef.current.contains(e.target as Node)) {
        setOpenKey(null);
      }
    };
    document.addEventListener('mousedown', onDocClick);
    return () => {
      document.removeEventListener('mousedown', onDocClick);
      if (closeTimerRef.current !== null) window.clearTimeout(closeTimerRef.current);
      if (syncTimerRef.current !== null) window.clearTimeout(syncTimerRef.current);
    };
  }, []);

  const clearCloseTimer = () => {
    if (closeTimerRef.current !== null) {
      window.clearTimeout(closeTimerRef.current);
      closeTimerRef.current = null;
    }
  };

  const handleEnter = (key: IndicatorKey) => {
    clearCloseTimer();
    setOpenKey(key);
  };

  const handleLeave = () => {
    clearCloseTimer();
    closeTimerRef.current = window.setTimeout(() => setOpenKey(null), 160);
  };

  const enabledTools =
    workspace?.mcp_enabled_tools ?? mcpConfig?.enabled_tools.length ?? 0;
  const totalTools =
    workspace?.mcp_total_tools ?? mcpConfig?.tools.length ?? enabledTools;
  const mcpUrl = `${window.location.origin}${mcpConfig?.endpoint_path ?? workspace?.mcp_endpoint ?? '/mcp'}`;
  const activeSources = sources.filter((s) => !s.paused).length;
  const pausedSources = sources.length - activeSources;
  const autoSync = mcpConfig?.auto_sync ?? workspace?.auto_sync ?? true;

  const latestSync =
    workspace?.last_synced_at ??
    sources.reduce<number>(
      (max, s) => (s.last_synced_at > max ? s.last_synced_at : max),
      0,
    );

  const handleTriggerSync = () => {
    setSyncing(true);
    void Promise.resolve(onSyncAll()).finally(() => {
      if (syncTimerRef.current !== null) window.clearTimeout(syncTimerRef.current);
      syncTimerRef.current = window.setTimeout(() => {
        syncTimerRef.current = null;
        setSyncing(false);
      }, 450);
    });
  };

  const pillBase =
    'flex-1 min-w-0 inline-flex items-center justify-center gap-1.5 px-2 py-1.5 rounded-sm border text-[11px] font-medium transition-colors cursor-pointer select-none';

  return (
    <div
      ref={wrapRef}
      onMouseLeave={handleLeave}
      className="relative pt-2.5 border-t border-outline-variant shrink-0"
    >
      {/* Hover / Click Popover anchored above the indicator row */}
      {openKey && (
        <div
          onMouseEnter={clearCloseTimer}
          onMouseLeave={handleLeave}
          className="animate-popover-in absolute bottom-full left-0 right-0 mb-2 z-40 rounded-md border border-outline bg-surface-container shadow-2xl p-3 text-xs"
        >
          {openKey === 'mcp' && (
            <div className="space-y-2.5">
              <div className="flex items-center justify-between gap-2">
                <div className="flex items-center gap-1.5 font-semibold text-on-surface">
                  <Radio className="w-3.5 h-3.5 text-secondary" />
                  <span>MCP Gateway</span>
                </div>
                <span className="inline-flex items-center gap-1 text-[10px] font-mono px-1.5 py-0.5 rounded-xs bg-success-container text-on-success-container border border-success/30">
                  <span className="w-1.5 h-1.5 rounded-full bg-success" />
                  HTTP + stdio
                </span>
              </div>

              <div className="rounded-sm bg-surface-container-low border border-outline-variant px-2 py-1.5 flex items-center justify-between gap-1.5">
                <code className="font-mono text-[11px] text-primary truncate">
                  {mcpUrl}
                </code>
                <button
                  type="button"
                  onClick={() => void copy(mcpUrl)}
                  title="Copy MCP URL"
                  className="p-1 rounded-xs text-on-surface-variant hover:text-primary hover:bg-surface-container transition-colors shrink-0"
                >
                  {copiedUrl ? (
                    <Check className="w-3 h-3 text-success" />
                  ) : (
                    <Copy className="w-3 h-3" />
                  )}
                </button>
              </div>

              <div className="flex items-center justify-between text-[11px] text-on-surface-variant">
                <span>Enabled tools</span>
                <span className="font-mono text-on-surface tabular-nums">
                  {enabledTools} / {totalTools}
                </span>
              </div>

              <button
                type="button"
                onClick={() => {
                  setOpenKey(null);
                  onJumpMcp();
                }}
                className="btn-press w-full py-1.5 rounded-sm bg-secondary-container text-on-secondary-container border border-secondary/35 text-[11px] font-medium hover:bg-secondary/25"
              >
                Open MCP Gateway →
              </button>
            </div>
          )}

          {openKey === 'engine' && (
            <div className="space-y-2">
              <div className="flex items-center justify-between gap-2">
                <div className="flex items-center gap-1.5 font-semibold text-on-surface">
                  <Cpu className="w-3.5 h-3.5 text-primary" />
                  <span>Stury Engine</span>
                </div>
                <span
                  className={`inline-flex items-center gap-1 text-[10px] font-mono px-1.5 py-0.5 rounded-xs border ${
                    workspace?.read_only
                      ? 'bg-warning-container text-on-warning-container border-warning/35'
                      : 'bg-primary-container text-on-primary-container border-primary/35'
                  }`}
                >
                  {workspace?.read_only ? (
                    <>
                      <Lock className="w-2.5 h-2.5" />
                      read-only
                    </>
                  ) : (
                    <>
                      <ShieldCheck className="w-2.5 h-2.5" />
                      read-write
                    </>
                  )}
                </span>
              </div>

              <div className="space-y-1 text-[11px]">
                <div className="flex items-center justify-between">
                  <span className="text-on-surface-variant">stury-hub</span>
                  <span className="font-mono text-on-surface">
                    v{workspace?.hub_version ?? workspace?.stury_version ?? '0.4.4'}
                  </span>
                </div>
                <div className="flex items-center justify-between">
                  <span className="text-on-surface-variant">libstury</span>
                  <span className="font-mono text-primary">
                    v{workspace?.stury_version ?? '0.4.4'}
                  </span>
                </div>
                <div className="pt-1 border-t border-outline-variant/60">
                  <div className="text-on-surface-variant text-[10px] mb-0.5">
                    Workspace Root
                  </div>
                  <div
                    className="font-mono text-[10.5px] text-on-surface break-all bg-surface-container-low rounded-xs px-2 py-1 border border-outline-variant/70"
                    title={workspace?.root_path ?? workspace?.name}
                  >
                    {workspace?.root_path ?? workspace?.name ?? '—'}
                  </div>
                </div>
              </div>
            </div>
          )}

          {openKey === 'sync' && (
            <div className="space-y-2.5">
              <div className="flex items-center justify-between gap-2">
                <div className="flex items-center gap-1.5 font-semibold text-on-surface">
                  <RefreshCw
                    className={`w-3.5 h-3.5 text-success ${
                      syncing ? 'animate-spin-smooth' : ''
                    }`}
                  />
                  <span>Index Sync</span>
                </div>
                <span
                  className={`text-[10px] font-mono px-1.5 py-0.5 rounded-xs border ${
                    sseConnected && autoSync
                      ? 'bg-success-container text-on-success-container border-success/35'
                      : 'bg-warning-container text-on-warning-container border-warning/35'
                  }`}
                >
                  {sseConnected && autoSync
                    ? 'Live SSE'
                    : !autoSync
                      ? 'Manual'
                      : 'Reconnecting'}
                </span>
              </div>

              <div className="space-y-1 text-[11px]">
                <div className="flex items-center justify-between">
                  <span className="text-on-surface-variant">Indexed files</span>
                  <span className="font-mono text-on-surface tabular-nums">
                    {fileCount.toLocaleString()}
                  </span>
                </div>
                <div className="flex items-center justify-between">
                  <span className="text-on-surface-variant">Active sources</span>
                  <span className="font-mono text-on-surface tabular-nums">
                    {activeSources} / {sources.length}
                    {pausedSources > 0 ? ` (${pausedSources} paused)` : ''}
                  </span>
                </div>
                <div className="flex items-center justify-between">
                  <span className="text-on-surface-variant">Last synced</span>
                  <RelativeTime
                    timestamp={latestSync}
                    className="font-mono text-on-surface-variant tabular-nums"
                  />
                </div>
              </div>

              <button
                type="button"
                disabled={syncing}
                onClick={handleTriggerSync}
                className="btn-press w-full inline-flex items-center justify-center gap-1.5 py-1.5 rounded-sm bg-surface-container-high border border-outline-variant text-on-surface hover:text-primary text-[11px] font-medium disabled:opacity-50"
              >
                <RefreshCw
                  className={`w-3 h-3 ${syncing ? 'animate-spin-smooth text-primary' : ''}`}
                />
                <span>{syncing ? 'Syncing...' : 'Sync Now'}</span>
              </button>
            </div>
          )}
        </div>
      )}

      {/* Three Compact Status Indicator Pills */}
      <div className="flex items-center gap-1.5">
        <button
          type="button"
          onMouseEnter={() => handleEnter('mcp')}
          onClick={() => {
            if (openKey === 'mcp') {
              onJumpMcp();
              setOpenKey(null);
            } else {
              setOpenKey('mcp');
            }
          }}
          className={`${pillBase} ${
            openKey === 'mcp'
              ? 'bg-surface-container-high border-secondary/50 text-on-surface'
              : 'bg-surface border-outline-variant/80 text-on-surface-variant hover:text-on-surface hover:border-outline'
          }`}
        >
          <span
            className={`w-1.5 h-1.5 rounded-full shrink-0 ${
              enabledTools > 0 ? 'bg-secondary' : 'bg-outline'
            }`}
          />
          <span className="truncate">MCP</span>
        </button>

        <button
          type="button"
          onMouseEnter={() => handleEnter('engine')}
          onClick={() => setOpenKey((k) => (k === 'engine' ? null : 'engine'))}
          className={`${pillBase} ${
            openKey === 'engine'
              ? 'bg-surface-container-high border-primary/50 text-on-surface'
              : 'bg-surface border-outline-variant/80 text-on-surface-variant hover:text-on-surface hover:border-outline'
          }`}
        >
          <span className="w-1.5 h-1.5 rounded-full bg-primary shrink-0" />
          <span className="truncate">Engine</span>
        </button>

        <button
          type="button"
          onMouseEnter={() => handleEnter('sync')}
          onClick={() => setOpenKey((k) => (k === 'sync' ? null : 'sync'))}
          className={`${pillBase} ${
            openKey === 'sync'
              ? 'bg-surface-container-high border-success/50 text-on-surface'
              : 'bg-surface border-outline-variant/80 text-on-surface-variant hover:text-on-surface hover:border-outline'
          }`}
        >
          <span
            className={`w-1.5 h-1.5 rounded-full shrink-0 ${
              sseConnected && autoSync ? 'bg-success' : 'bg-warning'
            }`}
          />
          <span className="truncate">Sync</span>
        </button>
      </div>
    </div>
  );
}
