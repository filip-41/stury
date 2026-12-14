import { useCallback, useEffect, useRef, useState } from 'react';
import { createPortal } from 'react-dom';
import {
  Cpu,
  Lock,
  Radio,
  RefreshCw,
  ShieldCheck,
} from 'lucide-react';
import type { McpConfigResponse, SourceInfo, WorkspaceInfo } from '../types';
import { getMcpHttpUrl } from '../api';
import { useAnchoredPopover } from '../hooks/useAnchoredPopover';
import { CopyButton } from './ui/CopyButton';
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
  const closeTimerRef = useRef<number | null>(null);
  const syncTimerRef = useRef<number | null>(null);
  const openedByHoverRef = useRef(false);
  const triggerRef = useRef<HTMLButtonElement | null>(null);

  const POPOVER_W = 276;

  const closePopover = useCallback(() => {
    openedByHoverRef.current = false;
    setOpen(false);
  }, []);

  const { popoverRef, coords } = useAnchoredPopover({
    open,
    onClose: closePopover,
    placement: placement === 'right' ? 'right-end' : 'bottom-end',
    anchorRef: triggerRef,
    estWidth: POPOVER_W,
    estHeight: 310,
    pad: 10,
    gap: placement === 'right' ? 10 : 8,
  });

  const clearCloseTimer = () => {
    if (closeTimerRef.current !== null) {
      window.clearTimeout(closeTimerRef.current);
      closeTimerRef.current = null;
    }
  };

  const handleOpen = (fromHover: boolean) => {
    clearCloseTimer();
    openedByHoverRef.current = fromHover;
    setOpen(true);
  };

  const handleScheduleClose = () => {
    if (!openedByHoverRef.current) return;
    clearCloseTimer();
    closeTimerRef.current = window.setTimeout(closePopover, 180);
  };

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
  const mcpUrl = getMcpHttpUrl(mcpConfig, workspace);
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
    if (syncing) return;
    setSyncing(true);
    void Promise.resolve(onSyncAll()).finally(() => {
      if (syncTimerRef.current !== null) window.clearTimeout(syncTimerRef.current);
      syncTimerRef.current = window.setTimeout(() => {
        syncTimerRef.current = null;
        setSyncing(false);
      }, 450);
    });
  };

  const healthState = hasError
    ? {
        dot: 'bg-error shadow-[0_0_8px_rgba(251,113,133,0.6)]',
        label: 'Workspace error',
      }
    : syncing
      ? {
          dot: 'bg-warning shadow-[0_0_8px_rgba(251,191,36,0.55)]',
          label: 'Syncing workspace',
        }
      : !sseConnected
        ? {
            dot: 'bg-warning shadow-[0_0_8px_rgba(251,191,36,0.55)]',
            label: 'Reconnecting live sync',
          }
        : pausedSources > 0
          ? {
              dot: 'bg-warning shadow-[0_0_8px_rgba(251,191,36,0.55)]',
              label: 'Online (source paused)',
            }
          : {
              dot: 'bg-success shadow-[0_0_8px_rgba(52,211,153,0.55)]',
              label: 'All systems operational',
            };

  return (
    <>
      <button
        ref={triggerRef}
        type="button"
        aria-label={`Hub status: ${healthState.label}`}
        aria-expanded={open}
        title={healthState.label}
        onPointerEnter={(e) => {
          if (e.pointerType !== 'mouse') return;
          if (!open) handleOpen(true);
          else clearCloseTimer();
        }}
        onPointerLeave={(e) => {
          if (e.pointerType !== 'mouse') return;
          handleScheduleClose();
        }}
        onClick={() => {
          if (!open) {
            handleOpen(false);
          } else if (openedByHoverRef.current) {
            // Pin hover-opened popover instead of closing it
            openedByHoverRef.current = false;
            clearCloseTimer();
          } else {
            setOpen(false);
          }
        }}
        className="relative w-8 h-8 flex items-center justify-center rounded-sm hover:bg-surface-container/60 transition-colors"
      >
        <span className={`relative w-2 h-2 rounded-full ${healthState.dot}`}>
          {syncing && (
            <span className="animate-sync-ring absolute inset-0 rounded-full bg-warning" />
          )}
        </span>
      </button>

      {open &&
        coords &&
        createPortal(
          <div
            ref={popoverRef}
            onPointerEnter={(e) => {
              if (e.pointerType === 'mouse') clearCloseTimer();
            }}
            onPointerLeave={(e) => {
              if (e.pointerType === 'mouse') handleScheduleClose();
            }}
            style={{ left: coords.left, top: coords.top, width: POPOVER_W }}
            className={`${
              placement === 'right'
                ? 'animate-popover-right'
                : 'animate-popover-down-end'
            } fixed z-50 max-h-[calc(100dvh-20px)] overflow-y-auto rounded-md border border-outline bg-surface-container shadow-2xl p-3 text-xs divide-y divide-outline-variant`}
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
                <CopyButton
                  text={mcpUrl}
                  title="Copy MCP URL"
                  durationMs={1400}
                  iconClassName="w-3 h-3"
                  checkClassName="text-success"
                  className="p-0.5 rounded-xs text-on-surface-variant hover:text-primary shrink-0"
                />
              </div>
              <button
                type="button"
                onClick={() => {
                  openedByHoverRef.current = false;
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
                  {workspace?.stury_version ? `v${workspace.stury_version}` : '—'}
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
                  {autoSync
                    ? sseConnected
                      ? 'Auto-watch on'
                      : 'Reconnecting...'
                    : 'Manual sync'}{' '}
                  ·{' '}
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
