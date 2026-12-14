import { useEffect, useMemo, useRef, useState } from 'react';
import { Check, Copy, Download, Save, ShieldCheck, Wand2 } from 'lucide-react';
import type { FileEntry, SaveFileResponse } from '../../types';
import { inferSchema } from '../../api';
import { downloadTextFile } from '../../formats';
import { useCopyFeedback } from '../../hooks/useCopyFeedback';
import { usePresence } from '../../hooks/usePresence';
import { CodeViewer } from '../ui/CodeViewer';
import { SaveToWorkspaceModal } from '../SaveToWorkspaceModal';

interface InferTabProps {
  files: FileEntry[];
  activeFile: FileEntry | null;
  activeSheet: string | undefined;
  activeTable: string | undefined;
  readOnly: boolean;
  onSelectTargetFile: (path: string) => void;
  onUseInValidate: (lang: 'json' | 'ddl', text: string) => void;
  onFileSaved: (res: SaveFileResponse, openInTab: boolean) => void;
  onNotify: (title: string, detail?: string) => void;
}

export function InferTab({
  files,
  activeFile,
  activeSheet,
  activeTable,
  readOnly,
  onSelectTargetFile,
  onUseInValidate,
  onFileSaved,
  onNotify,
}: InferTabProps) {
  const [inferredLang, setInferredLang] = useState<'json' | 'ddl'>('json');
  const [inferredText, setInferredText] = useState('');
  const [inferring, setInferring] = useState(false);
  const [inferError, setInferError] = useState<string | null>(null);
  const [saveSchemaOpen, setSaveSchemaOpen] = useState(false);
  const { copied: copiedInfer, copy } = useCopyFeedback();
  const abortRef = useRef<AbortController | null>(null);

  useEffect(() => {
    abortRef.current?.abort();
    abortRef.current = null;
    setInferring(false);
    setInferredText('');
    setInferError(null);
  }, [activeFile?.path, activeSheet, activeTable]);

  useEffect(() => {
    return () => {
      abortRef.current?.abort();
    };
  }, []);

  const handleInfer = async (target: 'json' | 'ddl') => {
    if (!activeFile) return;
    abortRef.current?.abort();
    const ctrl = new AbortController();
    abortRef.current = ctrl;

    setInferring(true);
    setInferError(null);
    setInferredLang(target);
    try {
      const res = await inferSchema(
        {
          path: activeFile.path,
          sheet: activeTable ? undefined : activeSheet,
          table: activeTable,
          target_lang: target,
        },
        ctrl.signal,
      );
      if (!ctrl.signal.aborted) setInferredText(res.schema);
    } catch (e) {
      if (!ctrl.signal.aborted) {
        setInferError(e instanceof Error ? e.message : String(e));
        setInferredText('');
      }
    } finally {
      if (!ctrl.signal.aborted) setInferring(false);
    }
  };

  const suggestedSchemaPath = useMemo(() => {
    const base = activeFile?.path ?? 'schema';
    const stem = base.replace(/\.[^.]+$/, '');
    return inferredLang === 'ddl' ? `${stem}.schema.sql` : `${stem}.schema.json`;
  }, [activeFile?.path, inferredLang]);

  const inferredByteLen = useMemo(
    () => new TextEncoder().encode(inferredText).length,
    [inferredText],
  );

  const saveSchemaPresence = usePresence(saveSchemaOpen, 160);
  const lastSaveSchemaRef = useRef<{
    suggestedPath: string;
    content: string;
    byteLen: number;
  } | null>(null);
  if (saveSchemaOpen) {
    lastSaveSchemaRef.current = {
      suggestedPath: suggestedSchemaPath,
      content: inferredText,
      byteLen: inferredByteLen,
    };
  }
  useEffect(() => {
    if (!saveSchemaPresence.mounted) {
      lastSaveSchemaRef.current = null;
    }
  }, [saveSchemaPresence.mounted]);

  return (
    <div className="animate-view-in space-y-4">
      <div className="flex flex-wrap items-start justify-between gap-3 pb-3 border-b border-outline-variant">
        <div className="space-y-1">
          <h1 className="font-headline text-headline-md font-semibold text-on-surface">
            Infer Schema from Data
          </h1>
          <p className="text-xs text-on-surface-variant">
            Generate a JSON Schema or SQL CREATE TABLE DDL from any supported file format, then save it straight into your workspace.
          </p>
        </div>

        <div className="flex flex-wrap items-center gap-2">
          <select
            aria-label="Source file to infer schema from"
            value={activeFile?.path ?? ''}
            onChange={(e) => {
              if (e.target.value) onSelectTargetFile(e.target.value);
            }}
            className="px-2.5 py-1.5 rounded-sm bg-surface-container border border-outline-variant font-mono text-xs text-on-surface focus:outline-none focus:border-primary max-w-[220px]"
          >
            {!activeFile && (
              <option value="" disabled>
                Select file...
              </option>
            )}
            {files.map((f) => (
              <option key={f.path} value={f.path}>
                {f.path}
              </option>
            ))}
          </select>

          <button
            type="button"
            disabled={inferring || !activeFile}
            onClick={() => void handleInfer('json')}
            className="btn-press inline-flex items-center gap-1.5 px-3 py-1.5 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90 disabled:opacity-40"
          >
            <Wand2 className="w-3.5 h-3.5" />
            <span>Infer JSON Schema</span>
          </button>

          <button
            type="button"
            disabled={inferring || !activeFile}
            onClick={() => void handleInfer('ddl')}
            className="btn-press inline-flex items-center gap-1.5 px-3 py-1.5 rounded-sm border border-outline-variant bg-surface-container text-xs font-medium text-on-surface hover:bg-surface-container-high disabled:opacity-40"
          >
            <Wand2 className="w-3.5 h-3.5 text-secondary" />
            <span>Infer SQL DDL</span>
          </button>
        </div>
      </div>

      {inferError && (
        <div className="p-3.5 rounded-sm border border-error/40 bg-error-container text-xs font-mono text-on-error-container">
          {inferError}
        </div>
      )}

      {inferring ? (
        <div className="rounded-md border border-outline-variant bg-surface-container-low overflow-hidden">
          <div className="px-4 py-2.5 border-b border-outline-variant flex items-center justify-between gap-2">
            <div className="h-3.5 w-44 rounded-xs animate-shimmer" />
            <div className="flex items-center gap-1.5">
              <div className="h-6 w-16 rounded-sm animate-shimmer" />
              <div className="h-6 w-24 rounded-sm animate-shimmer" />
            </div>
          </div>
          <div className="p-5 space-y-2.5">
            <div className="h-3.5 w-1/3 rounded-xs animate-shimmer" />
            <div className="h-3.5 w-4/5 rounded-xs animate-shimmer" />
            <div className="h-3.5 w-2/3 rounded-xs animate-shimmer" />
            <div className="h-3.5 w-3/4 rounded-xs animate-shimmer" />
            <div className="h-3.5 w-1/2 rounded-xs animate-shimmer" />
          </div>
        </div>
      ) : inferredText ? (
        <div className="animate-content-fade rounded-md border border-outline-variant bg-surface-container-low overflow-hidden">
          <div className="px-4 py-2.5 border-b border-outline-variant flex flex-wrap items-center justify-between gap-2">
            <span className="font-mono text-xs text-secondary uppercase font-semibold">
              Inferred {inferredLang === 'json' ? 'JSON Schema' : 'SQL DDL'} ·{' '}
              {activeFile?.path}
            </span>

            <div className="flex flex-wrap items-center gap-1.5">
              <button
                type="button"
                onClick={async () => {
                  const ok = await copy(inferredText);
                  if (ok) onNotify('Copied inferred schema');
                }}
                className="btn-press inline-flex items-center gap-1 px-2.5 py-1 rounded-sm border border-outline-variant bg-surface-container text-xs text-on-surface hover:text-primary"
              >
                {copiedInfer ? (
                  <Check className="animate-check-pop w-3.5 h-3.5 text-success" />
                ) : (
                  <Copy className="w-3.5 h-3.5" />
                )}
                <span>{copiedInfer ? 'Copied' : 'Copy'}</span>
              </button>

              <button
                type="button"
                onClick={() =>
                  downloadTextFile(
                    inferredText,
                    suggestedSchemaPath.split('/').pop() ?? 'schema.json',
                  )
                }
                className="btn-press inline-flex items-center gap-1 px-2.5 py-1 rounded-sm border border-outline-variant bg-surface-container text-xs text-on-surface hover:bg-surface-container-high"
              >
                <Download className="w-3.5 h-3.5" />
                <span>Download</span>
              </button>

              <button
                type="button"
                disabled={readOnly}
                onClick={() => setSaveSchemaOpen(true)}
                className="btn-press inline-flex items-center gap-1 px-3 py-1 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90 disabled:opacity-40"
              >
                <Save className="w-3.5 h-3.5" />
                <span>Save to Workspace</span>
              </button>

              <button
                type="button"
                onClick={() => onUseInValidate(inferredLang, inferredText)}
                className="btn-press inline-flex items-center gap-1 px-2.5 py-1 rounded-sm bg-secondary-container border border-secondary/35 text-on-secondary-container text-xs font-medium"
              >
                <ShieldCheck className="w-3.5 h-3.5" />
                <span>Use in Validate</span>
              </button>
            </div>
          </div>

          <div className="h-[54vh] max-h-[560px]">
            <CodeViewer
              content={inferredText}
              format={inferredLang === 'json' ? 'json' : 'plain'}
            />
          </div>
        </div>
      ) : (
        <div className="rounded-md border border-dashed border-outline-variant bg-surface-container-low/40 p-10 text-center text-xs text-on-surface-variant">
          Pick any workspace file and click{' '}
          <strong className="text-on-surface">Infer JSON Schema</strong> or{' '}
          <strong className="text-on-surface">Infer SQL DDL</strong> to generate a ready-to-save schema.
        </div>
      )}

      {saveSchemaPresence.mounted && lastSaveSchemaRef.current && (
        <SaveToWorkspaceModal
          open={saveSchemaOpen}
          title="Save Inferred Schema"
          suggestedPath={lastSaveSchemaRef.current.suggestedPath}
          content={lastSaveSchemaRef.current.content}
          isBase64={false}
          byteLen={lastSaveSchemaRef.current.byteLen}
          readOnly={readOnly}
          onClose={() => setSaveSchemaOpen(false)}
          onSaved={onFileSaved}
        />
      )}
    </div>
  );
}
