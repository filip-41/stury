import { useEffect, useMemo, useRef, useState } from 'react';
import { AlertTriangle, ArrowLeftRight, CheckCircle2, GitCompare, Info } from 'lucide-react';
import type { FileEntry } from '../../types';
import { fetchFileRaw } from '../../api';
import { computeJsonSchemaDiff, type SchemaDiffChange } from '../../lib/schemaDiff';

function useSchemaFileLoader(label: string, onError: (msg: string | null) => void) {
  const [path, setPath] = useState('');
  const [text, setText] = useState('');
  const abortRef = useRef<AbortController | null>(null);
  useEffect(() => () => abortRef.current?.abort(), []);

  const replace = (nextPath: string, nextText: string) => {
    abortRef.current?.abort();
    abortRef.current = null;
    setPath(nextPath);
    setText(nextText);
  };

  const selectFile = (nextPath: string) => {
    abortRef.current?.abort();
    abortRef.current = null;
    setPath(nextPath);
    if (!nextPath) return;
    const ctrl = new AbortController();
    abortRef.current = ctrl;
    onError(null);
    fetchFileRaw(nextPath, ctrl.signal)
      .then((res) => {
        if (ctrl.signal.aborted) return;
        if (res.is_binary || !res.content) {
          setText('');
          onError(`${label} schema "${nextPath}" is empty or binary and cannot be compared as JSON Schema.`);
        } else {
          setText(res.content);
        }
      })
      .catch((e) => {
        if (ctrl.signal.aborted) return;
        setText('');
        onError(`Failed to load ${label.toLowerCase()} schema "${nextPath}": ${e instanceof Error ? e.message : String(e)}`);
      });
  };

  return { path, text, selectFile, editText: (t: string) => replace('', t), replace };
}

function SchemaInputPane({
  title, ariaLabel, placeholder, schemaFiles, loader,
}: {
  title: string;
  ariaLabel: string;
  placeholder: string;
  schemaFiles: FileEntry[];
  loader: ReturnType<typeof useSchemaFileLoader>;
}) {
  return (
    <div className="rounded-md border border-outline-variant bg-surface-container-low p-3.5 space-y-2.5">
      <div className="flex items-center justify-between gap-2">
        <span className="text-xs font-semibold text-on-surface">{title}</span>
        <select
          aria-label={ariaLabel}
          value={loader.path}
          onChange={(e) => loader.selectFile(e.target.value)}
          className="px-2 py-1 rounded-sm bg-surface border border-outline-variant font-mono text-[11px] text-on-surface max-w-[180px]"
        >
          <option value="">Paste JSON...</option>
          {schemaFiles.map((sf) => (
            <option key={sf.path} value={sf.path}>{sf.path}</option>
          ))}
        </select>
      </div>
      <textarea
        rows={8}
        value={loader.text}
        onChange={(e) => loader.editText(e.target.value)}
        placeholder={placeholder}
        className="w-full rounded-sm border border-outline-variant bg-surface p-2.5 font-mono text-xs text-on-surface placeholder:text-on-surface-variant/60 focus:outline-none focus:border-primary resize-y"
      />
    </div>
  );
}

const SEVERITY_META = {
  breaking: {
    Icon: AlertTriangle, iconCls: 'text-error', label: 'Breaking',
    cardCls: 'border-error/40 bg-error-container/25',
    badgeCls: 'bg-error-container text-on-error-container border-error/40',
  },
  non_breaking: {
    Icon: CheckCircle2, iconCls: 'text-success', label: 'Non-Breaking',
    cardCls: 'border-success/35 bg-success-container/20',
    badgeCls: 'bg-success-container text-on-success-container border-success/40',
  },
  info: {
    Icon: Info, iconCls: 'text-secondary', label: 'Info',
    cardCls: 'border-outline-variant bg-surface-container-low',
    badgeCls: 'bg-secondary-container text-on-secondary-container border-secondary/40',
  },
} as const;

