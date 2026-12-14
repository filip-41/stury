import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from 'react';
import type { ToastItem } from '../types';

export interface ToastActionsValue {
  pushToast: (
    title: string,
    detail?: string,
    kind?: ToastItem['kind'],
    action?: ToastItem['action'],
  ) => void;
  dismissToast: (id: string) => void;
  pauseToast: (id: string) => void;
  resumeToast: (id: string) => void;
}

interface ToastStateValue {
  toasts: ToastItem[];
}

interface TimerRecord {
  timerId: number | null;
  startedAt: number;
  remainingMs: number;
}

const ToastStateContext = createContext<ToastStateValue | null>(null);
const ToastActionsContext = createContext<ToastActionsValue | null>(null);

const TOAST_EXIT_MS = 160;

export function ToastProvider({ children }: { children: ReactNode }) {
  const [toasts, setToasts] = useState<ToastItem[]>([]);
  const timersRef = useRef<Map<string, TimerRecord>>(new Map());
  const exitTimersRef = useRef<Map<string, number>>(new Map());

  const clearTimer = useCallback((id: string) => {
    const rec = timersRef.current.get(id);
    if (rec && rec.timerId !== null) {
      window.clearTimeout(rec.timerId);
    }
    timersRef.current.delete(id);
    const exitT = exitTimersRef.current.get(id);
    if (exitT !== undefined) {
      window.clearTimeout(exitT);
      exitTimersRef.current.delete(id);
    }
  }, []);

  // Sweep timers for any toasts evicted or removed (keeps state updaters 100% pure)
  useEffect(() => {
    const activeIds = new Set(toasts.map((t) => t.id));
    for (const id of Array.from(timersRef.current.keys())) {
      if (!activeIds.has(id)) {
        clearTimer(id);
      }
    }
    for (const id of Array.from(exitTimersRef.current.keys())) {
      if (!activeIds.has(id)) {
        clearTimer(id);
      }
    }
  }, [toasts, clearTimer]);

  useEffect(() => {
    const map = timersRef.current;
    const exitMap = exitTimersRef.current;
    return () => {
      for (const rec of map.values()) {
        if (rec.timerId !== null) window.clearTimeout(rec.timerId);
      }
      map.clear();
      for (const t of exitMap.values()) window.clearTimeout(t);
      exitMap.clear();
    };
  }, []);

  const dismissToast = useCallback(
    (id: string) => {
      const rec = timersRef.current.get(id);
      if (rec && rec.timerId !== null) {
        window.clearTimeout(rec.timerId);
      }
      timersRef.current.delete(id);

      if (exitTimersRef.current.has(id)) return;

      const reduced =
        typeof window !== 'undefined' &&
        window.matchMedia?.('(prefers-reduced-motion: reduce)').matches;

      if (reduced) {
        setToasts((prev) => prev.filter((t) => t.id !== id));
        return;
      }

      setToasts((prev) =>
        prev.map((t) => (t.id === id ? { ...t, closing: true } : t)),
      );
      const exitTimer = window.setTimeout(() => {
        exitTimersRef.current.delete(id);
        setToasts((prev) => prev.filter((t) => t.id !== id));
      }, TOAST_EXIT_MS);
      exitTimersRef.current.set(id, exitTimer);
    },
    [],
  );

  const scheduleAutoDismiss = useCallback(
    (id: string, ms: number) => {
      const timerId = window.setTimeout(() => {
        timersRef.current.delete(id);
        dismissToast(id);
      }, ms);
      timersRef.current.set(id, {
        timerId,
        startedAt: Date.now(),
        remainingMs: ms,
      });
    },
    [dismissToast],
  );

  const pauseToast = useCallback((id: string) => {
    const rec = timersRef.current.get(id);
    if (!rec || rec.timerId === null) return;
    window.clearTimeout(rec.timerId);
    const elapsed = Date.now() - rec.startedAt;
    rec.timerId = null;
    rec.remainingMs = Math.max(0, rec.remainingMs - elapsed);
  }, []);

  const resumeToast = useCallback(
    (id: string) => {
      const rec = timersRef.current.get(id);
      if (!rec || rec.timerId !== null) return;
      if (rec.remainingMs <= 50) {
        timersRef.current.delete(id);
        dismissToast(id);
        return;
      }
      scheduleAutoDismiss(id, rec.remainingMs);
    },
    [dismissToast, scheduleAutoDismiss],
  );

  const pushToast = useCallback(
    (
      title: string,
      detail?: string,
      kind: ToastItem['kind'] = 'success',
      action?: ToastItem['action'],
    ) => {
      const id = `${Date.now()}-${Math.random().toString(36).slice(2, 7)}`;
      const durationMs = kind === 'error' ? 5000 : 3600;
      setToasts((prev) => {
        const next = [
          ...prev,
          { id, kind, title, detail, action, durationMs, closing: false },
        ];
        return next.length > 4 ? next.slice(-4) : next;
      });
      scheduleAutoDismiss(id, durationMs);
    },
    [scheduleAutoDismiss],
  );

  const stateValue = useMemo(() => ({ toasts }), [toasts]);
  const actionsValue = useMemo<ToastActionsValue>(
    () => ({ pushToast, dismissToast, pauseToast, resumeToast }),
    [pushToast, dismissToast, pauseToast, resumeToast],
  );

  return (
    <ToastActionsContext.Provider value={actionsValue}>
      <ToastStateContext.Provider value={stateValue}>
        {children}
      </ToastStateContext.Provider>
    </ToastActionsContext.Provider>
  );
}

export function useToastActions(): ToastActionsValue {
  const ctx = useContext(ToastActionsContext);
  if (!ctx) {
    throw new Error('useToastActions must be used within ToastProvider');
  }
  return ctx;
}

export function useToastState(): ToastStateValue {
  const ctx = useContext(ToastStateContext);
  if (!ctx) {
    throw new Error('useToastState must be used within ToastProvider');
  }
  return ctx;
}

export function useToast(): ToastStateValue & ToastActionsValue {
  const state = useToastState();
  const actions = useToastActions();
  return useMemo(() => ({ ...state, ...actions }), [state, actions]);
}
