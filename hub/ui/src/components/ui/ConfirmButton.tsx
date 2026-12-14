import { useEffect, useRef, useState, type ReactNode } from 'react';

export interface ConfirmButtonProps {
  onConfirm: () => Promise<unknown> | void;
  disabled?: boolean;
  title?: string;
  ariaLabel?: string;
  confirmLabel?: string;
  className?: string;
  confirmClassName?: string;
  children: ReactNode;
}

/** Two-step inline confirmation button for destructive actions (3s auto-reset). */
export function ConfirmButton({
  onConfirm,
  disabled = false,
  title,
  ariaLabel,
  confirmLabel = 'Confirm?',
  className = '',
  confirmClassName = 'btn-press px-2 py-1 rounded-xs bg-error text-on-error text-[11px] font-semibold hover:opacity-90 disabled:opacity-40 whitespace-nowrap',
  children,
}: ConfirmButtonProps) {
  const [armed, setArmed] = useState(false);
  const [busy, setBusy] = useState(false);
  const timerRef = useRef<number | null>(null);
  const mountedRef = useRef(true);

  const clearTimer = () => {
    if (timerRef.current !== null) {
      window.clearTimeout(timerRef.current);
      timerRef.current = null;
    }
  };

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      clearTimer();
    };
  }, []);

  if (armed) {
    return (
      <button
        type="button"
        disabled={disabled || busy}
        aria-label={ariaLabel ? `Confirm ${ariaLabel}` : confirmLabel}
        onClick={(e) => {
          e.stopPropagation();
          if (busy || disabled) return;
          clearTimer();
          setBusy(true);
          void Promise.resolve()
            .then(() => onConfirm())
            .catch(() => {})
            .finally(() => {
              if (!mountedRef.current) return;
              setBusy(false);
              setArmed(false);
            });
        }}
        onBlur={() => {
          if (busy) return;
          clearTimer();
          setArmed(false);
        }}
        onKeyDown={(e) => {
          if (e.key === 'Escape') {
            e.stopPropagation();
            if (busy) return;
            clearTimer();
            setArmed(false);
          }
        }}
        className={confirmClassName}
      >
        {busy ? '...' : confirmLabel}
      </button>
    );
  }

  return (
    <button
      type="button"
      disabled={disabled || busy}
      title={title}
      aria-label={ariaLabel}
      onClick={(e) => {
        e.stopPropagation();
        setArmed(true);
        clearTimer();
        timerRef.current = window.setTimeout(() => {
          timerRef.current = null;
          if (mountedRef.current) setArmed(false);
        }, 3000);
      }}
      className={className}
    >
      {children}
    </button>
  );
}
