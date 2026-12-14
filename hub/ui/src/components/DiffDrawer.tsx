import { useCallback, useEffect, useRef, useState } from 'react';
import { GitCompare, Save, X } from 'lucide-react';
import type { EditPreviewResponse, StagedOp } from '../types';
import { ApiClientError, commitEdit, opsToPayload, previewEdit } from '../api';
import { DiffViewer } from './ui/DiffViewer';
import { Modal } from './ui/Modal';

interface DiffDrawerProps {
  path: string;
  etag: string;
  sheet: string | undefined;
  table: string | undefined;
  stagedOps: StagedOp[];
  stagedJq: string;
  readOnly: boolean;
  openNonce?: number;
  hidePillOnMobile?: boolean;
  onDiscard: () => void;
  onCommitted: (newEtag: string) => void;
}

export function DiffDrawer({
  path,
  etag,
  sheet,
  table,
  stagedOps,
  stagedJq,
  readOnly,
  openNonce = 0,
  hidePillOnMobile = false,
  onDiscard,
  onCommitted,
}: DiffDrawerProps) {
  const [open, setOpen] = useState(false);
  const [preview, setPreview] = useState<EditPreviewResponse | null>(null);
  const [loading, setLoading] = useState(false);
  const [committing, setCommitting] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [conflict, setConflict] = useState(false);
  const [formulaProtected, setFormulaProtected] = useState(false);
  const [overwriteFormulas, setOverwriteFormulas] = useState(false);

  // Monotonic nonce tracking (parent resets openNonce to 0 on clearStaged / tab / scope changes)
  const lastNonceRef = useRef(0);
  const previewAbortRef = useRef<AbortController | null>(null);

  const count = stagedOps.length + (stagedJq.trim() ? 1 : 0);
  const countRef = useRef(count);
  countRef.current = count;

  const loadPreview = useCallback(
    async (allowFormulaOverwrite: boolean) => {
      previewAbortRef.current?.abort();
      const ctrl = new AbortController();
      previewAbortRef.current = ctrl;

      setOpen(true);
      setLoading(true);
      setError(null);
      setConflict(false);
      try {
        const res = await previewEdit(
          path,
          {
            etag,
            sheet: table ? undefined : sheet,
            table,
            ops: stagedOps.length > 0 ? opsToPayload(stagedOps) : undefined,
            jq_expr: stagedJq.trim() || undefined,
            overwrite_formulas: allowFormulaOverwrite,
          },
          ctrl.signal,
        );
        if (ctrl.signal.aborted) return;
        setPreview(res);
        setFormulaProtected(false);
      } catch (e) {
        if (ctrl.signal.aborted) return;
        setPreview(null);
        if (e instanceof ApiClientError) {
          if (e.status === 409) setConflict(true);
          if (e.formulaProtected) setFormulaProtected(true);
        }
        setError(e instanceof Error ? e.message : String(e));
      } finally {
        if (previewAbortRef.current === ctrl) {
          setLoading(false);
        }
      }
    },
    [path, etag, sheet, table, stagedOps, stagedJq],
  );

  const loadPreviewRef = useRef(loadPreview);
  loadPreviewRef.current = loadPreview;

  useEffect(() => {
    return () => {
      previewAbortRef.current?.abort();
      previewAbortRef.current = null;
    };
  }, []);

  // StrictMode-safe monotonic nonce trigger keyed strictly on [openNonce]
  useEffect(() => {
    if (openNonce === 0 || openNonce === lastNonceRef.current) return;
    const prevNonce = lastNonceRef.current;
    lastNonceRef.current = openNonce;
    let settled = false;
    if (countRef.current > 0) {
      setOverwriteFormulas(false);
      setFormulaProtected(false);
      void loadPreviewRef.current(false).finally(() => {
        settled = true;
      });
    } else {
      settled = true;
    }
    return () => {
      if (!settled) {
        previewAbortRef.current?.abort();
        previewAbortRef.current = null;
        lastNonceRef.current = prevNonce;
        setLoading(false);
      }
    };
  }, [openNonce]);

  if (count === 0) return null;

  const openPreview = () => {
    setOverwriteFormulas(false);
    setFormulaProtected(false);
    void loadPreview(false);
  };

  const closeModal = () => {
    previewAbortRef.current?.abort();
    previewAbortRef.current = null;
    setLoading(false);
    setOpen(false);
  };

  const handleCommit = async () => {
    if (readOnly || committing) return;
    setCommitting(true);
    setError(null);
    setConflict(false);
    try {
      const res = await commitEdit(path, {
        etag,
        sheet: table ? undefined : sheet,
        table,
        ops: stagedOps.length > 0 ? opsToPayload(stagedOps) : undefined,
        jq_expr: stagedJq.trim() || undefined,
        overwrite_formulas: overwriteFormulas,
      });
      setOpen(false);
      setPreview(null);
      setOverwriteFormulas(false);
      setFormulaProtected(false);
      onCommitted(res.etag);
    } catch (e) {
      if (e instanceof ApiClientError) {
        if (e.status === 409) setConflict(true);
        if (e.formulaProtected) setFormulaProtected(true);
      }
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setCommitting(false);
    }
  };

  return (
    <>
      {/* Floating Unsaved Changes Bar (safe-area aware, compact on 390px) */}
      <div
        className={`animate-toast-in fixed bottom-[calc(0.75rem+env(safe-area-inset-bottom))] md:bottom-5 left-1/2 -translate-x-1/2 z-30 ${
          hidePillOnMobile ? 'hidden md:flex' : 'flex'
        } items-center gap-2 sm:gap-3 px-3 sm:px-4 py-1.5 sm:py-2 rounded-full bg-surface-container-high/95 backdrop-blur-md text-on-surface shadow-2xl border border-outline text-xs max-w-[calc(100vw-1rem)]`}
      >
        <span className="inline-flex items-center gap-1.5 sm:gap-2 font-medium whitespace-nowrap">
          <span className="w-2 h-2 rounded-full bg-warning shrink-0" />
          <span className="tabular-nums">
            {count}{' '}
            <span className="hidden sm:inline">pending </span>
            {count === 1 ? 'change' : 'changes'}
          </span>
        </span>
        <span className="text-outline">|</span>
        <button
          type="button"
          onClick={openPreview}
          className="btn-press inline-flex items-center gap-1.5 px-2.5 sm:px-3 py-1 rounded-full bg-primary text-on-primary font-semibold hover:opacity-90 whitespace-nowrap"
        >
          <GitCompare className="w-3.5 h-3.5 shrink-0" />
          <span className="sm:hidden">Preview</span>
          <span className="hidden sm:inline">Preview Changes</span>
        </button>
        <button
          type="button"
          onClick={onDiscard}
          className="text-on-surface-variant hover:text-on-surface transition-colors px-1 sm:px-1.5 whitespace-nowrap"
        >
          Discard
        </button>
      </div>

      {/* Portaled Surgical Diff Modal */}
      <Modal
        open={open}
        onClose={closeModal}
        ariaLabelledBy="diff-modal-title"
        maxWidthClassName="max-w-3xl"
        panelClassName="max-h-[86dvh]"
      >
        <div className="px-4 sm:px-5 py-3.5 border-b border-outline-variant flex items-center justify-between gap-3 shrink-0">
          <div className="min-w-0">
            <h2
              id="diff-modal-title"
              className="font-headline text-headline-md font-semibold text-on-surface"
            >
              Review Changes
            </h2>
            <p className="text-xs text-on-surface-variant font-mono mt-0.5 truncate">
              {path}
            </p>
          </div>
          <button
            type="button"
            aria-label="Close diff preview"
            onClick={closeModal}
            className="inline-flex items-center justify-center w-8 h-8 rounded-sm bg-surface-container-high text-on-surface-variant hover:text-on-surface transition-colors shrink-0"
          >
            <X className="w-4 h-4" />
          </button>
        </div>

        <div className="flex-1 overflow-auto p-4 sm:p-5">
          <DiffViewer
            preview={preview}
            loading={loading}
            error={error}
            conflict={conflict}
            formulaProtected={formulaProtected}
            overwriteFormulas={overwriteFormulas}
            onToggleOverwriteFormulas={(next) => {
              setOverwriteFormulas(next);
              void loadPreview(next);
            }}
          />
        </div>

        <div className="px-4 sm:px-5 py-3 border-t border-outline-variant bg-surface-container-low flex flex-wrap items-center justify-between gap-2 shrink-0">
          <button
            type="button"
            onClick={() => {
              closeModal();
              onDiscard();
            }}
            className="px-3 py-1.5 rounded-sm text-xs font-medium text-error hover:bg-error-container/40 transition-colors"
          >
            Discard All
          </button>
          <div className="flex items-center gap-2">
            <button
              type="button"
              onClick={closeModal}
              className="px-3.5 py-1.5 rounded-sm bg-surface-container-high text-xs font-medium text-on-surface hover:bg-surface-container-highest transition-colors"
            >
              Keep Editing
            </button>
            <button
              type="button"
              disabled={readOnly || committing || !preview || loading}
              onClick={() => void handleCommit()}
              className="btn-press inline-flex items-center gap-1.5 px-4 py-1.5 rounded-sm bg-success text-on-success text-xs font-semibold hover:opacity-90 disabled:opacity-40"
            >
              <Save className="w-3.5 h-3.5" />
              <span>{committing ? 'Applying...' : 'Apply Changes'}</span>
            </button>
          </div>
        </div>
      </Modal>
    </>
  );
}
