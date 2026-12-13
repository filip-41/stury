import type { ReactNode } from 'react';
import { Binary, Download, Save } from 'lucide-react';
import { formatBytes } from '../../api';

export interface BinaryOutputMetric {
  label: string;
  value: string;
  accent?: 'primary' | 'secondary' | 'default';
}

export interface BinaryOutputCardProps {
  title: string;
  format?: string;
  byteLen?: number;
  description?: ReactNode;
  metrics?: BinaryOutputMetric[];
  readOnly?: boolean;
  saveLabel?: string;
  onSave?: () => void;
  onDownload?: () => void;
  extraActions?: ReactNode;
  centered?: boolean;
}

export function BinaryOutputCard({
  title,
  format,
  byteLen,
  description,
  metrics,
  readOnly = false,
  saveLabel = 'Save As...',
  onSave,
  onDownload,
  extraActions,
  centered = false,
}: BinaryOutputCardProps) {
  const card = (
    <div className="w-full max-w-lg rounded-md border border-outline-variant bg-surface-container-low p-5 sm:p-6 space-y-4">
      <div className="flex items-start gap-3">
        <div className="w-9 h-9 rounded-md bg-secondary-container border border-secondary/35 flex items-center justify-center shrink-0">
          <Binary className="w-4 h-4 text-secondary" />
        </div>
        <div className="min-w-0">
          <h3 className="font-headline text-title-md font-semibold text-on-surface truncate">
            {title}
          </h3>
          <div className="text-xs text-on-surface-variant mt-0.5 leading-relaxed">
            {description ?? (
              <>
                Generated{' '}
                {byteLen !== undefined ? (
                  <span className="font-mono text-on-surface">
                    {formatBytes(byteLen)}
                  </span>
                ) : (
                  'binary output'
                )}
                {format ? (
                  <>
                    {' '}
                    of <span className="font-mono uppercase">{format}</span>
                  </>
                ) : null}
                . Save directly into your workspace or download locally.
              </>
            )}
          </div>
        </div>
      </div>

      {metrics && metrics.length > 0 && (
        <div className="grid grid-cols-2 sm:grid-cols-3 gap-2">
          {metrics.map((m) => (
            <div
              key={m.label}
              className="rounded-sm bg-surface border border-outline-variant px-3 py-2"
            >
              <div className="text-[10px] text-on-surface-variant">{m.label}</div>
              <div
                className={`font-mono text-sm font-semibold tabular-nums truncate ${
                  m.accent === 'primary'
                    ? 'text-primary'
                    : m.accent === 'secondary'
                      ? 'text-secondary'
                      : 'text-on-surface'
                }`}
              >
                {m.value}
              </div>
            </div>
          ))}
        </div>
      )}

      <div className="flex flex-wrap items-center gap-2 pt-1">
        {extraActions}
        {onSave && (
          <button
            type="button"
            disabled={readOnly}
            onClick={onSave}
            title={readOnly ? 'Read-only mount' : saveLabel}
            className="btn-press inline-flex items-center gap-1.5 px-3 py-1.5 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90 disabled:opacity-40"
          >
            <Save className="w-3.5 h-3.5" />
            <span>{saveLabel}</span>
          </button>
        )}
        {onDownload && (
          <button
            type="button"
            onClick={onDownload}
            className="btn-press inline-flex items-center gap-1.5 px-3 py-1.5 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-on-surface hover:bg-surface-container-high"
          >
            <Download className="w-3.5 h-3.5" />
            <span>Download</span>
          </button>
        )}
      </div>
    </div>
  );

  if (centered) {
    return (
      <div className="p-6 md:p-10 flex items-center justify-center min-h-full">
        {card}
      </div>
    );
  }
  return <div className="m-4 sm:m-5">{card}</div>;
}
