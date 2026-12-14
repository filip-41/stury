import { useEffect, useMemo, useRef, useState } from 'react';
import {
  AlertCircle,
  CheckCircle2,
  ExternalLink,
  ShieldCheck,
} from 'lucide-react';
import type { FileEntry, SchemaCheckResponse } from '../../types';
import { checkSchema } from '../../api';
import { formatBadgeClass, formatLabel } from '../../formats';

export interface SchemaValidationStatus {
  state: 'idle' | 'valid' | 'invalid';
  errorCount?: number;
}

interface ValidateTabProps {
  files: FileEntry[];
  schemaFiles: FileEntry[];
  activeFile: FileEntry | null;
  activeSheet: string | undefined;
  activeTable: string | undefined;
  selectedSchemaPath: string;
  onSelectSchemaPath: (path: string) => void;
  schemaLang: 'json' | 'ddl' | 'xsd' | 'dtd';
  onSchemaLangChange: (lang: 'json' | 'ddl' | 'xsd' | 'dtd') => void;
  schemaText: string;
  onSchemaTextChange: (text: string) => void;
  onOpenFileInEditor: (path: string) => void;
  onStatusChange: (status: SchemaValidationStatus) => void;
}

export function ValidateTab({
  files,
  schemaFiles,
  activeFile,
  activeSheet,
  activeTable,
  selectedSchemaPath,
  onSelectSchemaPath,
  schemaLang,
  onSchemaLangChange,
  schemaText,
  onSchemaTextChange,
  onOpenFileInEditor,
  onStatusChange,
}: ValidateTabProps) {
  // null = follow activeFile; string[] = explicit user selection (allows unchecking activeFile!)
  const [customTargets, setCustomTargets] = useState<string[] | null>(null);
  const [batchResults, setBatchResults] = useState<
    Array<{ path: string; result?: SchemaCheckResponse; error?: string }>
  >([]);
  const [validating, setValidating] = useState(false);

  const validateAbortRef = useRef<AbortController | null>(null);
  const validateSeqRef = useRef(0);

  const usingFileSchema = selectedSchemaPath !== '';
  const activePath = activeFile?.path ?? null;

  // Prune deleted files from customTargets whenever files list updates
  useEffect(() => {
    setCustomTargets((prev) => {
      if (prev === null) return null;
      const pathSet = new Set(files.map((f) => f.path));
      const filtered = prev.filter((p) => pathSet.has(p));
      return filtered.length === prev.length ? prev : filtered;
    });
  }, [files]);

  // Cancel any in-flight batch validation and clear stale results when file, sheet, table, or schema changes
  useEffect(() => {
    validateAbortRef.current?.abort();
    validateAbortRef.current = null;
    validateSeqRef.current += 1;
    setValidating(false);
    setBatchResults([]);
    onStatusChange({ state: 'idle' });
  }, [activePath, activeSheet, activeTable, selectedSchemaPath, onStatusChange]);

  // Cleanup on unmount
  useEffect(() => {
    return () => {
      validateAbortRef.current?.abort();
    };
  }, []);

  const effectiveTargetPaths = useMemo(() => {
    if (customTargets !== null) return customTargets;
    return activePath ? [activePath] : [];
  }, [customTargets, activePath]);

  const toggleTargetFile = (path: string) => {
    setCustomTargets((prev) => {
      if (prev === null) {
        const base = activePath ? [activePath] : [];
        if (base.includes(path)) {
          return base.filter((p) => p !== path);
        }
        return [...base, path];
      }
      if (prev.includes(path)) {
        return prev.filter((p) => p !== path);
      }
      return [...prev, path];
    });
  };

  const handleValidate = async () => {
    if (effectiveTargetPaths.length === 0) return;
    validateAbortRef.current?.abort();
    const ctrl = new AbortController();
    validateAbortRef.current = ctrl;
    const seq = ++validateSeqRef.current;

    setValidating(true);
    setBatchResults([]);
    const nextResults: Array<{
      path: string;
      result?: SchemaCheckResponse;
      error?: string;
    }> = [];
    let totalErrors = 0;
    let anyFailed = false;

    for (const targetPath of effectiveTargetPaths) {
      if (ctrl.signal.aborted || seq !== validateSeqRef.current) return;
      const isPrimary = targetPath === activePath;
      try {
        const res = await checkSchema(
          {
            path: targetPath,
            sheet: isPrimary && !activeTable ? activeSheet : undefined,
            table: isPrimary ? activeTable : undefined,
            schema_path: usingFileSchema ? selectedSchemaPath : undefined,
            schema_text: usingFileSchema ? undefined : schemaText,
            schema_lang: usingFileSchema ? undefined : schemaLang,
          },
          ctrl.signal,
        );
        if (ctrl.signal.aborted || seq !== validateSeqRef.current) return;
        nextResults.push({ path: targetPath, result: res });
        if (!res.valid) {
          anyFailed = true;
          totalErrors += res.error_count;
        }
      } catch (e) {
        if (ctrl.signal.aborted || seq !== validateSeqRef.current) return;
        anyFailed = true;
        totalErrors += 1;
        nextResults.push({
          path: targetPath,
          error: e instanceof Error ? e.message : String(e),
        });
      }
    }

    if (ctrl.signal.aborted || seq !== validateSeqRef.current) return;
    setBatchResults(nextResults);
    onStatusChange({
      state: anyFailed ? 'invalid' : 'valid',
      errorCount: totalErrors,
    });
    setValidating(false);
  };

  return (
    <div className="animate-view-in space-y-5">
      <div className="flex flex-wrap items-start justify-between gap-3 pb-3 border-b border-outline-variant">
        <div>
          <h1 className="font-headline text-headline-md font-semibold text-on-surface">
            Validate Files Against Schema
          </h1>
          <p className="text-xs text-on-surface-variant mt-0.5">
            Select a workspace schema or paste an inline schema, then validate one or multiple workspace files.
          </p>
        </div>

        <button
          type="button"
          disabled={
            validating ||
            effectiveTargetPaths.length === 0 ||
            (!usingFileSchema && !schemaText.trim())
          }
          onClick={() => void handleValidate()}
          className="btn-press inline-flex items-center gap-1.5 px-4 py-1.5 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90 disabled:opacity-40"
        >
          <ShieldCheck className="w-3.5 h-3.5" />
          <span>
            {validating
              ? 'Validating...'
              : effectiveTargetPaths.length > 1
                ? `Validate ${effectiveTargetPaths.length} Files`
                : 'Validate'}
          </span>
        </button>
      </div>

      {/* Schema Selector & Target Multi-Select Row */}
      <div className="grid grid-cols-1 lg:grid-cols-12 gap-4">
        <div className="lg:col-span-7 rounded-md border border-outline-variant bg-surface-container-low p-4 space-y-3">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <span className="text-xs font-semibold text-on-surface">
              Schema Definition
            </span>
            <div className="flex flex-wrap items-center gap-2">
              <select
                aria-label="Workspace schema file"
                value={selectedSchemaPath}
                onChange={(e) => onSelectSchemaPath(e.target.value)}
                className="px-2 py-1 rounded-sm bg-surface border border-outline-variant font-mono text-xs text-on-surface focus:outline-none focus:border-primary max-w-[200px]"
              >
                <option value="">Paste inline schema</option>
                {schemaFiles.map((sf) => (
                  <option key={sf.path} value={sf.path}>
                    {sf.path}
                  </option>
                ))}
              </select>
              {!usingFileSchema && (
                <select
                  aria-label="Inline schema language"
                  value={schemaLang}
                  onChange={(e) =>
                    onSchemaLangChange(
                      e.target.value as 'json' | 'ddl' | 'xsd' | 'dtd',
                    )
                  }
                  className="px-2 py-1 rounded-sm bg-surface border border-outline-variant text-xs text-on-surface focus:outline-none focus:border-primary"
                >
                  <option value="json">JSON Schema</option>
                  <option value="ddl">SQL DDL</option>
                  <option value="xsd">XML XSD</option>
                  <option value="dtd">XML DTD</option>
                </select>
              )}
            </div>
          </div>

          {usingFileSchema ? (
            <div className="rounded-sm bg-surface border border-secondary/35 p-3.5 flex items-center justify-between gap-3">
              <div className="min-w-0">
                <div className="text-[11px] text-on-surface-variant">
                  Using workspace schema file
                </div>
                <div className="font-mono text-xs text-secondary truncate mt-0.5">
                  {selectedSchemaPath}
                </div>
              </div>
              <button
                type="button"
                onClick={() => onOpenFileInEditor(selectedSchemaPath)}
                className="shrink-0 inline-flex items-center gap-1 px-2.5 py-1 rounded-xs bg-surface-container border border-outline-variant text-xs text-on-surface hover:text-primary"
              >
                <span>Edit</span>
                <ExternalLink className="w-3 h-3" />
              </button>
            </div>
          ) : (
            <textarea
              rows={8}
              value={schemaText}
              onChange={(e) => onSchemaTextChange(e.target.value)}
              placeholder='Paste JSON Schema (e.g. {"type":"array","items":{...}}), SQL DDL, XSD, or pick a schema file above...'
              className="w-full rounded-sm border border-outline-variant bg-surface p-3 font-mono text-xs text-on-surface placeholder:text-on-surface-variant/60 focus:outline-none focus:border-primary resize-y"
            />
          )}
        </div>

        {/* Target File(s) Picker Card */}
        <div className="lg:col-span-5 rounded-md border border-outline-variant bg-surface-container-low p-4 flex flex-col gap-2.5">
          <div className="flex items-center justify-between gap-2">
            <span className="text-xs font-semibold text-on-surface">
              Target File(s)
            </span>
            {customTargets !== null && (
              <button
                type="button"
                onClick={() => setCustomTargets(null)}
                className="text-[11px] text-primary hover:underline"
              >
                Reset to active
              </button>
            )}
          </div>

          <div className="flex-1 max-h-56 overflow-y-auto divide-y divide-outline-variant/50 rounded-sm border border-outline-variant bg-surface">
            {files.length === 0 ? (
              <div className="p-4 text-center text-xs text-on-surface-variant">
                No workspace files indexed
              </div>
            ) : (
              files.map((f) => {
                const checked = effectiveTargetPaths.includes(f.path);
                return (
                  <label
                    key={f.path}
                    className={`px-2.5 py-1.5 flex items-center justify-between gap-2 cursor-pointer text-xs transition-colors ${
                      checked
                        ? 'bg-surface-container/70 text-on-surface'
                        : 'text-on-surface-variant hover:bg-surface-container-low/70'
                    }`}
                  >
                    <span className="flex items-center gap-2 min-w-0">
                      <input
                        type="checkbox"
                        checked={checked}
                        onChange={() => toggleTargetFile(f.path)}
                        className="accent-primary rounded-xs shrink-0"
                      />
                      <span className="font-mono text-[11.5px] truncate">
                        {f.path}
                      </span>
                    </span>
                    <span
                      className={`text-[9.5px] font-mono px-1.5 py-[1px] rounded-xs border uppercase shrink-0 ${formatBadgeClass(
                        f.format,
                      )}`}
                    >
                      {formatLabel(f.format)}
                    </span>
                  </label>
                );
              })
            )}
          </div>
          <div className="text-[11px] text-on-surface-variant">
            {effectiveTargetPaths.length}{' '}
            {effectiveTargetPaths.length === 1 ? 'file' : 'files'} selected for
            validation
          </div>
        </div>
      </div>

      {/* In-flight Diagnostic Skeleton */}
      {validating && (
        <div className="rounded-md border border-outline-variant bg-surface-container-low p-4 space-y-3">
          <div className="flex items-center justify-between gap-2">
            <div className="flex items-center gap-2">
              <div className="w-4 h-4 rounded-full animate-shimmer" />
              <div className="h-3.5 w-40 rounded-xs animate-shimmer" />
              <div className="h-4 w-20 rounded-full animate-shimmer" />
            </div>
            <div className="h-6 w-24 rounded-sm animate-shimmer" />
          </div>
          <div className="space-y-2 pt-2 border-t border-outline-variant/60">
            <div className="h-3.5 w-3/4 rounded-xs animate-shimmer" />
            <div className="h-3.5 w-1/2 rounded-xs animate-shimmer" />
          </div>
        </div>
      )}

      {/* Structured Diagnostic Result Cards */}
      {!validating && batchResults.length > 0 && (
        <div className="space-y-3">
          {batchResults.map((entry) => {
            const isValid = entry.result?.valid === true;
            return (
              <div
                key={entry.path}
                className={`rounded-md border overflow-hidden ${
                  isValid
                    ? 'border-success/40 bg-success-container/30'
                    : 'border-error/40 bg-error-container/30'
                }`}
              >
                <div className="px-4 py-3 flex flex-wrap items-center justify-between gap-2">
                  <div className="flex items-center gap-2 min-w-0">
                    {isValid ? (
                      <CheckCircle2 className="w-4 h-4 text-success shrink-0" />
                    ) : (
                      <AlertCircle className="w-4 h-4 text-error shrink-0" />
                    )}
                    <span className="font-mono text-xs font-semibold text-on-surface truncate">
                      {entry.path}
                    </span>
                    <span
                      className={`font-mono text-[11px] px-2 py-0.5 rounded-full border ${
                        isValid
                          ? 'bg-success-container text-on-success-container border-success/35'
                          : 'bg-error-container text-on-error-container border-error/35'
                      }`}
                    >
                      {isValid
                        ? 'Valid · 0 errors'
                        : entry.error
                          ? 'Validation Error'
                          : `${entry.result?.error_count ?? 0} ${
                              entry.result?.error_count === 1
                                ? 'error'
                                : 'errors'
                            }`}
                    </span>
                  </div>

                  <button
                    type="button"
                    onClick={() => onOpenFileInEditor(entry.path)}
                    className="btn-press inline-flex items-center gap-1 px-2.5 py-1 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-primary hover:bg-surface-container-high"
                  >
                    <span>Open in Editor</span>
                    <ExternalLink className="w-3 h-3" />
                  </button>
                </div>

                {entry.error && (
                  <div className="px-4 py-3 border-t border-error/30 bg-surface font-mono text-xs text-error">
                    {entry.error}
                  </div>
                )}

                {entry.result &&
                  !entry.result.valid &&
                  entry.result.errors.length > 0 && (
                    <div className="divide-y divide-outline-variant/60 border-t border-error/30 bg-surface">
                      {entry.result.errors.map((err, i) => (
                        <div
                          key={i}
                          className="px-4 py-2.5 flex flex-wrap items-baseline justify-between gap-2 text-xs hover:bg-surface-container-low/50"
                        >
                          <div className="space-y-1 min-w-0 flex-1">
                            <div className="flex flex-wrap items-center gap-2">
                              <code className="font-mono font-semibold text-on-surface bg-surface-container px-1.5 py-0.5 rounded-xs">
                                {err.path || '/'}
                              </code>
                              {err.keyword && (
                                <span className="px-1.5 py-0.5 rounded-xs bg-error-container text-on-error-container font-mono text-[10px] border border-error/35">
                                  {err.keyword}
                                </span>
                              )}
                            </div>
                            <div className="text-on-surface-variant">
                              {err.message}
                            </div>
                          </div>
                          {err.line > 0 && (
                            <span className="font-mono text-[11px] text-on-surface-variant tabular-nums shrink-0">
                              line {err.line}, col {err.col}
                            </span>
                          )}
                        </div>
                      ))}
                    </div>
                  )}
              </div>
            );
          })}
        </div>
      )}
    </div>
  );
}
