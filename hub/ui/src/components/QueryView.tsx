import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  Bookmark,
  Check,
  Clock,
  Code2,
  Copy,
  Download,
  FileCode2,
  FolderInput,
  Play,
  Plus,
  Save,
  Table as TableIcon,
  X,
  Zap,
} from 'lucide-react';
import type {
  ConvertResponse,
  FileDataResponse,
  FileEntry,
  FileRawResponse,
  QueryLang,
  QueryResponse,
  SavedQuery,
  SaveFileResponse,
} from '../types';
import {
  fetchFileData,
  fetchFileRaw,
  formatBytes,
  formatValue,
  runQuery,
} from '../api';
import {
  ALL_SPECS,
  FORMAT_GROUPS,
  downloadConvertResponse,
  downloadTextFile,
  formatBadgeClass,
  formatLabel,
} from '../formats';
import { useCopyFeedback } from '../hooks/useCopyFeedback';
import { useFormatOptions } from '../hooks/useFormatOptions';
import { BinaryOutputCard } from './ui/BinaryOutputCard';
import { CodeViewer } from './ui/CodeViewer';
import { FormatOptionsBar } from './ui/FormatOptionsBar';
import { Modal } from './ui/Modal';
import { SaveToWorkspaceModal } from './SaveToWorkspaceModal';

const QUERY_LANGS: Array<{ id: QueryLang; label: string }> = [
  { id: 'sql', label: 'SQL' },
  { id: 'jq', label: 'jq' },
  { id: 'jsonpath', label: 'JSONPath' },
  { id: 'xpath', label: 'XPath' },
  { id: 'css', label: 'CSS' },
];

interface QueryViewProps {
  lang: QueryLang;
  onLangChange: (lang: QueryLang) => void;
  expr: string;
  onExprChange: (next: string) => void;
  runNonce: number;
  onConsumeRunNonce?: () => void;
  activeFile: FileEntry | null;
  onSelectInputFile: (path: string | null) => void;
  previewFile: FileEntry | null;
  onClosePreviewFile: () => void;
  activeSavedQuery: SavedQuery | null;
  readOnly: boolean;
  onSaveQuery: (body: {
    id?: string;
    name: string;
    lang: QueryLang;
    expr: string;
    file?: string | null;
    description?: string;
  }) => Promise<void>;
  onFileSaved: (res: SaveFileResponse, openInTab: boolean) => void;
  onNotify: (title: string, detail?: string) => void;
}

