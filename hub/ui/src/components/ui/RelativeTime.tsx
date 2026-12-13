import { useSyncExternalStore } from 'react';
import { formatRelativeTime } from '../../api';

// Single shared 5s ticker so N RelativeTime leaves share 1 timer without re-rendering parents
let nowMs = Date.now();
let intervalId: number | null = null;
const listeners = new Set<() => void>();

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  if (intervalId === null && typeof window !== 'undefined') {
    nowMs = Date.now();
    intervalId = window.setInterval(() => {
      nowMs = Date.now();
      for (const l of listeners) l();
    }, 5000);
  }
  return () => {
    listeners.delete(listener);
    if (listeners.size === 0 && intervalId !== null) {
      window.clearInterval(intervalId);
      intervalId = null;
    }
  };
}

function getSnapshot(): number {
  return nowMs;
}

export function RelativeTime({
  timestamp,
  className,
}: {
  timestamp: string | number | null | undefined;
  className?: string;
}) {
  const currentNow = useSyncExternalStore(subscribe, getSnapshot, getSnapshot);
  return (
    <span className={className}>
      {formatRelativeTime(timestamp, currentNow)}
    </span>
  );
}
