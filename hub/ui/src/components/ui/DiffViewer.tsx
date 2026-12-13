import { AlertTriangle, Check } from 'lucide-react';
import type { EditPreviewResponse } from '../../types';

export interface DiffViewerProps {
  preview: EditPreviewResponse | null;
  loading?: boolean;
  error?: string | null;
  conflict?: boolean;
  formulaProtected?: boolean;
  overwriteFormulas?: boolean;
  onToggleOverwriteFormulas?: (next: boolean) => void;
  showPreservationNotice?: boolean;
}

export function DiffViewer({
  preview,
  loading = false,
  error = null,
  conflict = false,
  formulaProtected = false,
  overwriteFormulas = false,
  onToggleOverwriteFormulas,
  showPreservationNotice = true,
}: DiffViewerProps) {
  return (
    <div className="space-y-4">
      {showPreservationNotice && (
        <div className="px-3 py-2 rounded-sm bg-surface-container-low border border-outline-variant text-[11.5px] text-on-surface-variant flex items-center justify-between gap-2 flex-wrap">
          <span>
            Surgical edit preserves comments, key order, styles, and protected spreadsheet formulas.
          </span>
          <span className="font-mono text-[10.5px] text-primary">
            ETag verified
          </span>
        </div>
      )}

      {loading && (
        <div className="space-y-2 py-4">
          <div className="h-4 rounded-xs animate-shimmer w-2/3" />
          <div className="h-4 rounded-xs animate-shimmer w-full" />
          <div className="h-4 rounded-xs animate-shimmer w-4/5" />
        </div>
      )}

      {error && (
        <div
          className={`p-3.5 rounded-sm border text-xs space-y-2 ${
            formulaProtected
              ? 'border-warning/40 bg-warning-container text-on-warning-container'
              : 'border-error/40 bg-error-container text-on-error-container'
          }`}
        >
          <div className="font-semibold flex items-center gap-1.5">
            {formulaProtected && (
              <AlertTriangle className="w-4 h-4 text-warning shrink-0" />
            )}
            <span>
              {conflict
                ? 'File Changed on Disk (409 Conflict)'
                : formulaProtected
                  ? 'Protected Formula Cell'
                  : 'Edit Error'}
            </span>
          </div>
          <div className="font-mono whitespace-pre-wrap">{error}</div>
          {formulaProtected && onToggleOverwriteFormulas && (
            <label className="flex items-center gap-2 pt-1 cursor-pointer select-none">
              <input
                type="checkbox"
                checked={overwriteFormulas}
                onChange={(e) => onToggleOverwriteFormulas(e.target.checked)}
                className="accent-primary rounded-xs"
              />
              <span className="font-medium">
                Allow overwriting formula cells (replaces formula with literal value)
              </span>
            </label>
          )}
        </div>
      )}

      {preview && preview.dropped_facts.length > 0 && (
        <div className="p-3 rounded-sm border border-warning/40 bg-warning-container text-xs text-on-warning-container flex items-center gap-2">
          <AlertTriangle className="w-4 h-4 text-warning shrink-0" />
          <span>
            Dropped facts:{' '}
            <strong className="font-mono">
              {preview.dropped_facts.join(', ')}
            </strong>
          </span>
        </div>
      )}

      {preview && preview.cell_diffs && preview.cell_diffs.length > 0 ? (
        <div className="rounded-sm border border-outline-variant overflow-x-auto bg-surface">
          <table className="w-full text-xs">
            <thead className="bg-surface-container-low border-b border-outline-variant text-on-surface-variant">
              <tr>
                <th className="px-3.5 py-2 text-left font-medium">Location</th>
                <th className="px-3.5 py-2 text-left font-medium">Before</th>
                <th className="px-3.5 py-2 text-left font-medium">After</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-outline-variant/60 font-mono">
              {preview.cell_diffs.map((cd, i) => (
                <tr key={i} className="hover:bg-surface-container-low/60">
                  <td className="px-3.5 py-2 text-on-surface whitespace-nowrap">
                    <span className="font-semibold">{cd.sheet}</span>
                    <span className="text-outline"> · </span>
                    <span>{cd.row !== null ? `Row ${cd.row}` : 'Root'}</span>
                    <span className="text-outline"> · </span>
                    <span className="text-primary">{cd.column}</span>
                  </td>
                  <td className="px-3.5 py-2 bg-error-container/70 text-on-error-container">
                    {JSON.stringify(cd.old)}
                  </td>
                  <td className="px-3.5 py-2 bg-success-container/70 text-on-success-container font-medium">
                    {JSON.stringify(cd.new)}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      ) : preview ? (
        <div className="rounded-sm border border-outline-variant overflow-hidden bg-surface">
          {preview.diff.trim() === '' ? (
            <div className="p-6 text-center text-xs text-on-surface-variant flex items-center justify-center gap-2">
              <Check className="w-4 h-4 text-success" />
              No byte changes produced.
            </div>
          ) : (
            <div className="font-mono text-[12px] leading-6 py-2 overflow-x-auto">
              {preview.diff.split('\n').map((line, idx) => {
                const cls =
                  line.startsWith('+') && !line.startsWith('+++')
                    ? 'bg-success-container/70 text-on-success-container'
                    : line.startsWith('-') && !line.startsWith('---')
                      ? 'bg-error-container/70 text-on-error-container'
                      : line.startsWith('@@')
                        ? 'bg-primary-container/70 text-on-primary-container'
                        : 'text-on-surface-variant';
                return (
                  <div key={idx} className={`px-4 whitespace-pre ${cls}`}>
                    {line}
                  </div>
                );
              })}
            </div>
          )}
        </div>
      ) : null}
    </div>
  );
}