export function DiffTab({ schemaFiles }: { schemaFiles: FileEntry[] }) {
  const [diffChanges, setDiffChanges] = useState<SchemaDiffChange[] | null>(null);
  const [diffError, setDiffError] = useState<string | null>(null);
  const base = useSchemaFileLoader('Base', setDiffError);
  const cand = useSchemaFileLoader('Candidate', setDiffError);

  const handleRunDiff = () => {
    setDiffError(null);
    try {
      const baseObj = JSON.parse(base.text) as unknown;
      const candObj = JSON.parse(cand.text) as unknown;
      if (
        !baseObj || typeof baseObj !== 'object' || Array.isArray(baseObj) ||
        !candObj || typeof candObj !== 'object' || Array.isArray(candObj)
      ) {
        setDiffError('Both Base and Candidate schemas must be JSON Schema objects.');
        setDiffChanges(null);
        return;
      }
      setDiffChanges(computeJsonSchemaDiff(baseObj as Record<string, unknown>, candObj as Record<string, unknown>));
    } catch (e) {
      setDiffChanges(null);
      setDiffError(`Invalid JSON Schema: ${e instanceof Error ? e.message : String(e)}`);
    }
  };

  const breakingCount = useMemo(
    () => diffChanges?.filter((c) => c.severity === 'breaking').length ?? 0,
    [diffChanges],
  );
  const nonBreakingCount = useMemo(
    () => diffChanges?.filter((c) => c.severity === 'non_breaking').length ?? 0,
    [diffChanges],
  );

  return (
    <div className="animate-view-in space-y-5">
      <div className="flex flex-wrap items-start justify-between gap-3 pb-3 border-b border-outline-variant">
        <div>
          <h1 className="font-headline text-headline-md font-semibold text-on-surface">Schema Diff</h1>
          <p className="text-xs text-on-surface-variant mt-0.5">
            Compare a Base JSON Schema against a Candidate JSON Schema to detect breaking and non-breaking changes before rollout.
          </p>
        </div>

        <div className="flex items-center gap-2">
          <button
            type="button"
            onClick={() => {
              const prevBase = { path: base.path, text: base.text };
              base.replace(cand.path, cand.text);
              cand.replace(prevBase.path, prevBase.text);
              setDiffChanges(null);
              setDiffError(null);
            }}
            className="btn-press inline-flex items-center gap-1 px-2.5 py-1.5 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-on-surface-variant hover:text-on-surface"
          >
            <ArrowLeftRight className="w-3.5 h-3.5" />
            <span>Swap</span>
          </button>
          <button
            type="button"
            disabled={!base.text.trim() || !cand.text.trim()}
            onClick={handleRunDiff}
            className="btn-press inline-flex items-center gap-1.5 px-3.5 py-1.5 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90 disabled:opacity-40"
          >
            <GitCompare className="w-3.5 h-3.5" />
            <span>Compare Schemas</span>
          </button>
        </div>
      </div>

      <div className="grid grid-cols-1 md:grid-cols-2 gap-4">
        <SchemaInputPane
          title="Base Schema (Current)"
          ariaLabel="Pick base schema file"
          placeholder='{"type": "object", "required": ["id"], "properties": {"id": {"type": "integer"}}}'
          schemaFiles={schemaFiles}
          loader={base}
        />
        <SchemaInputPane
          title="Candidate Schema (Next)"
          ariaLabel="Pick candidate schema file"
          placeholder='{"type": "object", "required": ["id", "name"], "properties": {"id": {"type": "string"}, "name": {"type": "string"}}}'
          schemaFiles={schemaFiles}
          loader={cand}
        />
      </div>

      {diffError && (
        <div className="p-3.5 rounded-sm border border-error/40 bg-error-container text-xs font-mono text-on-error-container">
          {diffError}
        </div>
      )}

      {diffChanges !== null && (
        <div className="space-y-3">
          <div className="flex flex-wrap items-center gap-2 text-xs">
            <span className="font-semibold text-on-surface">Comparison Summary:</span>
            <span
              className={`font-mono px-2 py-0.5 rounded-full border ${
                breakingCount > 0
                  ? 'bg-error-container text-on-error-container border-error/40'
                  : 'bg-success-container text-on-success-container border-success/40'
              }`}
            >
              {breakingCount} breaking
            </span>
            <span className="font-mono px-2 py-0.5 rounded-full border bg-primary-container/70 text-on-primary-container border-primary/35">
              {nonBreakingCount} non-breaking
            </span>
            <span className="font-mono text-on-surface-variant">
              {diffChanges.length} total {diffChanges.length === 1 ? 'change' : 'changes'}
            </span>
          </div>

          {diffChanges.length === 0 ? (
            <div className="rounded-md border border-success/40 bg-success-container/30 p-5 flex items-center gap-2.5 text-xs text-on-success-container">
              <CheckCircle2 className="w-4 h-4 text-success shrink-0" />
              <span>No structural differences detected between the two schemas.</span>
            </div>
          ) : (
            <div className="space-y-2">
              {diffChanges.map((ch) => {
                const { Icon, iconCls, cardCls, badgeCls, label } = SEVERITY_META[ch.severity];
                return (
                  <div key={ch.id} className={`rounded-md border p-3.5 space-y-1.5 ${cardCls}`}>
                    <div className="flex flex-wrap items-center justify-between gap-2">
                      <div className="flex flex-wrap items-center gap-2">
                        <Icon className={`w-3.5 h-3.5 shrink-0 ${iconCls}`} />
                        <span className={`font-mono text-[10px] uppercase px-1.5 py-0.5 rounded-xs border font-semibold ${badgeCls}`}>
                          {label}
                        </span>
                        <span className="text-xs font-semibold text-on-surface">{ch.title}</span>
                      </div>
                      <code className="font-mono text-[11px] text-primary bg-surface px-1.5 py-0.5 rounded-xs border border-outline-variant">
                        {ch.pointer}
                      </code>
                    </div>
                    <p className="text-xs text-on-surface-variant pl-5">{ch.detail}</p>
                    {(ch.before !== undefined || ch.after !== undefined) && (
                      <div className="pl-5 pt-1 flex flex-wrap items-center gap-2 font-mono text-[11px]">
                        {ch.before !== undefined && (
                          <span className="px-1.5 py-0.5 rounded-xs bg-error-container/60 text-on-error-container">- {ch.before}</span>
                        )}
                        {ch.after !== undefined && (
                          <span className="px-1.5 py-0.5 rounded-xs bg-success-container/60 text-on-success-container">+ {ch.after}</span>
                        )}
                      </div>
                    )}
                  </div>
                );
              })}
            </div>
          )}
        </div>
      )}
    </div>
  );
}
