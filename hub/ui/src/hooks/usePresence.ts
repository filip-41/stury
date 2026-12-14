import { useEffect, useState } from 'react';

export interface PresenceState {
  /** Whether the element should be mounted in the DOM. */
  mounted: boolean;
  /** True while playing the exit transition before unmounting. */
  exiting: boolean;
}

/**
 * Lightweight mount/unmount presence hook for smooth enter + exit animations.
 * Respects prefers-reduced-motion by skipping exit delay.
 */
export function usePresence(open: boolean, exitMs = 160): PresenceState {
  const [mounted, setMounted] = useState(open);
  const [exiting, setExiting] = useState(false);

  useEffect(() => {
    if (open) {
      setMounted(true);
      setExiting(false);
      return;
    }
    if (!mounted) return;
    const reduced =
      typeof window !== 'undefined' &&
      window.matchMedia?.('(prefers-reduced-motion: reduce)').matches;
    if (reduced || exitMs <= 0) {
      setMounted(false);
      setExiting(false);
      return;
    }
    setExiting(true);
    const timer = window.setTimeout(() => {
      setMounted(false);
      setExiting(false);
    }, exitMs);
    return () => window.clearTimeout(timer);
  }, [open, mounted, exitMs]);

  return { mounted, exiting };
}
