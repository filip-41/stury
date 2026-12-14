import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from 'react';
import { createPortal } from 'react-dom';
import {
  ChevronDown,
  ChevronRight,
  FileSpreadsheet,
  Folder,
  FolderOpen,
  Info,
  Layers,
  Search,
  Sparkles,
  Table2,
  X,
} from 'lucide-react';
import type { FileEntry, InspectInfo } from '../types';
import { formatBytes, inspectFile } from '../api';
import {
  formatBadgeClass,
  formatDotColor,
  formatLabel,
} from '../formats';
import { hasOpenModal } from './ui/Modal';
import { createShortcut, serializeShortcutDrag } from '../shell/shortcuts';

// Module-level inspect LRU cache across hovers & section switches (capped at 200)
const INSPECT_CACHE_MAX = 200;
const inspectCache = new Map<string, InspectInfo>();

function getCachedInspect(path: string): InspectInfo | undefined {
  const hit = inspectCache.get(path);
  if (!hit) return undefined;
  inspectCache.delete(path);
  inspectCache.set(path, hit);
  return hit;
}

function setCachedInspect(path: string, info: InspectInfo): void {
  if (inspectCache.has(path)) {
    inspectCache.delete(path);
  } else if (inspectCache.size >= INSPECT_CACHE_MAX) {
    const oldest = inspectCache.keys().next().value;
    if (oldest !== undefined) inspectCache.delete(oldest);
  }
  inspectCache.set(path, info);
}

export function invalidateInspectCache(path?: string) {
  if (path) inspectCache.delete(path);
  else inspectCache.clear();
}

interface FileTreeNavProps {
  files: FileEntry[];
  mountedSourceIds?: Set<string>;
  selectedPath: string | null;
  openTabs?: string[];
  inspectInfo: InspectInfo | null;
  activeSheet: string | undefined;
  activeTable: string | undefined;
  sidebarCollapsed?: boolean;
  enableShortcutDrag?: boolean;
  onShortcutDragStateChange?: (dragging: boolean) => void;
  onSelect: (path: string) => void;
  onSelectSheet: (sheet: string) => void;
  onSelectTable: (table: string) => void;
}

interface HoverPopoverState {
  file: FileEntry;
  anchorTop: number;
  anchorRight: number;
  top: number;
  left: number;
  pinned?: boolean;
}

