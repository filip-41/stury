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
  ArrowLeftRight,
  Check,
  Code2,
  Copy,
  Edit3,
  Eye,
  GitCompare,
  Plus,
  Settings2,
  Sparkles,
  Table as TableIcon,
  Trash2,
  WrapText,
  X,
} from 'lucide-react';
import type {
  ConvertResponse,
  FileDataResponse,
  FileEntry,
  FileRawResponse,
  InspectInfo,
  SaveFileResponse,
  StagedOp,
} from '../types';
import { convertFile, fetchFileRaw, formatBytes } from '../api';
import {
  QUICK_PREVIEW_FORMATS,
  formatBadgeClass,
  formatDotColor,
  formatLabel,
} from '../formats';
import { useCopyFeedback } from '../hooks/useCopyFeedback';
import { useFormatOptions } from '../hooks/useFormatOptions';
import { usePresence } from '../hooks/usePresence';
import type { EditorViewMode } from '../state/EditorContext';
import { BinaryOutputCard, type BinaryOutputMetric } from './ui/BinaryOutputCard';
import { CodeViewer } from './ui/CodeViewer';
import { FormatOptionsBar } from './ui/FormatOptionsBar';
import { hasOpenModal } from './ui/Modal';
import { SegmentedControl } from './ui/SegmentedControl';
import { DataView } from './DataView';
import { ConvertView } from './ConvertView';

export type { EditorViewMode };

interface FileEditorViewProps {
  isActive?: boolean;
  files: FileEntry[];
  openTabs: string[];
  activeTabPath: string | null;
  activeFile: FileEntry | null;
  fileData: FileDataResponse | null;
  inspectInfo: InspectInfo | null;
  fileLoading: boolean;
  fileError: string | null;
  readOnly: boolean;
  activeSheet: string | undefined;
  activeTable: string | undefined;
  offset: number;
  limit: number;
  reloadNonce: number;
  stagedOps: StagedOp[];
  stagedJq: string;
  requestedMode?: EditorViewMode;
  requestedModeNonce?: number;
  onConsumeRequestedMode?: () => void;
  onSelectTab: (path: string) => void;
  onCloseTab: (path: string) => void;
  onSelectSheet: (sheet: string) => void;
  onSelectTable: (table: string) => void;
  onPageChange: (nextOffset: number) => void;
  onStageOp: (op: StagedOp) => void;
  onUnstageOp: (pointer: string) => void;
  onStageJq: (expr: string) => void;
  onDiscardEdits: () => void;
  onOpenDiffPreview: () => void;
  onEditDrawerOpenChange?: (open: boolean) => void;
  onFileSaved: (res: SaveFileResponse, openInTab: boolean) => void;
  onNotify: (title: string, detail?: string) => void;
}

