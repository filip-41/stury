import { useCallback, useEffect, useLayoutEffect, useRef, useState, type RefObject } from 'react';
import { hasOpenModal } from '../components/ui/Modal';

export type PopoverPlacement = 'right-end' | 'right-start' | 'bottom-start' | 'bottom-end';

export interface AnchoredPopoverOptions {
  open: boolean;
  onClose: () => void;
  placement: PopoverPlacement;
  anchorRef?: RefObject<HTMLElement | null>;
  anchorEl?: HTMLElement | null;
  estWidth?: number;
  estHeight?: number;
  pad?: number;
  gap?: number;
  alignOffset?: number;
  ignoreOutside?: (target: Node) => boolean;
}

export function useAnchoredPopover({
  open,
  onClose,
  placement,
  anchorRef,
  anchorEl,
  estWidth = 260,
  estHeight = 240,
  pad = 10,
  gap = 8,
  alignOffset = 0,
  ignoreOutside,
}: AnchoredPopoverOptions) {
  const popoverRef = useRef<HTMLDivElement | null>(null);
  const [coords, setCoords] = useState<{ left: number; top: number } | null>(null);
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;
  const ignoreRef = useRef(ignoreOutside);
  ignoreRef.current = ignoreOutside;

  const compute = useCallback(() => {
    const el = anchorEl ?? anchorRef?.current;
    const rect = el?.isConnected ? el.getBoundingClientRect() : null;
    if (!rect || (rect.width === 0 && rect.height === 0)) {
      onCloseRef.current();
      return;
    }
    const vw = window.innerWidth;
    const vh = window.innerHeight;
    const pop = popoverRef.current;
    const popW = pop?.offsetWidth || Math.min(estWidth, vw - pad * 2);
    const popH = pop?.offsetHeight || Math.min(estHeight, vh - pad * 2);
    const clamp = (v: number, max: number) => Math.max(pad, Math.min(v, Math.max(pad, max)));
    const maxL = vw - popW - pad;
    const maxT = vh - popH - pad;

    const left =
      placement === 'bottom-start'
        ? clamp(rect.left, maxL)
        : placement === 'bottom-end'
          ? clamp(rect.right - popW, maxL)
          : clamp(rect.right + gap, maxL);
    const below = rect.bottom + gap;
    const top =
      placement === 'right-end'
        ? clamp(rect.bottom - popH + alignOffset, maxT)
        : placement === 'right-start'
          ? clamp(rect.top + alignOffset, maxT)
          : placement === 'bottom-end'
            ? clamp(below, maxT)
            : below + popH <= vh - pad
              ? below
              : clamp(rect.top - popH - gap, maxT);

    setCoords((prev) => (prev && prev.left === left && prev.top === top ? prev : { left, top }));
  }, [anchorEl, anchorRef, placement, estWidth, estHeight, pad, gap, alignOffset]);

  const hasCoords = coords !== null;
  useLayoutEffect(() => {
    if (!open) {
      setCoords(null);
      return;
    }
    compute();
    const pop = popoverRef.current;
    if (!pop || typeof ResizeObserver === 'undefined') return;
    const ro = new ResizeObserver(compute);
    ro.observe(pop);
    return () => ro.disconnect();
  }, [open, hasCoords, compute]);

  useEffect(() => {
    if (!open) return;
    const onPointerDown = (e: PointerEvent) => {
      const t = e.target as Node | null;
      const anchor = anchorEl ?? anchorRef?.current;
      if (!t || anchor?.contains(t) || popoverRef.current?.contains(t) || ignoreRef.current?.(t)) {
        return;
      }
      onCloseRef.current();
    };
    const onKeyDown = (e: KeyboardEvent) => {
      if (hasOpenModal() || e.key !== 'Escape') return;
      e.preventDefault();
      e.stopPropagation();
      e.stopImmediatePropagation();
      onCloseRef.current();
    };
    document.addEventListener('pointerdown', onPointerDown);
    window.addEventListener('keydown', onKeyDown, true);
    window.addEventListener('resize', compute);
    return () => {
      document.removeEventListener('pointerdown', onPointerDown);
      window.removeEventListener('keydown', onKeyDown, true);
      window.removeEventListener('resize', compute);
    };
  }, [open, anchorEl, anchorRef, compute]);

  return { popoverRef, coords };
}
