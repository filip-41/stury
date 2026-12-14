import { useEffect, useMemo, useRef, useState } from 'react';
import {
  AlertTriangle,
  Check,
  Copy,
  Download,
  Save,
  Sparkles,
} from 'lucide-react';
import type {
  ConvertResponse,
  FileEntry,
  SaveFileResponse,
} from '../types';
import { convertFile, formatBytes } from '../api';
import {
  ALL_SPECS,
  FORMAT_GROUPS,
  downloadConvertResponse,
  isDsvSpec,
  suggestSaveFilename,
} from '../formats';
import { useCopyFeedback } from '../hooks/useCopyFeedback';
import { useFormatOptions } from '../hooks/useFormatOptions';
import { usePresence } from '../hooks/usePresence';
import { BinaryOutputCard } from './ui/BinaryOutputCard';
import { CodeViewer } from './ui/CodeViewer';
import { FormatOptionsBar } from './ui/FormatOptionsBar';
import { SaveToWorkspaceModal } from './SaveToWorkspaceModal';

interface ConvertViewProps {
  activeFile: FileEntry;
  activeSheet: string | undefined;
  activeTable: string | undefined;
  reloadNonce?: number;
  readOnly?: boolean;
  onFileSaved?: (res: SaveFileResponse, openInTab: boolean) => void;
  onNotify?: (title: string, detail?: string) => void;
}