export function FileEditorView({
  isActive = true,
  files,
  openTabs,
  activeTabPath,
  activeFile,
  fileData,
  inspectInfo,
  fileLoading,
  fileError,
  readOnly,
  activeSheet,
  activeTable,
  offset,
  limit,
  reloadNonce,
  stagedOps,
  stagedJq,
  requestedMode,
  requestedModeNonce = 0,
  onConsumeRequestedMode,
  onSelectTab,
  onCloseTab,
  onSelectSheet,
  onSelectTable,
  onPageChange,
  onStageOp,
  onUnstageOp,
  onStageJq,
  onDiscardEdits,
  onOpenDiffPreview,
  onEditDrawerOpenChange,
  onFileSaved,
  onNotify,
}: FileEditorViewProps) {
  const [viewMode, setViewMode] = useState<EditorViewMode>('native');
  const [wrapLines, setWrapLines] = useState(false);

  // Native raw file state
  const [rawData, setRawData] = useState<FileRawResponse | null>(null);
  const [rawLoading, setRawLoading] = useState(false);
  const [rawError, setRawError] = useState<string | null>(null);

  // On-the-fly Preview As state via shared useFormatOptions
  const previewOpts = useFormatOptions({
    initialTarget: 'yaml',
    sourceFormat: activeFile?.format,
    defaultXmlRoot: 'rows',
  });
  const [previewOptsOpen, setPreviewOptsOpen] = useState(false);
  const [previewOptsCoords, setPreviewOptsCoords] = useState<{
    left: number;
    top: number;
  } | null>(null);
  const [previewRes, setPreviewRes] = useState<ConvertResponse | null>(null);
  const [previewLoading, setPreviewLoading] = useState(false);
  const [previewError, setPreviewError] = useState<string | null>(null);

  const { isCopied, copy } = useCopyFeedback(1400);

  // Clean Edit Panel state
  const [editDrawerOpen, setEditDrawerOpen] = useState(false);
  const [editTab, setEditTab] = useState<'direct' | 'jq'>('direct');
  const [pointerInput, setPointerInput] = useState('/');
  const [valueInput, setValueInput] = useState('');
  const [jqDraft, setJqDraft] = useState(stagedJq);

  const previewOptsBtnRef = useRef<HTMLButtonElement | null>(null);
  const previewOptsPopoverRef = useRef<HTMLDivElement | null>(null);
  const activePath = activeFile?.path ?? null;
  const activeFormat = activeFile?.format;
  const activeFormatRef = useRef(activeFormat);
  activeFormatRef.current = activeFormat;

  const canEdit =
    !readOnly &&
    Boolean(activeFile) &&
    Boolean(fileData) &&
    activeFile?.format !== 'plain' &&
    activeFile?.editable !== false;

  const editDrawerVisible = editDrawerOpen && canEdit && viewMode !== 'convert';
  const editDrawerPresence = usePresence(editDrawerVisible, 160);

  useEffect(() => {
    onEditDrawerOpenChange?.(isActive && editDrawerVisible);
    return () => onEditDrawerOpenChange?.(false);
  }, [isActive, editDrawerVisible, onEditDrawerOpenChange]);

  // Dismiss portaled Preview Options popover if leaving preview mode or section
  useEffect(() => {
    if (!isActive || viewMode !== 'preview') {
      setPreviewOptsOpen(false);
    }
  }, [isActive, viewMode]);

  // Escape dismiss for mobile Edit slide-over drawer (respecting open modals)
  useEffect(() => {
    if (!isActive || !editDrawerVisible) return;
    const onKey = (e: KeyboardEvent) => {
      if (hasOpenModal()) return;
      if (
        e.key === 'Escape' &&
        typeof window !== 'undefined' &&
        window.innerWidth < 768
      ) {
        e.preventDefault();
        setEditDrawerOpen(false);
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [isActive, editDrawerVisible]);

  useEffect(() => {
    setJqDraft(stagedJq);
  }, [stagedJq]);

  // Coordinate tab-change reset and requestedModeNonce in ONE StrictMode-safe effect
  // keyed on activeTabPath (NOT activeFormat) so Cmd+K sheet/table jumps land reliably in Table mode.
  const prevTabPathRef = useRef<string | null>(activeTabPath);
  const lastModeNonceRef = useRef(0);
  useEffect(() => {
    const tabChanged = activeTabPath !== prevTabPathRef.current;
    if (tabChanged) {
      prevTabPathRef.current = activeTabPath;
      setPreviewOptsOpen(false);
      setRawData(null);
      setPreviewRes(null);
      const fmt = activeFormatRef.current;
      if (fmt) {
        const base = fmt.split(':')[0].toLowerCase();
        previewOpts.setTarget(base === 'yaml' ? 'json' : 'yaml');
      }
    }

    if (
      requestedModeNonce > 0 &&
      requestedModeNonce !== lastModeNonceRef.current &&
      requestedMode
    ) {
      lastModeNonceRef.current = requestedModeNonce;
      setViewMode(requestedMode);
      onConsumeRequestedMode?.();
    } else if (tabChanged) {
      setViewMode('native');
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [activeTabPath, requestedMode, requestedModeNonce, onConsumeRequestedMode]);

  // Fetch raw file content via GET /api/v1/files/{path}/raw
  useEffect(() => {
    if (!activeTabPath) {
      setRawData(null);
      setRawError(null);
      setRawLoading(false);
      return;
    }
    const ctrl = new AbortController();
    setRawLoading(true);
    setRawError(null);
    fetchFileRaw(activeTabPath, ctrl.signal)
      .then((res) => {
        if (!ctrl.signal.aborted) setRawData(res);
      })
      .catch((e) => {
        if (!ctrl.signal.aborted) {
          setRawData(null);
          setRawError(e instanceof Error ? e.message : String(e));
        }
      })
      .finally(() => {
        if (!ctrl.signal.aborted) setRawLoading(false);
      });
    return () => ctrl.abort();
  }, [activeTabPath, reloadNonce]);

  const previewPayload = useMemo(() => {
    if (!activePath) return null;
    return previewOpts.buildConvertRequest({
      path: activePath,
      sheet: activeSheet,
      table: activeTable,
      sourceFormat: activeFormat,
    });
  }, [
    activePath,
    activeFormat,
    activeSheet,
    activeTable,
    previewOpts.buildConvertRequest,
  ]);

  // Fetch on-the-fly format preview keyed on activePath/previewPayload (never object ref!)
  useEffect(() => {
    if (viewMode !== 'preview' || !previewPayload) return;
    const ctrl = new AbortController();
    setPreviewRes(null);
    setPreviewLoading(true);
    setPreviewError(null);
    convertFile(previewPayload, ctrl.signal)
      .then((res) => {
        if (!ctrl.signal.aborted) setPreviewRes(res);
      })
      .catch((e) => {
        if (!ctrl.signal.aborted) {
          setPreviewRes(null);
          setPreviewError(e instanceof Error ? e.message : String(e));
        }
      })
      .finally(() => {
        if (!ctrl.signal.aborted) setPreviewLoading(false);
      });
    return () => ctrl.abort();
  }, [viewMode, previewPayload, reloadNonce]);

  const computePreviewOptsCoords = useCallback(() => {
    const btn = previewOptsBtnRef.current;
    if (!btn) return;
    const rect = btn.getBoundingClientRect();
    if (rect.width === 0 && rect.height === 0) {
      setPreviewOptsOpen(false);
      return;
    }
    const pad = 10;
    const popW = previewOptsPopoverRef.current?.offsetWidth || Math.min(240, window.innerWidth - pad * 2);
    const popH = previewOptsPopoverRef.current?.offsetHeight || 220;
    const left = Math.max(
      pad,
      Math.min(rect.left, window.innerWidth - popW - pad),
    );
    const belowTop = rect.bottom + 6;
    const top =
      belowTop + popH <= window.innerHeight - pad
        ? belowTop
        : Math.max(
            pad,
            Math.min(rect.top - popH - 6, window.innerHeight - popH - pad),
          );
    setPreviewOptsCoords((prev) =>
      prev && prev.left === left && prev.top === top ? prev : { left, top },
    );
  }, []);

  useLayoutEffect(() => {
    if (!previewOptsOpen) return;
    computePreviewOptsCoords();
    const pop = previewOptsPopoverRef.current;
    if (!pop || typeof ResizeObserver === 'undefined') return;
    const ro = new ResizeObserver(() => computePreviewOptsCoords());
    ro.observe(pop);
    return () => ro.disconnect();
  }, [previewOptsOpen, computePreviewOptsCoords]);

  // Close preview options popover on outside pointerdown or Escape, and reclamp on resize
  useEffect(() => {
    if (!previewOptsOpen) return;
    const onDoc = (e: PointerEvent) => {
      const target = e.target as Node;
      if (
        previewOptsBtnRef.current?.contains(target) ||
        previewOptsPopoverRef.current?.contains(target)
      ) {
        return;
      }
      setPreviewOptsOpen(false);
    };
    const onKey = (e: KeyboardEvent) => {
      if (hasOpenModal()) return;
      if (e.key === 'Escape') {
        e.preventDefault();
        e.stopPropagation();
        e.stopImmediatePropagation();
        setPreviewOptsOpen(false);
      }
    };
    const onResize = () => computePreviewOptsCoords();
    document.addEventListener('pointerdown', onDoc);
    window.addEventListener('keydown', onKey, true);
    window.addEventListener('resize', onResize);
    return () => {
      document.removeEventListener('pointerdown', onDoc);
      window.removeEventListener('keydown', onKey, true);
      window.removeEventListener('resize', onResize);
    };
  }, [previewOptsOpen, computePreviewOptsCoords]);

  const fileMap = useMemo(() => {
    const m = new Map<string, FileEntry>();
    for (const f of files) m.set(f.path, f);
    return m;
  }, [files]);

  const duplicateNames = useMemo(() => {
    const counts = new Map<string, number>();
    for (const p of openTabs) {
      const n = p.split('/').pop() ?? p;
      counts.set(n, (counts.get(n) ?? 0) + 1);
    }
    return new Set(
      Array.from(counts.entries())
        .filter(([, c]) => c > 1)
        .map(([n]) => n),
    );
  }, [openTabs]);

  const pendingCount = stagedOps.length + (stagedJq.trim() ? 1 : 0);

  const handleAddDirectOp = (opKind: 'set' | 'del') => {
    if (!canEdit) return;
    const ptr = pointerInput.trim();
    if (!ptr.startsWith('/')) return;
    if (opKind === 'del') {
      onStageOp({
        id: ptr,
        op: 'del',
        pointer: ptr,
        label: `Delete ${ptr}`,
      });
      return;
    }
    let parsed: unknown = valueInput;
    try {
      parsed = JSON.parse(valueInput);
    } catch {
      parsed = valueInput;
    }
    onStageOp({
      id: ptr,
      op: 'set',
      pointer: ptr,
      value: parsed,
      label: `${ptr} = ${JSON.stringify(parsed)}`,
    });
    setValueInput('');
  };

  const handleApplyJqAndPreview = () => {
    const expr = jqDraft.trim();
    if (!expr || !canEdit) return;
    onStageJq(expr);
    onOpenDiffPreview();
  };

  // Empty welcome state if all tabs are closed or workspace has 0 files
  if (openTabs.length === 0 || !activeFile) {
    return (
      <div className="animate-view-in h-full flex flex-col items-center justify-center text-center p-6 bg-surface">
        <div className="max-w-md space-y-4">
          <img
            src="/icon.png"
            alt="stury"
            className="w-11 h-11 object-contain mx-auto opacity-85"
          />
          <div>
            <h2 className="font-headline text-headline-md font-semibold text-on-surface">
              {files.length === 0 ? 'No Files Indexed Yet' : 'Workspace File Editor'}
            </h2>
            <p className="text-xs text-on-surface-variant mt-1 leading-relaxed">
              {files.length === 0
                ? 'Mount a local directory or drop files into your workspace folder from the Knowledge Pool Dashboard to inspect, query, convert, and edit them here.'
                : 'Open any file from the sidebar to inspect its native source, switch to Table view, preview in another format on the fly, or apply surgical edits.'}
            </p>
          </div>
          {files.length > 0 && (
            <div className="pt-2 space-y-1.5">
              <div className="text-[11px] font-medium text-on-surface-variant">
                Quick Open
              </div>
              <div className="flex flex-wrap justify-center gap-1.5">
                {files.slice(0, 6).map((f) => (
                  <button
                    key={f.path}
                    type="button"
                    onClick={() => onSelectTab(f.path)}
                    className="btn-press inline-flex items-center gap-1.5 px-2.5 py-1.5 rounded-sm bg-surface-container-low border border-outline-variant hover:border-primary/50 hover:text-primary text-xs font-mono text-on-surface"
                  >
                    <span
                      className="w-1.5 h-1.5 rounded-full"
                      style={{ backgroundColor: formatDotColor(f.format) }}
                    />
                    <span>{f.path.split('/').pop()}</span>
                  </button>
                ))}
              </div>
            </div>
          )}
        </div>
      </div>
    );
  }

  const binaryMetrics: BinaryOutputMetric[] = [];
  if (inspectInfo?.sheets) {
    binaryMetrics.push({
      label: 'Sheets',
      value: String(inspectInfo.sheets.length),
    });
  }
  if (inspectInfo?.num_rows !== undefined) {
    binaryMetrics.push({
      label: 'Rows',
      value: inspectInfo.num_rows.toLocaleString(),
      accent: 'primary',
    });
  }
  binaryMetrics.push({
    label: 'Encoding',
    value: 'binary',
    accent: 'secondary',
  });

  const activeCopyKey = viewMode === 'native' ? 'native' : 'preview';
  const activeCopyDone = isCopied(activeCopyKey);

  const primaryModeOptions = [
    {
      id: 'native' as const,
      label: 'Native',
      icon: <Code2 className="w-3.5 h-3.5" />,
    },
    {
      id: 'table' as const,
      label: activeFile.is_tabular ? 'Table' : 'Tree',
      icon: <TableIcon className="w-3.5 h-3.5" />,
    },
    {
      id: 'convert' as const,
      label: 'Convert',
      icon: <ArrowLeftRight className="w-3.5 h-3.5" />,
    },
  ];

  const editTabOptions = [
    { id: 'direct' as const, label: 'Direct Edit' },
    { id: 'jq' as const, label: 'Transform (jq)' },
  ];

  return (
    <div className="flex flex-col h-full bg-surface overflow-hidden">
      {/* Row 1: VS Code-Style Multi-Tab Bar */}
      <div
        role="tablist"
        aria-label="Open file tabs"
        className="h-9 shrink-0 bg-surface-container-low border-b border-outline-variant flex items-stretch overflow-x-auto no-scrollbar select-none"
      >
        {openTabs.map((tabPath) => {
          const entry = fileMap.get(tabPath);
          const active = tabPath === activeTabPath;
          const name = tabPath.split('/').pop() ?? tabPath;
          const showParent = duplicateNames.has(name) && tabPath.includes('/');
          const parentDir = showParent
            ? tabPath.slice(0, tabPath.lastIndexOf('/'))
            : '';
          const hasDirty = active && pendingCount > 0;

          return (
            <div
              key={tabPath}
              role="tab"
              aria-selected={active}
              onClick={() => onSelectTab(tabPath)}
              title={tabPath}
              className={`group relative flex items-center gap-2 pl-3 pr-1.5 border-r border-outline-variant/70 cursor-pointer shrink-0 max-w-[220px] transition-colors ${
                active
                  ? 'bg-surface text-on-surface'
                  : 'bg-surface-container-low/60 text-on-surface-variant hover:bg-surface-container/70 hover:text-on-surface'
              }`}
            >
              {active && (
                <span className="absolute top-0 left-0 right-0 h-[2px] bg-primary" />
              )}
              <span
                className="w-2 h-2 rounded-full shrink-0"
                style={{
                  backgroundColor: formatDotColor(entry?.format ?? 'plain'),
                }}
              />
              <span className="font-mono text-xs truncate">{name}</span>
              {parentDir && (
                <span className="font-mono text-[10px] text-on-surface-variant/70 truncate">
                  {parentDir}
                </span>
              )}
              {hasDirty && (
                <span
                  title={`${pendingCount} unsaved change(s)`}
                  className="w-1.5 h-1.5 rounded-full bg-warning shrink-0"
                />
              )}
              <button
                type="button"
                aria-label={`Close ${name}`}
                onClick={(e) => {
                  e.stopPropagation();
                  onCloseTab(tabPath);
                }}
                className={`min-w-[28px] min-h-[28px] sm:min-w-0 sm:min-h-0 p-1 sm:p-0.5 rounded-xs transition-opacity shrink-0 flex items-center justify-center ${
                  active
                    ? 'opacity-70 hover:opacity-100 hover:bg-surface-container'
                    : 'opacity-60 sm:opacity-0 sm:group-hover:opacity-70 hover:!opacity-100 hover:bg-surface-container-high'
                }`}
              >
                <X className="w-3 h-3" />
              </button>
            </div>
          );
        })}
      </div>

      {/* Row 2: Active File Mode & Operations Toolbar */}
      <div className="px-3 md:px-4 py-2 shrink-0 bg-surface-container-low/50 border-b border-outline-variant flex flex-wrap items-center justify-between gap-2">
        {/* Left: Mode Switcher + On-the-fly Preview As Dropdown */}
        <div className="flex flex-wrap items-center gap-2">
          <SegmentedControl
            ariaLabel="Editor view mode"
            options={primaryModeOptions}
            value={viewMode === 'preview' ? null : viewMode}
            onChange={(m) => setViewMode(m)}
          />

          {/* On-the-fly Preview As Format Switcher */}
          <div className="relative flex items-center gap-1">
            <div
              className={`inline-flex items-center gap-1.5 px-2 py-1 rounded-sm border text-xs transition-colors ${
                viewMode === 'preview'
                  ? 'bg-primary-container/55 border-primary/50 text-on-primary-container'
                  : 'bg-surface border-outline-variant text-on-surface-variant hover:border-outline'
              }`}
            >
              <Eye className="w-3.5 h-3.5 shrink-0" />
              <span className="hidden sm:inline text-[11px]">Preview As</span>
              <select
                aria-label="Preview file as format"
                value={viewMode === 'preview' ? previewOpts.target : ''}
                onChange={(e) => {
                  const val = e.target.value;
                  if (!val) {
                    setViewMode('native');
                    return;
                  }
                  previewOpts.setTarget(val);
                  setViewMode('preview');
                }}
                className="bg-transparent font-mono text-xs text-on-surface focus:outline-none cursor-pointer pr-1"
              >
                <option value="" className="bg-surface-container text-on-surface">
                  Format...
                </option>
                {QUICK_PREVIEW_FORMATS.map((f) => (
                  <option
                    key={f.id}
                    value={f.id}
                    className="bg-surface-container text-on-surface"
                  >
                    {f.label}
                  </option>
                ))}
              </select>
            </div>

            {viewMode === 'preview' && (
              <button
                ref={previewOptsBtnRef}
                type="button"
                title="Preview formatting options"
                aria-label="Preview formatting options"
                aria-expanded={previewOptsOpen}
                onClick={() => {
                  if (!previewOptsOpen) {
                    computePreviewOptsCoords();
                    setPreviewOptsOpen(true);
                  } else {
                    setPreviewOptsOpen(false);
                  }
                }}
                className={`min-w-[32px] min-h-[32px] sm:min-w-0 sm:min-h-0 p-1.5 rounded-sm border transition-colors flex items-center justify-center ${
                  previewOptsOpen
                    ? 'bg-surface-container-high border-primary/50 text-primary'
                    : 'bg-surface border-outline-variant text-on-surface-variant hover:text-on-surface'
                }`}
              >
                <Settings2 className="w-3.5 h-3.5" />
              </button>
            )}

            {isActive &&
              viewMode === 'preview' &&
              previewOptsOpen &&
              previewOptsCoords &&
              createPortal(
                <div
                  ref={previewOptsPopoverRef}
                  style={{
                    left: previewOptsCoords.left,
                    top: previewOptsCoords.top,
                  }}
                  className="animate-popover-down-start fixed z-50 w-60 max-w-[calc(100vw-20px)] max-h-[calc(100dvh-20px)] overflow-y-auto rounded-md border border-outline bg-surface-container shadow-2xl p-3 space-y-2.5 text-xs"
                >
                  <div className="font-semibold text-on-surface">
                    Preview Options
                  </div>
                  <FormatOptionsBar
                    options={previewOpts}
                    sourceFormat={activeFile.format}
                    variant="popover"
                  />
                  <button
                    type="button"
                    onClick={() => {
                      setPreviewOptsOpen(false);
                      setViewMode('convert');
                    }}
                    className="w-full py-1 rounded-xs bg-surface-container-high text-primary hover:underline text-[11px] font-medium"
                  >
                    Open full Convert &amp; Save As →
                  </button>
                </div>,
                document.body,
              )}
          </div>
        </div>

        {/* Right: Metadata + Wrap + Copy + Edit Button */}
        <div className="flex flex-wrap items-center gap-1.5">
          <span
            className={`hidden sm:inline-flex font-mono text-[10px] font-semibold px-1.5 py-0.5 rounded-xs border uppercase ${formatBadgeClass(
              activeFile.format,
            )}`}
          >
            {formatLabel(activeFile.format)}
          </span>
          <span className="hidden lg:inline font-mono text-[11px] text-on-surface-variant tabular-nums mr-1">
            {formatBytes(rawData?.size ?? activeFile.size)}
            {rawData?.line_count
              ? ` · ${rawData.line_count.toLocaleString()} lines`
              : ''}
          </span>

          {(viewMode === 'native' || viewMode === 'preview') && (
            <>
              <button
                type="button"
                title={wrapLines ? 'Disable line wrap' : 'Enable line wrap'}
                aria-label={wrapLines ? 'Disable line wrap' : 'Enable line wrap'}
                onClick={() => setWrapLines((w) => !w)}
                className={`min-w-[32px] min-h-[32px] sm:min-w-0 sm:min-h-0 p-1.5 rounded-sm border text-xs transition-colors flex items-center justify-center ${
                  wrapLines
                    ? 'bg-surface-container-high border-primary/50 text-primary'
                    : 'bg-surface border-outline-variant text-on-surface-variant hover:text-on-surface'
                }`}
              >
                <WrapText className="w-3.5 h-3.5" />
              </button>

              {((viewMode === 'native' && rawData?.content) ||
                (viewMode === 'preview' && previewRes?.content)) && (
                <button
                  type="button"
                  onClick={async () => {
                    const txt =
                      viewMode === 'native'
                        ? (rawData?.content ?? '')
                        : (previewRes?.content ?? '');
                    const ok = await copy(txt, activeCopyKey);
                    if (ok) {
                      onNotify('Copied to clipboard', activeFile.path);
                    }
                  }}
                  className="btn-press inline-flex items-center gap-1 px-2.5 py-1 rounded-sm bg-surface border border-outline-variant text-xs font-medium text-on-surface hover:text-primary"
                >
                  {activeCopyDone ? (
                    <Check className="animate-check-pop w-3.5 h-3.5 text-success" />
                  ) : (
                    <Copy className="w-3.5 h-3.5" />
                  )}
                  <span>{activeCopyDone ? 'Copied' : 'Copy'}</span>
                </button>
              )}
            </>
          )}

          {canEdit && viewMode !== 'convert' && (
            <button
              type="button"
              onClick={() => setEditDrawerOpen((v) => !v)}
              className={`btn-press inline-flex items-center gap-1.5 px-2.5 py-1 rounded-sm border text-xs font-medium ${
                editDrawerOpen || pendingCount > 0
                  ? 'bg-primary text-on-primary border-primary font-semibold'
                  : 'bg-surface-container border-outline-variant text-on-surface hover:border-primary/50 hover:text-primary'
              }`}
            >
              <Edit3 className="w-3.5 h-3.5" />
              <span>Edit</span>
              {pendingCount > 0 && (
                <span className="px-1.5 py-[1px] rounded-full bg-on-primary/20 font-mono text-[10px] tabular-nums">
                  {pendingCount}
                </span>
              )}
            </button>
          )}
        </div>
      </div>

      {/* Main Content + Optional Clean Edit Slide-Over Panel */}
      <div className="flex-1 min-h-0 flex overflow-hidden relative">
        <div className="flex-1 min-w-0 h-full overflow-hidden">
          {/* NATIVE VIEW */}
          {viewMode === 'native' && (
            <div className="animate-view-in h-full flex flex-col overflow-hidden bg-surface">
              {rawLoading && !rawData && (
                <div className="p-5 space-y-2 max-w-2xl">
                  <div className="h-3.5 rounded-xs animate-shimmer w-1/3" />
                  <div className="h-3.5 rounded-xs animate-shimmer w-5/6" />
                  <div className="h-3.5 rounded-xs animate-shimmer w-2/3" />
                  <div className="h-3.5 rounded-xs animate-shimmer w-3/4" />
                </div>
              )}

              {rawError && (
                <div className="m-5 p-4 rounded-sm border border-error/40 bg-error-container text-xs font-mono text-on-error-container">
                  {rawError}
                </div>
              )}

              {rawData?.is_binary ? (
                <div className="animate-content-fade flex-1 overflow-auto">
                  <BinaryOutputCard
                    centered
                    title={activeFile.path.split('/').pop() ?? activeFile.path}
                    metrics={binaryMetrics}
                    description={
                      <>
                        Binary{' '}
                        <span className="font-mono uppercase text-on-surface">
                          {rawData.format}
                        </span>{' '}
                        file ({formatBytes(rawData.size)}). View it as an
                        interactive table or project it on the fly into a
                        readable text format.
                      </>
                    }
                    extraActions={
                      <>
                        {activeFile.is_tabular && (
                          <button
                            type="button"
                            onClick={() => setViewMode('table')}
                            className="btn-press inline-flex items-center gap-1.5 px-3.5 py-1.5 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90"
                          >
                            <TableIcon className="w-3.5 h-3.5" />
                            <span>Open Table View</span>
                          </button>
                        )}
                        <button
                          type="button"
                          onClick={() => {
                            previewOpts.setTarget('json');
                            setViewMode('preview');
                          }}
                          className="btn-press inline-flex items-center gap-1.5 px-3 py-1.5 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-on-surface hover:border-primary/50 hover:text-primary"
                        >
                          <Eye className="w-3.5 h-3.5" />
                          <span>Project as JSON</span>
                        </button>
                        <button
                          type="button"
                          onClick={() => {
                            previewOpts.setTarget('yaml');
                            setViewMode('preview');
                          }}
                          className="btn-press inline-flex items-center gap-1.5 px-3 py-1.5 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-on-surface hover:border-secondary/50 hover:text-secondary"
                        >
                          <Eye className="w-3.5 h-3.5" />
                          <span>Project as YAML</span>
                        </button>
                      </>
                    }
                  />
                </div>
              ) : rawData ? (
                <div className="animate-content-fade flex-1 min-h-0 flex flex-col overflow-hidden">
                  {rawData.truncated && (
                    <div className="px-4 py-2 bg-warning-container border-b border-warning/35 text-xs text-on-warning-container shrink-0">
                      Large file native view truncated for responsiveness. Use Table view or Query Workbench for full inspection.
                    </div>
                  )}
                  <CodeViewer
                    content={rawData.content ?? ''}
                    format={rawData.format}
                    wrapLines={wrapLines}
                  />
                </div>
              ) : null}
            </div>
          )}

          {/* TABLE / TREE VIEW (enforces BOTH workspace.read_only AND activeFile.editable) */}
          {viewMode === 'table' && (
            <DataView
              data={fileData}
              inspect={inspectInfo}
              loading={fileLoading}
              error={fileError}
              readOnly={!canEdit}
              hasPendingEdits={pendingCount > 0}
              activeSheet={activeSheet}
              activeTable={activeTable}
              onSelectSheet={onSelectSheet}
              onSelectTable={onSelectTable}
              offset={offset}
              limit={limit}
              onPageChange={onPageChange}
              stagedOps={stagedOps}
              onStageOp={onStageOp}
              onUnstageOp={onUnstageOp}
              onPickPointer={(ptr) => {
                if (!canEdit) return;
                setPointerInput(ptr);
                setEditTab('direct');
                setEditDrawerOpen(true);
              }}
            />
          )}

          {/* ON-THE-FLY FORMAT PREVIEW VIEW */}
          {viewMode === 'preview' && (
            <div className="animate-view-in h-full flex flex-col overflow-hidden bg-surface">
              {previewLoading && (
                <div className="p-5 space-y-2 max-w-2xl">
                  <div className="h-3.5 rounded-xs animate-shimmer w-1/3" />
                  <div className="h-3.5 rounded-xs animate-shimmer w-4/5" />
                  <div className="h-3.5 rounded-xs animate-shimmer w-2/3" />
                </div>
              )}
              {previewError && (
                <div className="m-5 p-4 rounded-sm border border-error/40 bg-error-container text-xs font-mono text-on-error-container space-y-2">
                  <div>{previewError}</div>
                  <button
                    type="button"
                    onClick={() => setViewMode('convert')}
                    className="btn-press inline-flex items-center gap-1.5 px-2.5 py-1 rounded-sm bg-primary text-on-primary font-sans text-xs font-semibold"
                  >
                    <Sparkles className="w-3.5 h-3.5" />
                    <span>Configure full format options in Convert</span>
                  </button>
                </div>
              )}
              {!previewLoading && previewRes && (
                <div className="animate-content-fade flex-1 min-h-0 flex flex-col overflow-hidden">
                  <CodeViewer
                    content={previewRes.content ?? ''}
                    format={previewOpts.target}
                    wrapLines={wrapLines}
                  />
                </div>
              )}
            </div>
          )}

          {/* FULL CONVERT STUDIO + SAVE AS */}
          {viewMode === 'convert' && (
            <ConvertView
              activeFile={activeFile}
              activeSheet={activeSheet}
              activeTable={activeTable}
              reloadNonce={reloadNonce}
              readOnly={readOnly}
              onFileSaved={onFileSaved}
              onNotify={onNotify}
            />
          )}
        </div>

        {/* Mobile Scrim Backdrop for Edit Slide-Over Panel */}
        {editDrawerPresence.mounted && (
          <div
            aria-hidden="true"
            onClick={() => {
              if (!editDrawerPresence.exiting) setEditDrawerOpen(false);
            }}
            className={`${
              editDrawerPresence.exiting
                ? 'animate-backdrop-out pointer-events-none'
                : 'animate-backdrop-in'
            } md:hidden absolute inset-0 z-10 bg-surface/65 backdrop-blur-[1px]`}
          />
        )}

        {/* Clean Slide-Over Edit Panel with Enter + Exit Presence */}
        {editDrawerPresence.mounted && (
          <aside
            className={`${
              editDrawerPresence.exiting
                ? 'animate-drawer-right-out pointer-events-none'
                : 'animate-drawer-right-in md:static md:shadow-none'
            } absolute inset-y-0 right-0 z-20 w-full max-w-[340px] md:w-[320px] shrink-0 bg-surface-container-low border-l border-outline-variant flex flex-col shadow-2xl`}
          >
            <header className="px-3.5 py-2.5 border-b border-outline-variant flex items-center justify-between gap-2 shrink-0">
              <div className="flex items-center gap-2 min-w-0">
                <Edit3 className="w-3.5 h-3.5 text-primary shrink-0" />
                <span className="text-xs font-semibold text-on-surface truncate">
                  Edit File
                </span>
              </div>
              <button
                type="button"
                aria-label="Close edit panel"
                onClick={() => setEditDrawerOpen(false)}
                className="min-w-[32px] min-h-[32px] md:min-w-0 md:min-h-0 p-1.5 md:p-1 rounded-xs text-on-surface-variant hover:text-on-surface hover:bg-surface-container flex items-center justify-center"
              >
                <X className="w-3.5 h-3.5" />
              </button>
            </header>

            <div className="px-3.5 py-2 border-b border-outline-variant/80 shrink-0">
              <SegmentedControl
                ariaLabel="Edit mode"
                options={editTabOptions}
                value={editTab}
                onChange={setEditTab}
                fullWidth
              />
            </div>

            <div className="flex-1 overflow-y-auto p-3.5 space-y-4">
              {editTab === 'direct' ? (
                <div className="space-y-3">
                  <p className="text-[11.5px] text-on-surface-variant leading-relaxed">
                    Update or remove any field by JSON Pointer (or click cells directly in{' '}
                    <button
                      type="button"
                      onClick={() => setViewMode('table')}
                      className="text-primary hover:underline"
                    >
                      {activeFile.is_tabular ? 'Table' : 'Tree'}
                    </button>{' '}
                    view).
                  </p>

                  <div className="space-y-1">
                    <label className="text-[11px] font-medium text-on-surface-variant">
                      JSON Pointer Path
                    </label>
                    <input
                      type="text"
                      value={pointerInput}
                      onChange={(e) => setPointerInput(e.target.value)}
                      placeholder="/server/port or /0/city"
                      className="w-full px-2.5 py-1.5 rounded-sm bg-surface border border-outline-variant font-mono text-xs text-on-surface placeholder:text-on-surface-variant/60 focus:outline-none focus:border-primary"
                    />
                  </div>

                  <div className="space-y-1">
                    <label className="text-[11px] font-medium text-on-surface-variant">
                      New Value (JSON literal or string)
                    </label>
                    <input
                      type="text"
                      value={valueInput}
                      onChange={(e) => setValueInput(e.target.value)}
                      onKeyDown={(e) => {
                        if (e.key === 'Enter') handleAddDirectOp('set');
                      }}
                      placeholder='e.g. 8080, true, or "production"'
                      className="w-full px-2.5 py-1.5 rounded-sm bg-surface border border-outline-variant font-mono text-xs text-on-surface placeholder:text-on-surface-variant/60 focus:outline-none focus:border-primary"
                    />
                  </div>

                  <div className="flex items-center gap-2">
                    <button
                      type="button"
                      disabled={!pointerInput.trim().startsWith('/')}
                      onClick={() => handleAddDirectOp('set')}
                      className="btn-press flex-1 inline-flex items-center justify-center gap-1 px-2.5 py-1.5 rounded-sm bg-surface-container border border-primary/40 text-xs font-medium text-primary hover:bg-primary-container/50 disabled:opacity-40"
                    >
                      <Plus className="w-3.5 h-3.5" />
                      <span>Set Value</span>
                    </button>
                    <button
                      type="button"
                      disabled={!pointerInput.trim().startsWith('/')}
                      onClick={() => handleAddDirectOp('del')}
                      className="btn-press inline-flex items-center gap-1 px-2.5 py-1.5 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-on-surface-variant hover:text-error hover:border-error/40 disabled:opacity-40"
                    >
                      <Trash2 className="w-3.5 h-3.5" />
                      <span>Delete</span>
                    </button>
                  </div>

                  {stagedOps.length > 0 && (
                    <div className="pt-2 border-t border-outline-variant/80 space-y-1.5">
                      <div className="text-[11px] font-medium text-on-surface-variant">
                        Pending Edits ({stagedOps.length})
                      </div>
                      {stagedOps.map((op) => (
                        <div
                          key={op.pointer}
                          className="flex items-center justify-between gap-2 px-2.5 py-1.5 rounded-sm bg-surface border border-outline-variant text-[11px] font-mono"
                        >
                          <span className="truncate text-on-surface">
                            {op.label ?? `${op.op} ${op.pointer}`}
                          </span>
                          <button
                            type="button"
                            aria-label={`Remove edit ${op.pointer}`}
                            onClick={() => onUnstageOp(op.pointer)}
                            className="p-1 text-on-surface-variant hover:text-error shrink-0"
                          >
                            <X className="w-3 h-3" />
                          </button>
                        </div>
                      ))}
                    </div>
                  )}
                </div>
              ) : (
                <div className="space-y-3">
                  <p className="text-[11.5px] text-on-surface-variant leading-relaxed">
                    Write a <code className="font-mono text-primary">jq</code>{' '}
                    transform expression. Comments, key ordering, and protected spreadsheet formulas are preserved automatically.
                  </p>

                  <div className="space-y-1">
                    <label className="text-[11px] font-medium text-on-surface-variant">
                      Transform Expression
                    </label>
                    <textarea
                      rows={4}
                      value={jqDraft}
                      onChange={(e) => {
                        setJqDraft(e.target.value);
                        onStageJq(e.target.value);
                      }}
                      placeholder=".port = 8080"
                      className="w-full px-2.5 py-2 rounded-sm bg-surface border border-outline-variant font-mono text-xs text-on-surface placeholder:text-on-surface-variant/60 focus:outline-none focus:border-primary resize-y"
                    />
                  </div>

                  <div className="space-y-1">
                    <div className="text-[10.5px] text-on-surface-variant">
                      Examples
                    </div>
                    <div className="flex flex-wrap gap-1">
                      {['.port = 8080', '.debug = false', 'del(.temp)'].map(
                        (ex) => (
                          <button
                            key={ex}
                            type="button"
                            onClick={() => {
                              setJqDraft(ex);
                              onStageJq(ex);
                            }}
                            className="font-mono text-[10.5px] px-2 py-0.5 rounded-xs bg-surface border border-outline-variant text-on-surface-variant hover:text-primary hover:border-primary/40"
                          >
                            {ex}
                          </button>
                        ),
                      )}
                    </div>
                  </div>
                </div>
              )}
            </div>

            <footer className="p-3 pb-[max(1rem,env(safe-area-inset-bottom))] md:pb-3 border-t border-outline-variant bg-surface-container/60 flex items-center justify-between gap-2 shrink-0">
              <button
                type="button"
                disabled={pendingCount === 0}
                onClick={onDiscardEdits}
                className="px-2.5 py-1.5 rounded-sm text-xs text-on-surface-variant hover:text-error disabled:opacity-40"
              >
                Discard
              </button>
              <button
                type="button"
                disabled={
                  editTab === 'jq'
                    ? !jqDraft.trim() && pendingCount === 0
                    : pendingCount === 0
                }
                onClick={() => {
                  if (editTab === 'jq' && jqDraft.trim()) {
                    handleApplyJqAndPreview();
                  } else {
                    onOpenDiffPreview();
                  }
                }}
                className="btn-press inline-flex items-center gap-1.5 px-3 py-1.5 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90 disabled:opacity-40"
              >
                <GitCompare className="w-3.5 h-3.5" />
                <span>Preview Changes</span>
              </button>
            </footer>
          </aside>
        )}
      </div>
    </div>
  );
}
