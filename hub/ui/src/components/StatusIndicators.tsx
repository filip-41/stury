import { useCallback, useEffect, useRef, useState } from 'react';
import { createPortal } from 'react-dom';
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

interface StatusIndicatorsProps {
  workspace: WorkspaceInfo | null;
  mcpConfig: McpConfigResponse | null;
  sources: SourceInfo[];
  fileCount: number;
  sseConnected: boolean;
  hasError?: boolean;
  placement?: 'right' | 'bottom-end';
  onJumpMcp: () => void;
  onSyncAll: () => Promise<void> | void;
}

export function StatusIndicators({
  workspace,
  mcpConfig,
  sources,
  fileCount,
  sseConnected,
  hasError = false,
  placement = 'right',
  onJumpMcp,
  onSyncAll,
}: StatusIndicatorsProps) {
  const [open, setOpen] = useState(false);
  const [syncing, setSyncing] = useState(false);
  const [coords, setCoords] = useState<{ left: number; top: number } | null>(null);
  const { copied: copiedUrl, copy } = useCopyFeedback(1400);
  const closeTimerRef = useRef<number | null>(null);
  const syncTimerRef = useRef<number | null>(null);
  const triggerRef = useRef<HTMLButtonElement | null>(null);
  const popoverRef = useRef<HTMLDivElement | null>(null);

  const POPOVER_W = 276;
  const POPOVER_EST_H = 310;

  const computeCoords = useCallback(() => {
    const el = triggerRef.current;
    if (!el) return;
    const rect = el.getBoundingClientRect();
    const pad = 10;
    if (placement === 'right') {
      const left = Math.min(rect.right + 10, window.innerWidth - POPOVER_W - pad);
      const top = Math.max(
        pad,
        Math.min(rect.bottom - POPOVER_EST_H, window.innerHeight - POPOVER_EST_H - pad),
      );
      setCoords({ left, top });
    } else {
      const left = Math.max(
        pad,
        Math.min(rect.right - POPOVER_W, window.innerWidth - POPOVER_W - pad),
      );
      const top = Math.min(rect.bottom + 8, window.innerHeight - POPOVER_EST_H - pad);
      setCoords({ left, top });
    }
  }, [placement]);

  const clearCloseTimer = () => {
    if (closeTimerRef.current !== null) {
      window.clearTimeout(closeTimerRef.current);
      closeTimerRef.current = null;
    }
  };

  const handleOpen = () => {
    clearCloseTimer();
    computeCoords();
    setOpen(true);
  };

  const handleScheduleClose = () => {
    clearCloseTimer();
    closeTimerRef.current = window.setTimeout(() => setOpen(false), 180);
  };

  useEffect(() => {
    if (!open) return;
    const onDocDown = (e: MouseEvent) => {
      const t = e.target as Node;
      if (
        triggerRef.current?.contains(t) ||
        popoverRef.current?.contains(t)
      ) {
        return;
      }
      setOpen(false);
    };
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') setOpen(false);
    };
    const onResize = () => computeCoords();
    document.addEventListener('mousedown', onDocDown);
    window.addEventListener('keydown', onKey);
    window.addEventListener('resize', onResize);
    return () => {
      document.removeEventListener('mousedown', onDocDown);
      window.removeEventListener('keydown', onKey);
      window.removeEventListener('resize', onResize);
    };
  }, [open, computeCoords]);

  useEffect(() => {
    return () => {
      if (closeTimerRef.current !== null) window.clearTimeout(closeTimerRef.current);
      if (syncTimerRef.current !== null) window.clearTimeout(syncTimerRef.current);
    };
  }, []);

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

  // Single overall health dot color
  const dotColor = hasError
    ? 'bg-error'
    : !sseConnected || syncing || pausedSources > 0
      ? 'bg-warning'
      : 'bg-success';

  const dotGlow = hasError
    ? 'shadow-[0_0_8px_rgba(251,113,133,0.6)]'
    : !sseConnected || syncing || pausedSources > 0
      ? 'shadow-[0_0_8px_rgba(251,191,36,0.55)]'
      : 'shadow-[0_0_8px_rgba(52,211,153,0.55)]';

  const statusLabel = hasError
    ? 'Workspace error'
    : syncing
      ? 'Syncing workspace'
      : !sseConnected
        ? 'Reconnecting live sync'
        : pausedSources > 0
          ? 'Online (source paused)'
          : 'All systems operational';

  return (
    <>
      <button
        ref={triggerRef}
        type="button"
        aria-label={`Hub status: ${statusLabel}`}
        title={statusLabel}
        onMouseEnter={handleOpen}
        onMouseLeave={handleScheduleClose}
        onClick={() => {
          if (open) {
            setOpen(false);
          } else {
            handleOpen();
          }
        }}
        className="relative w-8 h-8 flex items-center justify-center rounded-sm hover:bg-surface-container/60 transition-colors focus:outline-none focus-visible:ring-1 focus-visible:ring-primary"
      >
        <span className={`relative w-2 h-2 rounded-full ${dotColor} ${dotGlow}`}>
          {syncing && (
            <span className="absolute inset-0 rounded-full bg-warning animate-ping opacity-75" />
          )}
        </span>
      </button>

      {open &&
        coords &&
        createPortal(
          <div
            ref={popoverRef}
            onMouseEnter={clearCloseTimer}
            onMouseLeave={handleScheduleClose}
            style={{ left: coords.left, top: coords.top, width: POPOVER_W }}
            className="animate-popover-in fixed z-[65] max-h-[calc(100dvh-20px)] overflow-y-auto rounded-md border border-outline bg-surface-container shadow-2xl p-3 text-xs divide-y divide-outline-variant"
          >
            {/* MCP */}
            <div className="pb-2.5 space-y-2">
              <div className="flex items-center justify-between gap-2">
                <span className="inline-flex items-center gap-1.5 font-semibold text-on-surface">
                  <Radio className="w-3.5 h-3.5 text-secondary" />
                  <span>MCP</span>
                </span>
                <span className="font-mono text-[10.5px] text-on-surface-variant tabular-nums">
                  {enabledTools}/{totalTools} tools · HTTP + stdio
                </span>
              </div>
              <div className="rounded-sm bg-surface-container-low border border-outline-variant px-2 py-1 flex items-center justify-between gap-1.5">
                <code className="font-mono text-[10.5px] text-primary truncate">
                  {mcpUrl}
                </code>
                <button
                  type="button"
                  onClick={() => void copy(mcpUrl)}
                  title="Copy MCP URL"
                  className="p-0.5 rounded-xs text-on-surface-variant hover:text-primary shrink-0"
                >
                  {copiedUrl ? (
                    <Check className="w-3 h-3 text-success" />
                  ) : (
                    <Copy className="w-3 h-3" />
                  )}
                </button>
              </div>
              <button
                type="button"
                onClick={() => {
                  setOpen(false);
                  onJumpMcp();
                }}
                className="text-[11px] text-secondary hover:underline"
              >
                Open MCP Gateway →
              </button>
            </div>

            {/* Engine */}
            <div className="py-2.5 space-y-1.5">
              <div className="flex items-center justify-between gap-2">
                <span className="inline-flex items-center gap-1.5 font-semibold text-on-surface">
                  <Cpu className="w-3.5 h-3.5 text-primary" />
                  <span>Engine</span>
                </span>
                <span
                  className={`inline-flex items-center gap-1 font-mono text-[10px] ${
                    workspace?.read_only ? 'text-warning' : 'text-on-primary-container'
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
              <div className="flex items-center justify-between text-[11px]">
                <span className="text-on-surface-variant">libstury</span>
                <span className="font-mono text-on-surface">
                  v{workspace?.stury_version ?? '0.4.4'}
                </span>
              </div>
              {workspace?.root_path && (
                <div
                  className="font-mono text-[10.5px] text-on-surface-variant truncate"
                  title={workspace.root_path}
                >
                  {workspace.root_path}
                </div>
              )}
            </div>

            {/* Sync */}
            <div className="pt-2.5 space-y-2">
              <div className="flex items-center justify-between gap-2">
                <span className="inline-flex items-center gap-1.5 font-semibold text-on-surface">
                  <span
                    className={`w-1.5 h-1.5 rounded-full ${
                      sseConnected ? 'bg-success' : 'bg-warning'
                    }`}
                  />
                  <span>Sync</span>
                </span>
                <span className="font-mono text-[10.5px] text-on-surface-variant tabular-nums">
                  {fileCount} files · {activeSources} active
                  {pausedSources > 0 ? `, ${pausedSources} paused` : ''}
                </span>
              </div>
              <div className="flex items-center justify-between text-[11px] text-on-surface-variant">
                <span>
                  {autoSync ? 'Auto-watch on' : 'Manual sync'} ·{' '}
                  {latestSync ? (
                    <RelativeTime timestamp={latestSync} />
                  ) : (
                    'Ready'
                  )}
                </span>
                <button
                  type="button"
                  onClick={handleTriggerSync}
                  disabled={syncing}
                  className="inline-flex items-center gap-1 text-primary hover:underline disabled:opacity-50"
                >
                  <RefreshCw
                    className={`w-3 h-3 ${syncing ? 'animate-spin-smooth' : ''}`}
                  />
                  <span>Sync</span>
                </button>
              </div>
            </div>
          </div>,
          document.body,
        )}
    </>
  );
}
