import { useEffect, useState } from 'react';

export interface PresenceState {
  /** Whether the element should be mounted in the DOM. */
  mounted: boolean;
  /** True while playing the exit transition before unmounting. */
  exiting: boolean;
}

export function prefersReducedMotion(): boolean {
  return (
    typeof window !== 'undefined' &&
    Boolean(window.matchMedia?.('(prefers-reduced-motion: reduce)').matches)
  );
}

/**
 * Lightweight mount/unmount presence hook for smooth enter + exit animations.
 * Derives `mounted` and `exiting` synchronously during render to prevent 1-frame
 * mount lag, exit backdrop click races, and rapid toggle flicker.
 */
export function usePresence(open: boolean, exitMs = 160): PresenceState {
  const [stayMounted, setStayMounted] = useState(open);

  const reduced = prefersReducedMotion();
  const canAnimateExit = !reduced && exitMs > 0;
  const mounted = open || (stayMounted && canAnimateExit);
  const exiting = !open && mounted;

  useEffect(() => {
    if (open) {
      setStayMounted(true);
      return;
    }
    if (!stayMounted) return;
    if (!canAnimateExit) {
      setStayMounted(false);
      return;
    }
    const timer = window.setTimeout(() => {
      setStayMounted(false);
    }, exitMs);
    return () => window.clearTimeout(timer);
  }, [open, stayMounted, canAnimateExit, exitMs]);

  return { mounted, exiting };
}