export function ConvertView({
  activeFile,
  activeSheet,
  activeTable,
  reloadNonce = 0,
  readOnly = false,
  onFileSaved,
  onNotify,
}: ConvertViewProps) {
  const fmtOpts = useFormatOptions({
    initialTarget: activeFile.format === 'json' ? 'yaml' : 'json',
    sourceFormat: activeFile.format,
  });

  const [result, setResult] = useState<ConvertResponse | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);
  const [saveModalOpen, setSaveModalOpen] = useState(false);
  const { copied, copy } = useCopyFeedback();

  const requestPayload = useMemo(
    () =>
      fmtOpts.buildConvertRequest({
        path: activeFile.path,
        sheet: activeSheet,
        table: activeTable,
        sourceFormat: activeFile.format,
      }),
    [
      fmtOpts.buildConvertRequest,
      activeFile.path,
      activeFile.format,
      activeSheet,
      activeTable,
    ],
  );

  // Clear previous result immediately so stale-format bytes can NEVER be saved under a new extension
  useEffect(() => {
    const ctrl = new AbortController();
    setResult(null);
    setLoading(true);
    setError(null);
    convertFile(requestPayload, ctrl.signal)
      .then((res) => {
        if (!ctrl.signal.aborted) setResult(res);
      })
      .catch((e) => {
        if (!ctrl.signal.aborted) {
          setResult(null);
          setError(e instanceof Error ? e.message : String(e));
        }
      })
      .finally(() => {
        if (!ctrl.signal.aborted) setLoading(false);
      });
    return () => ctrl.abort();
  }, [requestPayload, reloadNonce]);

  const handleCopy = async () => {
    if (loading || !result?.content) return;
    const ok = await copy(result.content);
    if (ok) {
      onNotify?.(
        'Copied converted output',
        `${fmtOpts.target.toUpperCase()} · ${formatBytes(result.byte_len)}`,
      );
    } else {
      setError('Clipboard write failed in this browser context');
    }
  };

  const handleDownload = () => {
    if (loading || !result) return;
    const base =
      activeFile.path.split('/').pop()?.replace(/\.[^.]+$/, '') ?? 'output';
    const meta = ALL_SPECS.find((f) => f.id === fmtOpts.target);
    const filename = `${base}.${meta?.ext ?? fmtOpts.target}`;
    downloadConvertResponse(result, filename);
  };

  const showXmlRootHint =
    fmtOpts.target === 'xml' &&
    error !== null &&
    error.toLowerCase().includes('single-key root');

  const showDsvGrowHint =
    isDsvSpec(fmtOpts.target) &&
    !fmtOpts.growHeader &&
    error !== null &&
    error.toLowerCase().includes('row keys');

  const suggestedPath = useMemo(
    () => suggestSaveFilename(activeFile.path, fmtOpts.target),
    [activeFile.path, fmtOpts.target],
  );

  const saveModalPresence = usePresence(saveModalOpen, 160);
  const lastSavePayloadRef = useRef<{
    title: string;
    suggestedPath: string;
    content: string;
    isBase64: boolean;
    byteLen?: number;
  } | null>(null);
  if (saveModalOpen) {
    lastSavePayloadRef.current = {
      title: `Save Converted ${fmtOpts.target.toUpperCase()}`,
      suggestedPath,
      content: result?.is_binary
        ? (result.base64 ?? '')
        : (result?.content ?? ''),
      isBase64: Boolean(result?.is_binary),
      byteLen: result?.byte_len,
    };
  }
  useEffect(() => {
    if (!saveModalPresence.mounted) {
      lastSavePayloadRef.current = null;
    }
  }, [saveModalPresence.mounted]);

  const actionsDisabled = loading || !result;

  return (
    <div className="animate-view-in flex flex-col h-full bg-surface">
      {/* Row 1: Grouped format selector + Spec dropdown + Save As / Copy / Download */}
      <div className="px-4 md:px-5 py-2.5 border-b border-outline-variant bg-surface-container-low flex flex-wrap items-center justify-between gap-2.5 shrink-0">
        <div className="flex flex-wrap items-center gap-1.5">
          <span className="text-xs font-medium text-on-surface-variant mr-0.5">
            Target:
          </span>
          {FORMAT_GROUPS.map((g) => (
            <button
              key={g.id}
              type="button"
              onClick={() => fmtOpts.selectGroup(g)}
              className={`px-2 py-1 rounded-sm text-xs font-medium transition-colors ${
                fmtOpts.activeGroup.id === g.id
                  ? 'bg-primary text-on-primary font-semibold'
                  : 'bg-surface-container border border-outline-variant text-on-surface-variant hover:border-outline hover:text-on-surface'
              }`}
            >
              {g.label}
            </button>
          ))}

          {fmtOpts.activeGroup.specs.length > 1 && (
            <label className="inline-flex items-center gap-1.5 ml-1 pl-2 border-l border-outline-variant text-xs text-on-surface-variant">
              <span>Spec</span>
              <select
                value={fmtOpts.target}
                onChange={(e) => fmtOpts.setTarget(e.target.value)}
                className="bg-surface-container border border-outline-variant rounded-sm px-2 py-1 text-xs font-mono text-on-surface focus:outline-none focus:border-primary"
              >
                {fmtOpts.activeGroup.specs.map((s) => (
                  <option key={s.id} value={s.id}>
                    {s.label}
                  </option>
                ))}
              </select>
            </label>
          )}
        </div>

        <div className="flex flex-wrap items-center gap-1.5">
          {result && !loading && (
            <span className="text-[11px] text-on-surface-variant font-mono tabular-nums mr-1">
              {formatBytes(result.byte_len)}
            </span>
          )}
          {result && !result.is_binary && (
            <button
              type="button"
              disabled={actionsDisabled}
              onClick={() => void handleCopy()}
              className="btn-press inline-flex items-center gap-1.5 px-2.5 py-1.5 rounded-sm border border-outline-variant bg-surface-container text-xs font-medium text-on-surface hover:bg-surface-container-high disabled:opacity-40"
            >
              {copied ? (
                <Check className="animate-check-pop w-3.5 h-3.5 text-success" />
              ) : (
                <Copy className="w-3.5 h-3.5" />
              )}
              <span>{copied ? 'Copied' : 'Copy'}</span>
            </button>
          )}
          <button
            type="button"
            disabled={readOnly || actionsDisabled}
            onClick={() => setSaveModalOpen(true)}
            title={
              readOnly
                ? 'Read-only mount'
                : 'Save converted file into workspace'
            }
            className="btn-press inline-flex items-center gap-1.5 px-3 py-1.5 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90 disabled:opacity-40"
          >
            <Save className="w-3.5 h-3.5" />
            <span>Save As...</span>
          </button>
          <button
            type="button"
            disabled={actionsDisabled}
            onClick={handleDownload}
            className="btn-press inline-flex items-center gap-1.5 px-2.5 py-1.5 rounded-sm border border-outline-variant bg-surface-container text-xs font-medium text-on-surface hover:bg-surface-container-high disabled:opacity-40"
          >
            <Download className="w-3.5 h-3.5" />
            <span>Download</span>
          </button>
        </div>
      </div>

      {/* Row 2: Shared context-sensitive Options bar */}
      <FormatOptionsBar
        options={fmtOpts}
        sourceFormat={activeFile.format}
        variant="bar"
      />

      {/* Dropped facts warning */}
      {!loading && result && result.dropped_facts.length > 0 && (
        <div className="mx-4 md:mx-5 mt-3 p-3 rounded-sm border border-warning/40 bg-warning-container flex items-start gap-2.5 text-xs text-on-warning-container shrink-0">
          <AlertTriangle className="w-4 h-4 text-warning shrink-0 mt-0.5" />
          <div>
            <span className="font-semibold">Dropped facts:</span> Target format{' '}
            <span className="font-mono uppercase">{result.to}</span> cannot represent{' '}
            <span className="font-mono">{result.dropped_facts.join(', ')}</span>.
          </div>
        </div>
      )}

      {/* Preview output */}
      <div className="flex-1 min-h-0 overflow-hidden bg-surface flex flex-col">
        {loading && (
          <div className="p-5 space-y-2 max-w-xl">
            <div className="h-3.5 rounded-xs animate-shimmer w-1/2" />
            <div className="h-3.5 rounded-xs animate-shimmer w-5/6" />
            <div className="h-3.5 rounded-xs animate-shimmer w-2/3" />
          </div>
        )}

        {error && (
          <div className="m-4 md:m-5 p-4 rounded-sm border border-error/40 bg-error-container text-xs font-mono text-on-error-container space-y-2.5">
            <div>{error}</div>
            {showXmlRootHint && (
              <div className="flex flex-wrap items-center gap-2 pt-1 font-sans">
                <button
                  type="button"
                  onClick={() => fmtOpts.setXmlRootImmediate('rows')}
                  className="btn-press inline-flex items-center gap-1.5 px-2.5 py-1 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90"
                >
                  <Sparkles className="w-3.5 h-3.5" />
                  <span>Wrap with root=&quot;rows&quot;</span>
                </button>
                <span className="text-on-error-container/80">
                  Or enter any valid XML element name in Root element above.
                </span>
              </div>
            )}
            {showDsvGrowHint && (
              <div className="flex flex-wrap items-center gap-2 pt-1 font-sans">
                <button
                  type="button"
                  onClick={() => fmtOpts.setGrowHeader(true)}
                  className="btn-press inline-flex items-center gap-1.5 px-2.5 py-1 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90"
                >
                  <Sparkles className="w-3.5 h-3.5" />
                  <span>Enable Grow header</span>
                </button>
                <span className="text-on-error-container/80">
                  Buffers rows to emit the union of all object keys as columns.
                </span>
              </div>
            )}
          </div>
        )}

        {!loading &&
          result &&
          (result.is_binary ? (
            <div className="flex-1 overflow-auto">
              <BinaryOutputCard
                title={`Binary ${result.to.toUpperCase()} Ready`}
                format={result.to}
                byteLen={result.byte_len}
                readOnly={readOnly}
                saveLabel="Save As..."
                onSave={() => setSaveModalOpen(true)}
                onDownload={handleDownload}
              />
            </div>
          ) : (
            <CodeViewer
              content={result.content ?? ''}
              format={fmtOpts.target}
            />
          ))}
      </div>

      {/* Presence-mounted Portaled Save As Modal (preserves 160ms exit) */}
      {saveModalPresence.mounted && lastSavePayloadRef.current && (
        <SaveToWorkspaceModal
          open={saveModalOpen}
          title={lastSavePayloadRef.current.title}
          suggestedPath={lastSavePayloadRef.current.suggestedPath}
          content={lastSavePayloadRef.current.content}
          isBase64={lastSavePayloadRef.current.isBase64}
          byteLen={lastSavePayloadRef.current.byteLen}
          readOnly={readOnly}
          onClose={() => setSaveModalOpen(false)}
          onSaved={(res, openInTab) => {
            onFileSaved?.(res, openInTab);
          }}
        />
      )}
    </div>
  );
}