export function FileTreeNav({
  files,
  mountedSourceIds,
  selectedPath,
  openTabs = [],
  inspectInfo,
  activeSheet,
  activeTable,
  sidebarCollapsed = false,
  enableShortcutDrag = false,
  onShortcutDragStateChange,
  onSelect,
  onSelectSheet,
  onSelectTable,
}: FileTreeNavProps) {
  const [search, setSearch] = useState('');
  const [collapsed, setCollapsed] = useState<Record<string, boolean>>({});
  const [popover, setPopover] = useState<HoverPopoverState | null>(null);
  const [popoverData, setPopoverData] = useState<InspectInfo | null>(null);
  const [popoverLoading, setPopoverLoading] = useState(false);
  const [popoverError, setPopoverError] = useState<string | null>(null);

  const hoverTimerRef = useRef<number | null>(null);
  const closeTimerRef = useRef<number | null>(null);
  const abortRef = useRef<AbortController | null>(null);
  const popoverElRef = useRef<HTMLDivElement | null>(null);
  const openTabSet = useMemo(() => new Set(openTabs), [openTabs]);

  // Seed cache whenever parent already loaded inspectInfo for selectedPath
  useEffect(() => {
    if (selectedPath && inspectInfo) {
      setCachedInspect(selectedPath, inspectInfo);
    }
  }, [selectedPath, inspectInfo]);

  // Cleanup timers & in-flight inspect request on unmount
  useEffect(() => {
    return () => {
      if (hoverTimerRef.current !== null) {
        window.clearTimeout(hoverTimerRef.current);
      }
      if (closeTimerRef.current !== null) {
        window.clearTimeout(closeTimerRef.current);
      }
      abortRef.current?.abort();
    };
  }, []);

  const cancelHoverWork = useCallback(() => {
    if (hoverTimerRef.current !== null) {
      window.clearTimeout(hoverTimerRef.current);
      hoverTimerRef.current = null;
    }
    if (closeTimerRef.current !== null) {
      window.clearTimeout(closeTimerRef.current);
      closeTimerRef.current = null;
    }
    abortRef.current?.abort();
    abortRef.current = null;
  }, []);

  // Dismiss any open popover immediately when desktop sidebar collapses
  useEffect(() => {
    if (sidebarCollapsed) {
      cancelHoverWork();
      setPopover(null);
    }
  }, [sidebarCollapsed, cancelHoverWork]);

  // Dismiss pinned popover on Escape (capture phase, respecting open modals) or outside pointerdown
  useEffect(() => {
    if (!popover?.pinned) return;
    const onKey = (e: KeyboardEvent) => {
      if (hasOpenModal()) return;
      if (e.key === 'Escape') {
        e.preventDefault();
        e.stopPropagation();
        e.stopImmediatePropagation();
        cancelHoverWork();
        setPopover(null);
      }
    };
    const onPointerDown = (e: PointerEvent) => {
      const target = e.target as HTMLElement | null;
      if (popoverElRef.current && target && popoverElRef.current.contains(target)) {
        return;
      }
      if (target?.closest('[data-inspect-trigger="true"]')) {
        return;
      }
      cancelHoverWork();
      setPopover(null);
    };
    window.addEventListener('keydown', onKey, true);
    document.addEventListener('pointerdown', onPointerDown);
    return () => {
      window.removeEventListener('keydown', onKey, true);
      document.removeEventListener('pointerdown', onPointerDown);
    };
  }, [popover?.pinned, cancelHoverWork]);

  const reclampPopover = useCallback(() => {
    const el = popoverElRef.current;
    if (!el) return;
    setPopover((prev) => {
      if (!prev) return prev;
      const pad = 12;
      const viewportH = window.innerHeight;
      const viewportW = window.innerWidth;
      const measuredH = el.offsetHeight || 260;
      const measuredW = el.offsetWidth || Math.min(304, viewportW - 24);
      const preferredLeft =
        prev.anchorRight + 10 + measuredW <= viewportW - pad
          ? prev.anchorRight + 10
          : viewportW - measuredW - pad;
      const nextLeft = Math.max(
        pad,
        Math.min(preferredLeft, viewportW - measuredW - pad),
      );
      const nextTop = Math.max(
        pad,
        Math.min(prev.anchorTop - 12, viewportH - measuredH - pad),
      );
      if (nextLeft === prev.left && nextTop === prev.top) return prev;
      return { ...prev, left: nextLeft, top: nextTop };
    });
  }, []);

  // Re-measure & re-clamp inspect popover once async metadata finishes loading
  useLayoutEffect(() => {
    if (!popover) return;
    reclampPopover();
  }, [popover, popoverData, popoverLoading, popoverError, reclampPopover]);

  // Keep open inspect popover clamped on viewport resize
  const popoverOpen = Boolean(popover);
  useEffect(() => {
    if (!popoverOpen) return;
    window.addEventListener('resize', reclampPopover);
    return () => window.removeEventListener('resize', reclampPopover);
  }, [popoverOpen, reclampPopover]);

  const loadInspectForPopover = (file: FileEntry) => {
    // Always abort any previous in-flight request, even on cache hit
    abortRef.current?.abort();
    abortRef.current = null;

    const cached = getCachedInspect(file.path);
    if (cached) {
      setPopoverData(cached);
      setPopoverLoading(false);
      setPopoverError(null);
      return;
    }

    const ctrl = new AbortController();
    abortRef.current = ctrl;
    setPopoverData(null);
    setPopoverError(null);
    setPopoverLoading(true);
    inspectFile(file.path, ctrl.signal)
      .then((info) => {
        if (ctrl.signal.aborted) return;
        setCachedInspect(file.path, info);
        setPopoverData(info);
      })
      .catch((e) => {
        if (ctrl.signal.aborted) return;
        setPopoverError(e instanceof Error ? e.message : String(e));
      })
      .finally(() => {
        if (!ctrl.signal.aborted) setPopoverLoading(false);
      });
  };

  const openPopoverAt = (
    file: FileEntry,
    rect: DOMRect,
    pinned = false,
  ) => {
    if (hoverTimerRef.current !== null) {
      window.clearTimeout(hoverTimerRef.current);
      hoverTimerRef.current = null;
    }
    if (closeTimerRef.current !== null) {
      window.clearTimeout(closeTimerRef.current);
      closeTimerRef.current = null;
    }
    const viewportH = window.innerHeight;
    const viewportW = window.innerWidth;
    const popW = Math.min(304, viewportW - 24);
    const estH = Math.min(300, viewportH - 24);
    const preferredLeft =
      rect.right + 10 + popW <= viewportW - 12
        ? rect.right + 10
        : viewportW - popW - 12;
    const left = Math.max(12, Math.min(preferredLeft, viewportW - popW - 12));
    const top = Math.max(12, Math.min(rect.top - 12, viewportH - estH - 12));
    setPopover({
      file,
      anchorTop: rect.top,
      anchorRight: rect.right,
      top,
      left,
      pinned,
    });
    loadInspectForPopover(file);
  };

  const scheduleHoverOpen = (file: FileEntry, el: HTMLElement) => {
    if (popover?.pinned) return;
    if (closeTimerRef.current !== null) {
      window.clearTimeout(closeTimerRef.current);
      closeTimerRef.current = null;
    }
    if (hoverTimerRef.current !== null) {
      window.clearTimeout(hoverTimerRef.current);
    }
    hoverTimerRef.current = window.setTimeout(() => {
      hoverTimerRef.current = null;
      if (!el.isConnected) return;
      openPopoverAt(file, el.getBoundingClientRect(), false);
    }, 220);
  };

  const scheduleHoverClose = () => {
    if (popover?.pinned) return;
    if (hoverTimerRef.current !== null) {
      window.clearTimeout(hoverTimerRef.current);
      hoverTimerRef.current = null;
    }
    if (closeTimerRef.current !== null) {
      window.clearTimeout(closeTimerRef.current);
    }
    closeTimerRef.current = window.setTimeout(() => {
      closeTimerRef.current = null;
      abortRef.current?.abort();
      abortRef.current = null;
      setPopover(null);
    }, 140);
  };

  const grouped = useMemo(() => {
    const q = search.trim().toLowerCase();
    const filtered = q
      ? files.filter(
          (f) =>
            f.path.toLowerCase().includes(q) ||
            f.format.toLowerCase().includes(q),
        )
      : files;

    const groups = new Map<string, FileEntry[]>();
    for (const f of filtered) {
      const idx = f.path.lastIndexOf('/');
      const dir = idx >= 0 ? f.path.slice(0, idx) : '';
      const arr = groups.get(dir) ?? [];
      arr.push(f);
      groups.set(dir, arr);
    }
    return Array.from(groups.entries()).sort(([a], [b]) => a.localeCompare(b));
  }, [files, search]);

  const sheets = inspectInfo?.sheets ?? [];
  const tables = useMemo(
    () =>
      sheets.flatMap((sh) =>
        (sh.tables ?? []).map((t) => ({ ...t, sheetName: sh.name })),
      ),
    [sheets],
  );
  const currentSheet = activeTable
    ? undefined
    : (activeSheet ?? sheets[0]?.name);

  const toggleDir = (dir: string) => {
    setCollapsed((prev) => ({ ...prev, [dir]: !prev[dir] }));
  };

  const extractColumns = (info: InspectInfo | null): string[] => {
    if (!info) return [];
    if (info.columns && info.columns.length > 0) {
      return info.columns
        .map((c) =>
          typeof c === 'string' ? c : String(c.name ?? c.path ?? ''),
        )
        .filter(Boolean);
    }
    if (info.sheets && info.sheets[0]?.headers?.length) {
      return info.sheets[0].headers;
    }
    return [];
  };

  const popColumns = extractColumns(popoverData);
  const popKeys = popoverData?.keys ?? [];

  return (
    <div className="flex flex-col gap-3 min-h-0 flex-1">
      {/* Inline quick filter */}
      <div className="relative shrink-0">
        <Search className="w-3.5 h-3.5 text-on-surface-variant absolute left-2.5 top-1/2 -translate-y-1/2 pointer-events-none" />
        <input
          type="text"
          value={search}
          onChange={(e) => setSearch(e.target.value)}
          placeholder="Filter files..."
          className="w-full pl-8 pr-2.5 py-1.5 text-xs bg-surface border border-outline-variant rounded-sm text-on-surface placeholder:text-on-surface-variant/70 focus:outline-none focus:border-primary/60 transition-colors"
        />
      </div>

      {/* Folder-grouped file list */}
      <div
        onScroll={() => {
          if (!popover?.pinned) {
            cancelHoverWork();
            if (popover) setPopover(null);
          }
        }}
        className="flex flex-col gap-0.5 flex-1 min-h-0 overflow-y-auto pr-0.5"
      >
        <div className="px-2 py-1 flex items-center justify-between">
          <span className="font-label text-[11px] font-medium text-on-surface-variant">
            Workspace Files
          </span>
          <span className="font-mono text-[11px] text-on-surface-variant tabular-nums">
            {files.length}
          </span>
        </div>

        {grouped.length === 0 ? (
          <div className="px-2 py-6 text-center text-xs text-on-surface-variant">
            No matching files
          </div>
        ) : (
          grouped.map(([dir, entries]) => {
            const isClosed = Boolean(collapsed[dir]);
            return (
              <div key={dir || '__root__'} className="flex flex-col gap-0.5">
                {dir !== '' && (
                  <button
                    type="button"
                    onClick={() => toggleDir(dir)}
                    className="w-full flex items-center gap-1.5 px-2 py-1 text-[11px] font-medium text-on-surface-variant hover:text-on-surface rounded-sm hover:bg-surface-container/60 transition-colors"
                  >
                    {isClosed ? (
                      <ChevronRight className="w-3 h-3 shrink-0" />
                    ) : (
                      <ChevronDown className="w-3 h-3 shrink-0" />
                    )}
                    {isClosed ? (
                      <Folder className="w-3.5 h-3.5 shrink-0 text-on-surface-variant/80" />
                    ) : (
                      <FolderOpen className="w-3.5 h-3.5 shrink-0 text-secondary" />
                    )}
                    <span className="truncate font-mono">{dir}</span>
                    {mountedSourceIds?.has(dir.split('/')[0]) && (
                      <span className="ml-auto font-mono text-[9px] uppercase text-secondary shrink-0">
                        mount
                      </span>
                    )}
                  </button>
                )}
                {!isClosed &&
                  entries.map((file) => {
                    const name = file.path.includes('/')
                      ? file.path.slice(file.path.lastIndexOf('/') + 1)
                      : file.path;
                    const active = file.path === selectedPath;
                    const isOpen = openTabSet.has(file.path);
                    return (
                      <div
                        key={file.path}
                        draggable={enableShortcutDrag}
                        onDragStart={
                          enableShortcutDrag
                            ? (e) => {
                                cancelHoverWork();
                                setPopover(null);
                                serializeShortcutDrag(
                                  e.dataTransfer,
                                  createShortcut('file', file.path, name, file.path),
                                );
                                onShortcutDragStateChange?.(true);
                              }
                            : undefined
                        }
                        onDragEnd={
                          enableShortcutDrag
                            ? () => onShortcutDragStateChange?.(false)
                            : undefined
                        }
                        onPointerEnter={(e) => {
                          if (e.pointerType !== 'mouse') return;
                          scheduleHoverOpen(file, e.currentTarget);
                        }}
                        onPointerLeave={(e) => {
                          if (e.pointerType !== 'mouse') return;
                          scheduleHoverClose();
                        }}
                        className={`group flex items-center gap-1 rounded-sm transition-colors ${
                          enableShortcutDrag ? 'cursor-grab active:cursor-grabbing' : ''
                        } ${
                          dir !== '' ? 'pl-4 pr-1' : 'px-1.5'
                        } ${
                          active
                            ? 'bg-surface-container text-primary font-medium'
                            : 'text-on-surface-variant hover:bg-surface-container/60 hover:text-on-surface'
                        }`}
                      >
                        <button
                          type="button"
                          onClick={() => {
                            cancelHoverWork();
                            setPopover(null);
                            onSelect(file.path);
                          }}
                          className="flex-1 min-w-0 flex items-center gap-1.5 py-1.5 text-left"
                        >
                          <span
                            className="w-1.5 h-1.5 rounded-full shrink-0"
                            style={{
                              backgroundColor: formatDotColor(file.format),
                              opacity: active || isOpen ? 1 : 0.65,
                            }}
                          />
                          <span
                            className={`font-mono text-mono-sm truncate ${
                              active ? 'text-primary' : 'text-on-surface'
                            }`}
                          >
                            {name}
                          </span>
                        </button>

                        <span className="font-mono text-[9.5px] text-on-surface-variant/80 shrink-0 uppercase">
                          {formatLabel(file.format)}
                        </span>

                        {/* Touch / Explicit Inspect info icon */}
                        <button
                          type="button"
                          data-inspect-trigger="true"
                          aria-label={`Inspect ${name}`}
                          title="Inspect file metadata"
                          onClick={(e) => {
                            e.stopPropagation();
                            const rowEl = e.currentTarget.parentElement;
                            if (!rowEl) return;
                            if (
                              popover?.pinned &&
                              popover.file.path === file.path
                            ) {
                              setPopover(null);
                            } else {
                              openPopoverAt(
                                file,
                                rowEl.getBoundingClientRect(),
                                true,
                              );
                            }
                          }}
                          className={`min-w-[32px] min-h-[32px] md:min-w-0 md:min-h-0 p-1.5 md:p-1 rounded-xs transition-opacity shrink-0 flex items-center justify-center ${
                            popover?.file.path === file.path
                              ? 'opacity-100 text-primary bg-surface-container-high'
                              : 'opacity-70 md:opacity-0 md:group-hover:opacity-100 focus:opacity-100 text-on-surface-variant hover:text-primary'
                          }`}
                        >
                          <Info className="w-3.5 h-3.5 md:w-3 md:h-3" />
                        </button>
                      </div>
                    );
                  })}
              </div>
            );
          })
        )}
      </div>

      {/* Contextual Workbook Sheets & Tables quick jumps (XLSX/XLSM/ODS) */}
      {(sheets.length > 1 || tables.length > 0) && (
        <div className="pt-2 border-t border-outline-variant flex flex-col gap-1 shrink-0 max-h-40 overflow-y-auto">
          <span className="px-2 py-0.5 font-label text-[11px] text-on-surface-variant">
            Workbook Structure
          </span>
          {sheets.map((sh) => {
            const active = !activeTable && sh.name === currentSheet;
            return (
              <button
                key={`sh:${sh.name}`}
                type="button"
                onClick={() => onSelectSheet(sh.name)}
                className={`flex items-center justify-between gap-1.5 px-2 py-1 rounded-sm text-left transition-colors ${
                  active
                    ? 'bg-surface-container text-primary'
                    : 'text-on-surface-variant hover:bg-surface-container/60 hover:text-on-surface'
                }`}
              >
                <span className="flex items-center gap-1.5 min-w-0">
                  <FileSpreadsheet className="w-3.5 h-3.5 shrink-0 opacity-80" />
                  <span className="font-body text-body-sm truncate">
                    {sh.name}
                  </span>
                </span>
                <span className="font-mono text-[11px] text-on-surface-variant tabular-nums shrink-0">
                  {sh.row_count}
                </span>
              </button>
            );
          })}
          {tables.map((tbl) => {
            const active = activeTable === tbl.name;
            return (
              <button
                key={`tbl:${tbl.name}`}
                type="button"
                onClick={() => onSelectTable(tbl.name)}
                className={`flex items-center justify-between gap-1.5 px-2 py-1 rounded-sm text-left transition-colors ${
                  active
                    ? 'bg-surface-container text-secondary'
                    : 'text-on-surface-variant hover:bg-surface-container/60 hover:text-on-surface'
                }`}
              >
                <span className="flex items-center gap-1.5 min-w-0">
                  <Table2 className="w-3.5 h-3.5 shrink-0 text-secondary" />
                  <span className="font-mono text-mono-sm truncate">
                    {tbl.display_name ?? tbl.name}
                  </span>
                </span>
                <span className="font-mono text-[10px] text-on-surface-variant shrink-0">
                  {tbl.ref}
                </span>
              </button>
            );
          })}
        </div>
      )}

      {/* Portaled Inspect Hover / Tap Popover (never trapped by drawer transform) */}
      {popover &&
        createPortal(
          <div
            ref={popoverElRef}
            role="dialog"
            aria-label={`Inspect ${popover.file.path}`}
            style={{ top: popover.top, left: popover.left }}
            onPointerEnter={(e) => {
              if (e.pointerType !== 'mouse') return;
              if (closeTimerRef.current !== null) {
                window.clearTimeout(closeTimerRef.current);
                closeTimerRef.current = null;
              }
            }}
            onPointerLeave={(e) => {
              if (e.pointerType !== 'mouse') return;
              scheduleHoverClose();
            }}
            className="animate-popover-right fixed z-50 w-[304px] max-w-[calc(100vw-24px)] max-h-[calc(100dvh-24px)] overflow-y-auto rounded-md border border-outline bg-surface-container/98 backdrop-blur-md shadow-2xl p-3 text-xs space-y-2.5"
          >
            {/* Header */}
            <div className="flex items-start justify-between gap-2 pb-2 border-b border-outline-variant/80">
              <div className="min-w-0">
                <div className="font-mono text-xs font-semibold text-on-surface truncate">
                  {popover.file.path.split('/').pop()}
                </div>
                <div className="font-mono text-[10.5px] text-on-surface-variant truncate mt-0.5">
                  {popover.file.path}
                </div>
              </div>
              <div className="flex items-center gap-1.5 shrink-0">
                <span
                  className={`text-[10px] font-mono font-semibold px-1.5 py-0.5 rounded-xs border ${formatBadgeClass(
                    popover.file.format,
                  )}`}
                >
                  {formatLabel(popover.file.format)}
                </span>
                {popover.pinned && (
                  <button
                    type="button"
                    aria-label="Close inspect popover"
                    onClick={() => setPopover(null)}
                    className="min-w-[28px] min-h-[28px] flex items-center justify-center rounded-xs text-on-surface-variant hover:text-on-surface hover:bg-surface-container-high"
                  >
                    <X className="w-3.5 h-3.5" />
                  </button>
                )}
              </div>
            </div>

            {/* Quick Metrics */}
            <div className="grid grid-cols-3 gap-1.5">
              <div className="rounded-xs bg-surface-container-low border border-outline-variant/70 px-2 py-1.5">
                <div className="text-[10px] text-on-surface-variant">Size</div>
                <div className="font-mono text-[11px] font-medium text-on-surface tabular-nums">
                  {formatBytes(popoverData?.size_bytes ?? popover.file.size)}
                </div>
              </div>
              <div className="rounded-xs bg-surface-container-low border border-outline-variant/70 px-2 py-1.5">
                <div className="text-[10px] text-on-surface-variant">
                  {popoverData?.num_rows !== undefined
                    ? 'Rows'
                    : popoverData?.node_count !== undefined
                      ? 'Nodes'
                      : 'Type'}
                </div>
                <div className="font-mono text-[11px] font-medium text-primary tabular-nums truncate">
                  {popoverData?.num_rows !== undefined
                    ? popoverData.num_rows.toLocaleString()
                    : popoverData?.node_count !== undefined
                      ? popoverData.node_count.toLocaleString()
                      : popover.file.is_binary
                        ? 'Binary'
                        : 'Text'}
                </div>
              </div>
              <div className="rounded-xs bg-surface-container-low border border-outline-variant/70 px-2 py-1.5">
                <div className="text-[10px] text-on-surface-variant">Root</div>
                <div className="font-mono text-[11px] font-medium text-on-surface truncate">
                  {popoverData?.root_kind ??
                    (popoverData?.sheets
                      ? `${popoverData.sheets.length} sheets`
                      : popover.file.is_tabular
                        ? 'table'
                        : 'doc')}
                </div>
              </div>
            </div>

            {popoverLoading && (
              <div className="space-y-1.5 py-1">
                <div className="h-3 rounded-xs animate-shimmer w-3/4" />
                <div className="h-3 rounded-xs animate-shimmer w-1/2" />
              </div>
            )}

            {popoverError && (
              <div className="text-[11px] font-mono text-error">
                {popoverError}
              </div>
            )}

            {/* Workbook Sheets */}
            {popoverData?.sheets && popoverData.sheets.length > 0 && (
              <div className="space-y-1">
                <div className="flex items-center gap-1 text-[10.5px] font-medium text-on-surface-variant">
                  <FileSpreadsheet className="w-3 h-3 text-success" />
                  <span>Sheets ({popoverData.sheets.length})</span>
                </div>
                <div className="flex flex-wrap gap-1 max-h-20 overflow-y-auto">
                  {popoverData.sheets.map((sh) => (
                    <span
                      key={sh.name}
                      className="inline-flex items-center gap-1 px-1.5 py-0.5 rounded-xs bg-surface border border-outline-variant font-mono text-[10.5px] text-on-surface"
                    >
                      <span>{sh.name}</span>
                      <span className="text-on-surface-variant tabular-nums">
                        {sh.row_count}r
                      </span>
                      {sh.has_formulas && (
                        <span className="text-[9px] text-secondary font-semibold">
                          fx
                        </span>
                      )}
                    </span>
                  ))}
                </div>
              </div>
            )}

            {/* Top-level Columns or Keys */}
            {(popColumns.length > 0 || popKeys.length > 0) && (
              <div className="space-y-1">
                <div className="flex items-center gap-1 text-[10.5px] font-medium text-on-surface-variant">
                  <Layers className="w-3 h-3 text-primary" />
                  <span>
                    {popColumns.length > 0
                      ? `Columns (${popColumns.length})`
                      : `Top-Level Keys (${popKeys.length})`}
                  </span>
                </div>
                <div className="flex flex-wrap gap-1 max-h-24 overflow-y-auto">
                  {(popColumns.length > 0 ? popColumns : popKeys)
                    .slice(0, 14)
                    .map((k) => (
                      <span
                        key={k}
                        className="px-1.5 py-0.5 rounded-xs bg-surface border border-outline-variant/80 font-mono text-[10.5px] text-on-surface"
                      >
                        {k}
                      </span>
                    ))}
                  {(popColumns.length > 0 ? popColumns : popKeys).length > 14 && (
                    <span className="text-[10.5px] font-mono text-on-surface-variant self-center">
                      +
                      {(popColumns.length > 0 ? popColumns : popKeys).length - 14}{' '}
                      more
                    </span>
                  )}
                </div>
              </div>
            )}

            {/* Preserved Facts */}
            {popoverData?.facts && popoverData.facts.length > 0 && (
              <div className="flex flex-wrap items-center gap-1 pt-1 border-t border-outline-variant/60">
                <Sparkles className="w-3 h-3 text-secondary shrink-0" />
                {popoverData.facts.slice(0, 5).map((f) => (
                  <span
                    key={f}
                    className="px-1.5 py-0.5 rounded-full bg-secondary-container/80 text-on-secondary-container text-[10px]"
                  >
                    {f}
                  </span>
                ))}
              </div>
            )}
          </div>,
          document.body,
        )}
    </div>
  );
}
