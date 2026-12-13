import { AlertCircle, AlertTriangle, CheckCircle2, Info, X } from 'lucide-react';
import type { ToastItem } from '../types';

interface ToastContainerProps {
  toasts: ToastItem[];
  onDismiss: (id: string) => void;
}

export function ToastContainer({ toasts, onDismiss }: ToastContainerProps) {
  if (toasts.length === 0) return null;

  return (
    <div
      aria-live="polite"
      className="fixed bottom-16 md:bottom-4 right-3 md:right-4 z-50 flex flex-col gap-2 w-[calc(100vw-1.5rem)] max-w-sm pointer-events-none"
    >
      {toasts.map((t) => {
        const icon =
          t.kind === 'success' ? (
            <CheckCircle2 className="w-4 h-4 text-success shrink-0 mt-0.5" />
          ) : t.kind === 'error' ? (
            <AlertCircle className="w-4 h-4 text-error shrink-0 mt-0.5" />
          ) : t.kind === 'warning' ? (
            <AlertTriangle className="w-4 h-4 text-warning shrink-0 mt-0.5" />
          ) : (
            <Info className="w-4 h-4 text-primary shrink-0 mt-0.5" />
          );

        const borderCls =
          t.kind === 'success'
            ? 'border-success/35'
            : t.kind === 'error'
              ? 'border-error/40'
              : t.kind === 'warning'
                ? 'border-warning/40'
                : 'border-primary/35';

        return (
          <div
            key={t.id}
            className={`animate-toast-in pointer-events-auto rounded-md border ${borderCls} bg-surface-container/95 backdrop-blur-md shadow-2xl px-3.5 py-2.5 flex items-start gap-2.5`}
          >
            {icon}
            <div className="flex-1 min-w-0">
              <div className="text-xs font-semibold text-on-surface leading-snug">
                {t.title}
              </div>
              {t.detail && (
                <div className="text-[11px] font-mono text-on-surface-variant truncate mt-0.5">
                  {t.detail}
                </div>
              )}
              {t.action && (
                <button
                  type="button"
                  onClick={() => {
                    t.action?.onClick();
                    onDismiss(t.id);
                  }}
                  className="mt-1.5 text-[11px] font-medium text-primary hover:underline"
                >
                  {t.action.label}
                </button>
              )}
            </div>
            <button
              type="button"
              aria-label="Dismiss notification"
              onClick={() => onDismiss(t.id)}
              className="p-0.5 rounded-xs text-on-surface-variant hover:text-on-surface transition-colors shrink-0"
            >
              <X className="w-3.5 h-3.5" />
            </button>
          </div>
        );
      })}
    </div>
  );
}