export function QueryView({
  lang,
  onLangChange,
  expr,
  onExprChange,
  runNonce,
  onConsumeRunNonce,
  activeFile,
  onSelectInputFile,
  previewFile,
  onClosePreviewFile,
  activeSavedQuery,
  readOnly,
  onSaveQuery,
  onFileSaved,
  onNotify,
}: QueryViewProps) {
  const [result, setResult] = useState<QueryResponse | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [running, setRunning] = useState(false);

  // Live Query Preview toggle (OFF by default)
  const [livePreview, setLivePreview] = useState(false);

  // Output mode & shared format options (only hits /api/v1/format when in Format mode or lazily on export)
  const [outputMode, setOutputMode] = useState<'table' | 'format'>('table');
  const fmtOpts = useFormatOptions({
    initialTarget: 'json',
    defaultXmlRoot: 'results',
  });
  const [formattedRes, setFormattedRes] = useState<ConvertResponse | null>(null);
  const [formatting, setFormatting] = useState(false);
  const [formatError, setFormatError] = useState<string | null>(null);
  const { copied: copiedOutput, copy } = useCopyFeedback();

  // Export / Save to Workspace modal
  const [exportModalOpen, setExportModalOpen] = useState(false);

  // Save Query modal
  const [saveQueryOpen, setSaveQueryOpen] = useState(false);
  const [saveQueryName, setSaveQueryName] = useState('');
  const [saveQueryDesc, setSaveQueryDesc] = useState('');
  const [savingQuery, setSavingQuery] = useState(false);

  // Side File Preview drawer state
  const [previewTab, setPreviewTab] = useState<'native' | 'table'>('native');
  const [previewRaw, setPreviewRaw] = useState<FileRawResponse | null>(null);
  const [previewData, setPreviewData] = useState<FileDataResponse | null>(null);
  const [previewLoading, setPreviewLoading] = useState(false);

  const textareaRef = useRef<HTMLTextAreaElement | null>(null);
  const queryAbortRef = useRef<AbortController | null>(null);
  const lazyFormatAbortRef = useRef<AbortController | null>(null);
  // Initialize to 0 so Pool -> Query cross-section mount fires immediately!
  const lastHandledNonceRef = useRef(0);

  const inputPath = activeFile?.path;
  const previewPath = previewFile?.path ?? null;
  const previewIsBinaryTabular = Boolean(
    previewFile?.is_binary && previewFile?.is_tabular,
  );

  const execute = useCallback(
    async (overrideLang?: QueryLang, overrideExpr?: string) => {
      const useLang = overrideLang ?? lang;
      const useExpr = overrideExpr ?? expr;
      if (!useExpr.trim()) return;

      queryAbortRef.current?.abort();
      const ctrl = new AbortController();
      queryAbortRef.current = ctrl;

      setRunning(true);
      setError(null);
      try {
        // Query Workbench uses its own independent queryInputPath (never Explorer's sheet/table!)
        const res = await runQuery(
          {
            lang: useLang,
            expr: useExpr,
            path: inputPath,
            limit: 500,
          },
          ctrl.signal,
        );
        if (ctrl.signal.aborted) return;
        setResult(res);
        setFormattedRes(null);
        setFormatError(null);
        setOutputMode((prev) => (res.columns.length > 0 ? prev : 'format'));
      } catch (e) {
        if (ctrl.signal.aborted) return;
        setError(e instanceof Error ? e.message : String(e));
      } finally {
        if (!ctrl.signal.aborted) setRunning(false);
      }
    },
    [lang, expr, inputPath],
  );

  // Run automatically when triggered explicitly via runNonce (e.g. Pool -> Query File)
  useEffect(() => {
    if (runNonce === 0 || runNonce === lastHandledNonceRef.current) return;
    lastHandledNonceRef.current = runNonce;
    onConsumeRunNonce?.();
    void execute(lang, expr);
  }, [runNonce, execute, lang, expr, onConsumeRunNonce]);

  // Live query preview (350ms debounce, cancels in-flight requests)
  useEffect(() => {
    if (!livePreview || !expr.trim()) return;
    const timer = window.setTimeout(() => {
      void execute(lang, expr);
    }, 350);
    return () => window.clearTimeout(timer);
  }, [livePreview, lang, expr, inputPath, execute]);

  // Cleanup in-flight requests on unmount
  useEffect(() => {
    return () => {
      queryAbortRef.current?.abort();
      lazyFormatAbortRef.current?.abort();
    };
  }, []);

  const formatPayload = useMemo(
    () => (result ? fmtOpts.buildFormatRequest(result.rows) : null),
    [result, fmtOpts.buildFormatRequest],
  );

  // ONLY call /api/v1/format automatically when outputMode === 'format'
  useEffect(() => {
    if (outputMode !== 'format' || !formatPayload) {
      return;
    }
    const ctrl = new AbortController();
    setFormattedRes(null);
    setFormatting(true);
    setFormatError(null);
    formatValue(formatPayload, ctrl.signal)
      .then((res) => {
        if (!ctrl.signal.aborted) setFormattedRes(res);
      })
      .catch((e) => {
        if (!ctrl.signal.aborted) {
          setFormattedRes(null);
          setFormatError(e instanceof Error ? e.message : String(e));
        }
      })
      .finally(() => {
        if (!ctrl.signal.aborted) setFormatting(false);
      });
    return () => ctrl.abort();
  }, [outputMode, formatPayload]);

  // Clear cached formattedRes when target/options change while in Table mode
  useEffect(() => {
    if (outputMode === 'table') {
      setFormattedRes(null);
      setFormatError(null);
    }
  }, [outputMode, formatPayload]);

  // Lazily ensure formatted output for Copy / Download / Save to Workspace when in Table mode
  const ensureFormatted = useCallback(async (): Promise<ConvertResponse | null> => {
    if (!result || !formatPayload) return null;
    if (formattedRes && formattedRes.to === fmtOpts.target) {
      return formattedRes;
    }
    // Fast-path plain pretty JSON without network roundtrip when using default JSON
    if (
      fmtOpts.target === 'json' &&
      !fmtOpts.sharedWriteFields.compact &&
      !fmtOpts.sharedWriteFields.sort_keys &&
      !fmtOpts.sharedWriteFields.ascii &&
      !fmtOpts.sharedWriteFields.tab &&
      (fmtOpts.sharedWriteFields.indent === undefined ||
        fmtOpts.sharedWriteFields.indent === 2)
    ) {
      const content = JSON.stringify(result.rows, null, 2);
      const synthetic: ConvertResponse = {
        to: 'json',
        is_binary: false,
        byte_len: new TextEncoder().encode(content).length,
        content,
        dropped_facts: [],
      };
      setFormattedRes(synthetic);
      return synthetic;
    }
    lazyFormatAbortRef.current?.abort();
    const ctrl = new AbortController();
    lazyFormatAbortRef.current = ctrl;
    setFormatting(true);
    setFormatError(null);
    try {
      const res = await formatValue(formatPayload, ctrl.signal);
      if (ctrl.signal.aborted) return null;
      setFormattedRes(res);
      return res;
    } catch (e) {
      if (!ctrl.signal.aborted) {
        setFormatError(e instanceof Error ? e.message : String(e));
      }
      return null;
    } finally {
      if (!ctrl.signal.aborted) setFormatting(false);
    }
  }, [
    result,
    formatPayload,
    formattedRes,
    fmtOpts.target,
    fmtOpts.sharedWriteFields,
  ]);

  // Load preview file contents keyed on previewPath (not object reference!)
  useEffect(() => {
    if (!previewPath) {
      setPreviewRaw(null);
      setPreviewData(null);
      return;
    }
    const ctrl = new AbortController();
    setPreviewRaw(null);
    setPreviewData(null);
    setPreviewLoading(true);
    setPreviewTab(previewIsBinaryTabular ? 'table' : 'native');
    Promise.all([
      fetchFileRaw(previewPath, ctrl.signal).catch(() => null),
      fetchFileData(previewPath, { offset: 0, limit: 40 }, ctrl.signal).catch(
        () => null,
      ),
    ])
      .then(([raw, data]) => {
        if (!ctrl.signal.aborted) {
          setPreviewRaw(raw);
          setPreviewData(data);
        }
      })
      .finally(() => {
        if (!ctrl.signal.aborted) setPreviewLoading(false);
      });
    return () => ctrl.abort();
  }, [previewPath, previewIsBinaryTabular]);

  const toggleLivePreview = () => {
    setLivePreview((prev) => {
      if (prev) {
        queryAbortRef.current?.abort();
        setRunning(false);
      }
      return !prev;
    });
  };

  const insertPathAtCursor = (path: string) => {
    const token = `'${path}'`;
    const ta = textareaRef.current;
    if (ta) {
      const start = ta.selectionStart ?? expr.length;
      const end = ta.selectionEnd ?? expr.length;
      const next = expr.slice(0, start) + token + expr.slice(end);
      onExprChange(next);
      window.requestAnimationFrame(() => {
        ta.focus();
        const pos = start + token.length;
        ta.setSelectionRange(pos, pos);
      });
    } else {
      onExprChange(expr.trim() ? `${expr} ${token}` : token);
    }
    onNotify('Inserted path at cursor', token);
    if (window.innerWidth < 1024) {
      onClosePreviewFile();
    }
  };

  const handleCopyResult = async () => {
    if (!result) return;
    const formatted =
      outputMode === 'format' ? formattedRes : await ensureFormatted();
    if (formatted?.is_binary) return;
    const text = formatted?.content ?? JSON.stringify(result.rows, null, 2);
    const ok = await copy(text);
    if (ok) {
      onNotify(
        'Copied query output',
        `${result.count} rows (${fmtOpts.target.toUpperCase()})`,
      );
    }
  };

  const handleDownloadResult = async () => {
    if (!result) return;
    const formatted = await ensureFormatted();
    const meta = ALL_SPECS.find((s) => s.id === fmtOpts.target);
    const ext = meta?.ext ?? fmtOpts.target.split(':')[0];
    const filename = `query-result.${ext}`;
    if (formatted) {
      downloadConvertResponse(formatted, filename);
    } else {
      downloadTextFile(JSON.stringify(result.rows, null, 2), 'query-result.json');
    }
  };

  const handleOpenExportModal = async () => {
    if (readOnly || !result) return;
    const formatted = await ensureFormatted();
    if (formatted) {
      setExportModalOpen(true);
    }
  };

  const openSaveQueryModal = () => {
    if (readOnly) return;
    setSaveQueryName(activeSavedQuery?.name ?? '');
    setSaveQueryDesc(activeSavedQuery?.description ?? '');
    setSaveQueryOpen(true);
  };

  const submitSaveQuery = async (asNew: boolean) => {
    if (readOnly) return;
    const name = saveQueryName.trim();
    if (!name || !expr.trim()) return;
    setSavingQuery(true);
    try {
      await onSaveQuery({
        id: !asNew && activeSavedQuery ? activeSavedQuery.id : undefined,
        name,
        lang,
        expr,
        file: activeFile?.path ?? null,
        description: saveQueryDesc.trim(),
      });
      setSaveQueryOpen(false);
    } finally {
      setSavingQuery(false);
    }
  };

  const exportExt = useMemo(() => {
    const meta = ALL_SPECS.find((s) => s.id === fmtOpts.target);
    return meta?.ext ?? fmtOpts.target.split(':')[0];
  }, [fmtOpts.target]);

  const previewNativeSnippet = useMemo(() => {
    if (!previewRaw?.content) return '';
    return previewRaw.content.split('\n').slice(0, 200).join('\n');
  }, [previewRaw?.content]);

  return (
    <div className="flex h-full bg-surface overflow-hidden relative">
      {/* Main Query Canvas */}
      <div className="flex-1 min-w-0 flex flex-col h-full overflow-hidden">
        {/* Query Toolbar */}
        <div className="px-3 md:px-5 py-2.5 border-b border-outline-variant bg-surface-container-low/70 flex flex-wrap items-center justify-between gap-2.5 shrink-0">
          <div className="flex flex-wrap items-center gap-2">
            <div
              role="tablist"
              aria-label="Query language"
              className="inline-flex items-center rounded-sm border border-outline-variant bg-surface p-0.5 overflow-x-auto no-scrollbar max-w-full"
            >
              {QUERY_LANGS.map((item) => {
                const active = lang === item.id;
                return (
                  <button
                    key={item.id}
                    type="button"
                    role="tab"
                    aria-selected={active}
                    onClick={() => onLangChange(item.id)}
                    className={`px-2.5 py-1 rounded-xs text-xs font-medium whitespace-nowrap transition-colors ${
                      active
                        ? 'bg-surface-container-high text-primary font-semibold'
                        : 'text-on-surface-variant hover:text-on-surface'
                    }`}
                  >
                    {item.label}
                  </button>
                );
              })}
            </div>

            {activeFile && (
              <span className="inline-flex items-center gap-1.5 px-2 py-1 rounded-sm bg-surface border border-outline-variant text-[11px] font-mono text-on-surface">
                <FolderInput className="w-3 h-3 text-primary shrink-0" />
                <span className="truncate max-w-[180px]">{activeFile.path}</span>
                <button
                  type="button"
                  title="Unbind input file"
                  aria-label="Unbind input file"
                  onClick={() => onSelectInputFile(null)}
                  className="text-on-surface-variant hover:text-error"
                >
                  <X className="w-3 h-3" />
                </button>
              </span>
            )}
          </div>

          <div className="flex flex-wrap items-center gap-2">
            {/* Live Query Preview Switch (OFF by default) */}
            <button
              type="button"
              role="switch"
              aria-checked={livePreview}
              title="Auto-runs query ~350ms after typing stops. Keep OFF for very large files."
              onClick={toggleLivePreview}
              className={`btn-press inline-flex items-center gap-1.5 px-2.5 py-1 rounded-sm border text-xs font-medium ${
                livePreview
                  ? 'bg-primary-container/60 border-primary/50 text-on-primary-container'
                  : 'bg-surface border-outline-variant text-on-surface-variant hover:text-on-surface'
              }`}
            >
              <Zap
                className={`w-3.5 h-3.5 ${
                  livePreview ? 'text-primary fill-primary/30' : ''
                }`}
              />
              <span>Live preview</span>
              <span
                className={`inline-flex h-3.5 w-6 items-center rounded-full p-0.5 transition-colors ${
                  livePreview ? 'bg-primary/40' : 'bg-surface-container-high'
                }`}
              >
                <span
                  className={`h-2.5 w-2.5 rounded-full transition-transform ${
                    livePreview
                      ? 'translate-x-2.5 bg-primary'
                      : 'translate-x-0 bg-outline'
                  }`}
                />
              </span>
            </button>

            {/* Save Query Button (gated on readOnly) */}
            <button
              type="button"
              disabled={readOnly || !expr.trim()}
              title={readOnly ? 'Read-only mount' : 'Save query'}
              onClick={openSaveQueryModal}
              className="btn-press inline-flex items-center gap-1.5 px-2.5 py-1 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-on-surface hover:border-secondary/50 hover:text-secondary disabled:opacity-40"
            >
              <Bookmark className="w-3.5 h-3.5" />
              <span>Save</span>
            </button>

            {/* Run Query Button */}
            <button
              type="button"
              disabled={running || !expr.trim()}
              onClick={() => void execute()}
              className="btn-press inline-flex items-center gap-1.5 px-3 py-1 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90 disabled:opacity-50"
            >
              <Play className="w-3.5 h-3.5 fill-current" />
              <span>{running ? 'Running...' : 'Run'}</span>
              <span className="hidden sm:inline text-[10px] opacity-75 font-mono">
                ⌘↵
              </span>
            </button>
          </div>
        </div>

        {/* Editor Area */}
        <div className="px-3 md:px-5 py-3 border-b border-outline-variant bg-surface-container-low/30 shrink-0 space-y-2">
          <textarea
            ref={textareaRef}
            rows={4}
            value={expr}
            onChange={(e) => onExprChange(e.target.value)}
            onKeyDown={(e) => {
              if ((e.metaKey || e.ctrlKey) && e.key === 'Enter') {
                e.preventDefault();
                void execute();
              }
            }}
            placeholder={
              lang === 'sql'
                ? "SELECT * FROM 'cities.csv' WHERE pop > 500"
                : lang === 'jq'
                  ? '.[] | {name, value}'
                  : lang === 'jsonpath'
                    ? '$[*].name'
                    : lang === 'css'
                      ? 'table tr text{}'
                      : '//item/name'
            }
            className="w-full rounded-sm border border-outline-variant bg-surface p-3 font-mono text-mono-md text-on-surface placeholder:text-on-surface-variant/60 focus:outline-none focus:border-primary resize-y"
          />
          <div className="flex flex-wrap items-center justify-between gap-2 text-[11px] font-mono text-on-surface-variant">
            <span>
              {activeFile
                ? `Primary input: ${activeFile.path}`
                : "Workspace scope — reference any file in SQL via FROM 'path'"}
            </span>
            {livePreview && (
              <span className="inline-flex items-center gap-1.5 text-primary">
                <span className="w-1.5 h-1.5 rounded-full bg-primary animate-pulse" />
                Live auto-run active (350ms debounce)
              </span>
            )}
          </div>
        </div>

        {/* Results Area */}
        <div className="flex-1 min-h-0 overflow-hidden flex flex-col bg-surface">
          {error && (
            <div className="m-4 p-3.5 rounded-sm border border-error/40 bg-error-container text-xs font-mono text-on-error-container whitespace-pre-wrap">
              {error}
            </div>
          )}

          {result && (
            <>
              {/* Output Controls Bar */}
              <div className="px-3 md:px-5 py-2 border-b border-outline-variant bg-surface-container-low/50 flex flex-wrap items-center justify-between gap-2 text-xs shrink-0">
                <div className="flex flex-wrap items-center gap-2.5">
                  <span className="tabular-nums text-on-surface-variant">
                    <strong className="text-on-surface">
                      {result.count.toLocaleString()}
                    </strong>{' '}
                    {result.count === 1 ? 'row' : 'rows'}
                    {result.truncated ? ' (capped)' : ''}
                  </span>
                  <span className="inline-flex items-center gap-1 text-on-surface-variant font-mono tabular-nums">
                    <Clock className="w-3 h-3" />
                    {result.elapsed_ms.toFixed(1)} ms
                  </span>

                  <div className="inline-flex rounded-sm border border-outline-variant bg-surface p-0.5">
                    <button
                      type="button"
                      disabled={result.columns.length === 0}
                      onClick={() => setOutputMode('table')}
                      className={`inline-flex items-center gap-1 px-2 py-0.5 rounded-xs text-[11px] font-medium disabled:opacity-40 transition-colors ${
                        outputMode === 'table'
                          ? 'bg-surface-container-high text-primary'
                          : 'text-on-surface-variant hover:text-on-surface'
                      }`}
                    >
                      <TableIcon className="w-3 h-3" />
                      <span>Table</span>
                    </button>
                    <button
                      type="button"
                      onClick={() => setOutputMode('format')}
                      className={`inline-flex items-center gap-1 px-2 py-0.5 rounded-xs text-[11px] font-medium transition-colors ${
                        outputMode === 'format'
                          ? 'bg-surface-container-high text-primary'
                          : 'text-on-surface-variant hover:text-on-surface'
                      }`}
                    >
                      <Code2 className="w-3 h-3" />
                      <span>Format</span>
                    </button>
                  </div>

                  {/* Full Stury Format Dropdown + shared inline options */}
                  <div className="flex flex-wrap items-center gap-1.5">
                    <select
                      aria-label="Output format"
                      value={fmtOpts.target}
                      onChange={(e) => {
                        fmtOpts.setTarget(e.target.value);
                        setOutputMode('format');
                      }}
                      className="px-2 py-1 rounded-sm bg-surface border border-outline-variant font-mono text-[11px] text-on-surface focus:outline-none focus:border-primary"
                    >
                      {FORMAT_GROUPS.map((g) => (
                        <optgroup key={g.id} label={g.label}>
                          {g.specs.map((s) => (
                            <option key={s.id} value={s.id}>
                              {s.label}
                            </option>
                          ))}
                        </optgroup>
                      ))}
                    </select>

                    {outputMode === 'format' && (
                      <FormatOptionsBar options={fmtOpts} variant="inline" />
                    )}
                  </div>
                </div>

                {/* Copy & Export Controls */}
                <div className="flex items-center gap-1.5">
                  {(!formattedRes?.is_binary || outputMode === 'table') && (
                    <button
                      type="button"
                      disabled={formatting}
                      onClick={() => void handleCopyResult()}
                      className="btn-press inline-flex items-center gap-1 px-2.5 py-1 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-on-surface hover:text-primary disabled:opacity-40"
                    >
                      {copiedOutput ? (
                        <Check className="w-3.5 h-3.5 text-success" />
                      ) : (
                        <Copy className="w-3.5 h-3.5" />
                      )}
                      <span>{copiedOutput ? 'Copied' : 'Copy'}</span>
                    </button>
                  )}

                  <button
                    type="button"
                    disabled={
                      readOnly ||
                      formatting ||
                      (outputMode === 'format' &&
                        (!formattedRes || Boolean(formatError)))
                    }
                    onClick={() => void handleOpenExportModal()}
                    title={
                      readOnly
                        ? 'Read-only mount'
                        : 'Save formatted query output into workspace'
                    }
                    className="btn-press inline-flex items-center gap-1 px-2.5 py-1 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90 disabled:opacity-40"
                  >
                    <Save className="w-3.5 h-3.5" />
                    <span>Save to Workspace</span>
                  </button>

                  <button
                    type="button"
                    disabled={
                      formatting ||
                      (outputMode === 'format' &&
                        (!formattedRes || Boolean(formatError)))
                    }
                    onClick={() => void handleDownloadResult()}
                    title="Download locally"
                    className="btn-press inline-flex items-center gap-1 px-2 py-1 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-on-surface hover:bg-surface-container-high disabled:opacity-40"
                  >
                    <Download className="w-3.5 h-3.5" />
                    <span className="hidden sm:inline">Download</span>
                  </button>
                </div>
              </div>

              {/* Output Body */}
              <div className="flex-1 min-h-0 overflow-hidden flex flex-col bg-surface">
                {outputMode === 'table' && result.columns.length > 0 ? (
                  <div className="flex-1 overflow-auto">
                    <table className="w-full border-collapse text-xs">
                      <thead className="sticky top-0 bg-surface-container-low border-b border-outline-variant">
                        <tr>
                          <th className="w-10 px-3 py-2 text-right font-mono text-[10px] text-on-surface-variant border-r border-outline-variant/60">
                            #
                          </th>
                          {result.columns.map((c) => (
                            <th
                              key={c}
                              className="px-3.5 py-2 text-left font-semibold text-on-surface border-r border-outline-variant/60 whitespace-nowrap"
                            >
                              {c}
                            </th>
                          ))}
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-outline-variant/50">
                        {result.rows.map((r, i) => {
                          const obj =
                            r && typeof r === 'object'
                              ? (r as Record<string, unknown>)
                              : {};
                          return (
                            <tr
                              key={i}
                              className="hover:bg-surface-container-low/75 transition-colors"
                            >
                              <td className="px-3 py-1.5 text-right font-mono text-[10px] text-on-surface-variant/80 border-r border-outline-variant/40 tabular-nums">
                                {i + 1}
                              </td>
                              {result.columns.map((c) => {
                                const v = obj[c];
                                return (
                                  <td
                                    key={c}
                                    className="px-3.5 py-1.5 border-r border-outline-variant/40 font-mono text-[12px] text-on-surface max-w-sm truncate"
                                  >
                                    {v === null || v === undefined ? (
                                      <span className="text-outline italic">
                                        null
                                      </span>
                                    ) : typeof v === 'boolean' ? (
                                      <span className="text-secondary">
                                        {String(v)}
                                      </span>
                                    ) : typeof v === 'number' ? (
                                      <span className="text-primary tabular-nums">
                                        {String(v)}
                                      </span>
                                    ) : typeof v === 'object' ? (
                                      JSON.stringify(v)
                                    ) : (
                                      String(v)
                                    )}
                                  </td>
                                );
                              })}
                            </tr>
                          );
                        })}
                      </tbody>
                    </table>
                  </div>
                ) : formatting ? (
                  <div className="p-5 space-y-2 max-w-xl">
                    <div className="h-3.5 rounded-xs animate-shimmer w-1/3" />
                    <div className="h-3.5 rounded-xs animate-shimmer w-4/5" />
                    <div className="h-3.5 rounded-xs animate-shimmer w-2/3" />
                  </div>
                ) : formatError ? (
                  <div className="m-4 p-3.5 rounded-sm border border-error/40 bg-error-container text-xs font-mono text-on-error-container">
                    {formatError}
                  </div>
                ) : formattedRes?.is_binary ? (
                  <div className="flex-1 overflow-auto">
                    <BinaryOutputCard
                      title={`Binary ${fmtOpts.target.toUpperCase()} Output Ready`}
                      format={fmtOpts.target}
                      byteLen={formattedRes.byte_len}
                      description={
                        <>
                          Encoded {result.count.toLocaleString()} rows into{' '}
                          <span className="font-mono text-on-surface">
                            {formatBytes(formattedRes.byte_len)}
                          </span>{' '}
                          of {fmtOpts.target.toUpperCase()}. Save directly into
                          the workspace or download locally.
                        </>
                      }
                      readOnly={readOnly}
                      saveLabel="Save to Workspace"
                      onSave={() => setExportModalOpen(true)}
                      onDownload={() => void handleDownloadResult()}
                    />
                  </div>
                ) : (
                  <CodeViewer
                    content={formattedRes?.content ?? ''}
                    format={fmtOpts.target}
                  />
                )}
              </div>
            </>
          )}

          {!result && !error && (
            <div className="flex-1 flex flex-col items-center justify-center text-center p-6 text-xs text-on-surface-variant gap-2">
              <p>
                Write a{' '}
                <span className="font-mono uppercase text-primary">{lang}</span>{' '}
                query and press{' '}
                <span className="font-mono mx-0.5 px-1.5 py-0.5 rounded-xs bg-surface-container text-on-surface">
                  ⌘↵
                </span>{' '}
                to run.
              </p>
              <p className="text-[11px] text-on-surface-variant/80 max-w-md">
                Click any file in the left sidebar to preview its structure and insert its path without overwriting your query.
              </p>
            </div>
          )}
        </div>
      </div>

      {/* Mobile Scrim Backdrop for File Preview Drawer */}
      {previewFile && (
        <div
          aria-hidden="true"
          onClick={onClosePreviewFile}
          className="lg:hidden absolute inset-0 z-10 bg-surface/65 backdrop-blur-[1px]"
        />
      )}

      {/* File Preview Slide-Over Drawer (NEVER overwrites query!) */}
      {previewFile && (
        <aside className="animate-drawer-right-in absolute inset-y-0 right-0 lg:static z-20 w-full max-w-[400px] lg:w-[380px] shrink-0 bg-surface-container-low border-l border-outline-variant flex flex-col shadow-2xl lg:shadow-none">
          <header className="px-3.5 py-2.5 border-b border-outline-variant flex items-center justify-between gap-2 shrink-0">
            <div className="min-w-0 flex items-center gap-2">
              <FileCode2 className="w-3.5 h-3.5 text-primary shrink-0" />
              <div className="min-w-0">
                <div className="font-mono text-xs font-semibold text-on-surface truncate">
                  {previewFile.path.split('/').pop()}
                </div>
                <div className="font-mono text-[10px] text-on-surface-variant truncate">
                  {previewFile.path}
                </div>
              </div>
            </div>
            <button
              type="button"
              aria-label="Close file preview"
              onClick={onClosePreviewFile}
              className="min-w-[32px] min-h-[32px] lg:min-w-0 lg:min-h-0 p-1.5 lg:p-1 rounded-xs text-on-surface-variant hover:text-on-surface hover:bg-surface-container shrink-0 flex items-center justify-center"
            >
              <X className="w-3.5 h-3.5" />
            </button>
          </header>

          {/* Actions: Insert 'path' & Set as Input */}
          <div className="px-3.5 py-2 border-b border-outline-variant bg-surface/50 flex flex-wrap items-center justify-between gap-2 shrink-0">
            <div className="flex items-center gap-1.5">
              <button
                type="button"
                onClick={() => insertPathAtCursor(previewFile.path)}
                className="btn-press inline-flex items-center gap-1 px-2.5 py-1 rounded-sm bg-primary text-on-primary text-[11px] font-semibold hover:opacity-90"
              >
                <Plus className="w-3 h-3" />
                <span>Insert &apos;path&apos;</span>
              </button>
              <button
                type="button"
                onClick={() => {
                  onSelectInputFile(previewFile.path);
                  onNotify('Bound primary input', previewFile.path);
                }}
                className={`btn-press inline-flex items-center gap-1 px-2.5 py-1 rounded-sm border text-[11px] font-medium ${
                  activeFile?.path === previewFile.path
                    ? 'bg-secondary-container border-secondary/45 text-on-secondary-container'
                    : 'bg-surface-container border-outline-variant text-on-surface hover:border-primary/50'
                }`}
              >
                <FolderInput className="w-3 h-3" />
                <span>
                  {activeFile?.path === previewFile.path
                    ? 'Primary Input'
                    : 'Set as Input'}
                </span>
              </button>
            </div>

            <span
              className={`font-mono text-[10px] px-1.5 py-0.5 rounded-xs border uppercase ${formatBadgeClass(
                previewFile.format,
              )}`}
            >
              {formatLabel(previewFile.format)}
            </span>
          </div>

          {/* Native / Table Toggle */}
          <div className="px-3.5 py-1.5 border-b border-outline-variant/70 flex items-center justify-between text-[11px] shrink-0">
            <div className="inline-flex rounded-sm border border-outline-variant bg-surface p-0.5">
              <button
                type="button"
                onClick={() => setPreviewTab('native')}
                className={`px-2 py-0.5 rounded-xs font-medium ${
                  previewTab === 'native'
                    ? 'bg-surface-container-high text-primary'
                    : 'text-on-surface-variant'
                }`}
              >
                Native
              </button>
              <button
                type="button"
                disabled={previewData?.kind !== 'table'}
                onClick={() => setPreviewTab('table')}
                className={`px-2 py-0.5 rounded-xs font-medium disabled:opacity-40 ${
                  previewTab === 'table'
                    ? 'bg-surface-container-high text-primary'
                    : 'text-on-surface-variant'
                }`}
              >
                Table
              </button>
            </div>
            <span className="font-mono text-on-surface-variant tabular-nums">
              {formatBytes(previewFile.size)}
            </span>
          </div>

          {/* Preview Content */}
          <div className="flex-1 min-h-0 overflow-hidden flex flex-col bg-surface">
            {previewLoading ? (
              <div className="p-4 space-y-2">
                <div className="h-3 rounded-xs animate-shimmer w-1/2" />
                <div className="h-3 rounded-xs animate-shimmer w-5/6" />
                <div className="h-3 rounded-xs animate-shimmer w-2/3" />
              </div>
            ) : previewTab === 'table' && previewData?.page ? (
              <div className="flex-1 overflow-auto">
                <table className="w-full border-collapse text-[11px] font-mono">
                  <thead className="sticky top-0 bg-surface-container-low border-b border-outline-variant">
                    <tr>
                      {previewData.page.headers.map((h) => (
                        <th
                          key={h}
                          className="px-2.5 py-1.5 text-left font-semibold text-on-surface border-r border-outline-variant/60 whitespace-nowrap"
                        >
                          {h}
                        </th>
                      ))}
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-outline-variant/50">
                    {previewData.page.rows.slice(0, 30).map((row, idx) => {
                      const obj =
                        row && typeof row === 'object' && !Array.isArray(row)
                          ? (row as Record<string, unknown>)
                          : null;
                      return (
                        <tr key={idx}>
                          {previewData.page!.headers.map((h, ci) => {
                            const v = obj
                              ? obj[h]
                              : Array.isArray(row)
                                ? row[ci]
                                : undefined;
                            return (
                              <td
                                key={h}
                                className="px-2.5 py-1 border-r border-outline-variant/40 text-on-surface-variant max-w-[140px] truncate"
                              >
                                {v === null || v === undefined
                                  ? 'null'
                                  : String(v)}
                              </td>
                            );
                          })}
                        </tr>
                      );
                    })}
                  </tbody>
                </table>
              </div>
            ) : previewRaw?.is_binary ? (
              <div className="p-4 text-xs text-on-surface-variant space-y-2">
                <p>
                  Binary{' '}
                  <span className="font-mono uppercase">{previewRaw.format}</span>{' '}
                  file ({formatBytes(previewRaw.size)}).
                </p>
                {previewData?.kind === 'table' && (
                  <button
                    type="button"
                    onClick={() => setPreviewTab('table')}
                    className="text-primary hover:underline font-medium"
                  >
                    Switch to Table preview →
                  </button>
                )}
              </div>
            ) : previewRaw?.content ? (
              <CodeViewer
                content={previewNativeSnippet}
                format={previewRaw.format}
                compact
              />
            ) : (
              <div className="p-4 text-xs text-on-surface-variant">
                Preview unavailable.
              </div>
            )}
          </div>
        </aside>
      )}

      {/* Portaled Save Query Modal */}
      <Modal
        open={saveQueryOpen && !readOnly}
        onClose={() => setSaveQueryOpen(false)}
        ariaLabelledBy="save-query-title"
        maxWidthClassName="max-w-md"
      >
        <header className="px-4 py-3 border-b border-outline-variant flex items-center justify-between shrink-0">
          <div className="flex items-center gap-2">
            <Bookmark className="w-4 h-4 text-secondary" />
            <h2
              id="save-query-title"
              className="font-headline text-title-md font-semibold text-on-surface"
            >
              Save Query
            </h2>
          </div>
          <button
            type="button"
            aria-label="Close save query dialog"
            onClick={() => setSaveQueryOpen(false)}
            className="w-8 h-8 rounded-sm text-on-surface-variant hover:text-on-surface hover:bg-surface-container-high flex items-center justify-center"
          >
            <X className="w-4 h-4" />
          </button>
        </header>

        <div className="p-4 space-y-3 overflow-y-auto">
          <div className="space-y-1">
            <label className="text-xs font-medium text-on-surface-variant">
              Query Name
            </label>
            <input
              type="text"
              autoFocus
              value={saveQueryName}
              onChange={(e) => setSaveQueryName(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === 'Enter') void submitSaveQuery(!activeSavedQuery);
              }}
              placeholder="e.g. Top 20 Cities by Population"
              className="w-full px-3 py-1.5 rounded-sm bg-surface border border-outline-variant text-xs text-on-surface focus:outline-none focus:border-primary"
            />
          </div>

          <div className="space-y-1">
            <label className="text-xs font-medium text-on-surface-variant">
              Description (optional)
            </label>
            <input
              type="text"
              value={saveQueryDesc}
              onChange={(e) => setSaveQueryDesc(e.target.value)}
              placeholder="Short note about what this query returns"
              className="w-full px-3 py-1.5 rounded-sm bg-surface border border-outline-variant text-xs text-on-surface focus:outline-none focus:border-primary"
            />
          </div>

          <div className="rounded-sm bg-surface border border-outline-variant p-2.5 font-mono text-[11px] text-on-surface-variant max-h-24 overflow-auto">
            <span className="text-primary uppercase mr-2">{lang}</span>
            <span className="text-on-surface">{expr}</span>
          </div>
        </div>

        <footer className="px-4 py-3 border-t border-outline-variant bg-surface-container-low flex flex-wrap items-center justify-end gap-2 shrink-0">
          <button
            type="button"
            onClick={() => setSaveQueryOpen(false)}
            className="px-3 py-1.5 rounded-sm text-xs text-on-surface-variant hover:text-on-surface"
          >
            Cancel
          </button>
          {activeSavedQuery && (
            <button
              type="button"
              disabled={savingQuery || !saveQueryName.trim()}
              onClick={() => void submitSaveQuery(false)}
              className="btn-press px-3 py-1.5 rounded-sm bg-surface-container-high border border-outline text-xs font-medium text-on-surface hover:text-primary disabled:opacity-40"
            >
              Update Existing
            </button>
          )}
          <button
            type="button"
            disabled={savingQuery || !saveQueryName.trim()}
            onClick={() => void submitSaveQuery(true)}
            className="btn-press px-3.5 py-1.5 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90 disabled:opacity-40"
          >
            {savingQuery ? 'Saving...' : 'Save as New'}
          </button>
        </footer>
      </Modal>

      {/* Portaled Save Query Output to Workspace Modal */}
      <SaveToWorkspaceModal
        open={exportModalOpen}
        title={`Export Query Result (${fmtOpts.target.toUpperCase()})`}
        suggestedPath={`query-result.${exportExt}`}
        content={
          formattedRes?.is_binary
            ? (formattedRes.base64 ?? '')
            : (formattedRes?.content ??
              JSON.stringify(result?.rows ?? [], null, 2))
        }
        isBase64={Boolean(formattedRes?.is_binary)}
        byteLen={formattedRes?.byte_len}
        readOnly={readOnly}
        onClose={() => setExportModalOpen(false)}
        onSaved={(res, openInTab) => onFileSaved(res, openInTab)}
      />
    </div>
  );
}
