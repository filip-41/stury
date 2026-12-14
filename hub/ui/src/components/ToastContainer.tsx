import { useEffect, useRef, useState, type CSSProperties } from 'react';
import { createPortal } from 'react-dom';
import { AlertCircle, AlertTriangle, CheckCircle2, Info, X } from 'lucide-react';
import type { ToastItem } from '../types';
import { useToastActions, useToastState } from '../state/ToastContext';

function ToastCard({
  toast,
  onDismiss,
  onPause,
  onResume,
}: {
  toast: ToastItem;
  onDismiss: (id: string) => void;
  onPause: (id: string) => void;
  onResume: (id: string) => void;
}) {
  const [hovered, setHovered] = useState(false);
  const [focused, setFocused] = useState(false);
  const paused = hovered || focused;
  const wasPausedRef = useRef(false);

  useEffect(() => {
    if (paused && !wasPausedRef.current) {
      wasPausedRef.current = true;
      onPause(toast.id);
    } else if (!paused && wasPausedRef.current) {
      wasPausedRef.current = false;
      onResume(toast.id);
    }
  }, [paused, toast.id, onPause, onResume]);

  const icon =
    toast.kind === 'success' ? (
      <CheckCircle2 className="w-4 h-4 text-success shrink-0 mt-0.5" />
    ) : toast.kind === 'error' ? (
      <AlertCircle className="w-4 h-4 text-error shrink-0 mt-0.5" />
    ) : toast.kind === 'warning' ? (
      <AlertTriangle className="w-4 h-4 text-warning shrink-0 mt-0.5" />
    ) : (
      <Info className="w-4 h-4 text-primary shrink-0 mt-0.5" />
    );

  const borderCls =
    toast.kind === 'success'
      ? 'border-success/35'
      : toast.kind === 'error'
        ? 'border-error/40'
        : toast.kind === 'warning'
          ? 'border-warning/40'
          : 'border-primary/35';

  const barCls =
    toast.kind === 'success'
      ? 'bg-success/80'
      : toast.kind === 'error'
        ? 'bg-error/85'
        : toast.kind === 'warning'
          ? 'bg-warning/85'
          : 'bg-primary/80';

  const durationMs = toast.durationMs ?? (toast.kind === 'error' ? 5000 : 3600);

  return (
    <div
      onMouseEnter={() => setHovered(true)}
      onMouseLeave={() => setHovered(false)}
      onFocus={() => setFocused(true)}
      onBlur={(e) => {
        if (!e.currentTarget.contains(e.relatedTarget as Node | null)) {
          setFocused(false);
        }
      }}
      className={`${
        toast.closing ? 'animate-toast-out pointer-events-none' : 'animate-toast-in pointer-events-auto'
      } relative overflow-hidden rounded-md border ${borderCls} bg-surface-container/95 backdrop-blur-md shadow-2xl px-3.5 py-2.5 flex items-start gap-2.5`}
    >
      {icon}
      <div className="flex-1 min-w-0">
        <div className="text-xs font-semibold text-on-surface leading-snug">
          {toast.title}
        </div>
        {toast.detail && (
          <div className="text-[11px] font-mono text-on-surface-variant truncate mt-0.5">
            {toast.detail}
          </div>
        )}
        {toast.action && (
          <button
            type="button"
            onClick={() => {
              toast.action?.onClick();
              onDismiss(toast.id);
            }}
            className="mt-1.5 text-[11px] font-medium text-primary hover:underline"
          >
            {toast.action.label}
          </button>
        )}
      </div>
      <button
        type="button"
        aria-label="Dismiss notification"
        onClick={() => onDismiss(toast.id)}
        className="p-0.5 rounded-xs text-on-surface-variant hover:text-on-surface transition-colors shrink-0"
      >
        <X className="w-3.5 h-3.5" />
      </button>

      {/* 2px GPU-composited auto-dismiss progress bar */}
      <span
        aria-hidden="true"
        style={
          {
            '--toast-duration': `${durationMs}ms`,
            animationPlayState: paused ? 'paused' : 'running',
          } as CSSProperties
        }
        className={`animate-toast-progress absolute bottom-0 left-0 right-0 h-[2px] ${barCls}`}
      />
    </div>
  );
}

export function ToastContainer() {
  const { toasts } = useToastState();
  const { dismissToast, pauseToast, resumeToast } = useToastActions();

  if (toasts.length === 0) return null;

  return createPortal(
    <div
      aria-live="polite"
      className="fixed bottom-[calc(0.75rem+env(safe-area-inset-bottom))] md:bottom-4 right-3 md:right-4 z-[70] flex flex-col gap-2 w-[calc(100vw-1.5rem)] max-w-sm pointer-events-none"
    >
      {toasts.map((t) => (
        <ToastCard
          key={t.id}
          toast={t}
          onDismiss={dismissToast}
          onPause={pauseToast}
          onResume={resumeToast}
        />
      ))}
    </div>,
    document.body,
  );
}
