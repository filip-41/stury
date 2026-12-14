import { useEffect, useId, useRef, type ReactNode, type RefObject } from 'react';
import { createPortal } from 'react-dom';
import { usePresence } from '../../hooks/usePresence';

// Track open modal stack so Escape only closes the topmost modal
const modalStack: string[] = [];
let originalBodyOverflow: string | null = null;

export function hasOpenModal(): boolean {
  return modalStack.length > 0;
}

const FOCUSABLE_SELECTOR =
  'a[href], button:not(:disabled), textarea:not(:disabled), input:not(:disabled), select:not(:disabled), [tabindex]:not([tabindex="-1"])';

export function useFocusTrap(
  active: boolean,
  containerRef: RefObject<HTMLElement | null>,
  opts: {
    onEscape?: () => void;
    shouldHandleKey?: () => boolean;
    capture?: boolean;
  } = {},
) {
  const optsRef = useRef(opts);
  optsRef.current = opts;
  const capture = opts.capture ?? false;

  useEffect(() => {
    if (!active) return;

    const prevFocused =
      document.activeElement instanceof HTMLElement
        ? document.activeElement
        : null;

    const rafId = window.requestAnimationFrame(() => {
      const container = containerRef.current;
      if (container && !container.contains(document.activeElement)) {
        const first = container.querySelector<HTMLElement>(FOCUSABLE_SELECTOR);
        (first ?? container).focus();
      }
    });

    const onKeyDown = (e: KeyboardEvent) => {
      const { onEscape, shouldHandleKey } = optsRef.current;
      if (shouldHandleKey && !shouldHandleKey()) return;

      if (e.key === 'Escape' && onEscape) {
        e.preventDefault();
        if (capture) {
          e.stopPropagation();
          e.stopImmediatePropagation();
        }
        onEscape();
        return;
      }

      if (e.key === 'Tab') {
        const container = containerRef.current;
        if (!container) return;
        const focusables = Array.from(
          container.querySelectorAll<HTMLElement>(FOCUSABLE_SELECTOR),
        ).filter((el) => el.offsetParent !== null);
        if (focusables.length === 0) {
          e.preventDefault();
          return;
        }
        const first = focusables[0];
        const last = focusables[focusables.length - 1];
        const outside = !container.contains(document.activeElement);
        if (e.shiftKey) {
          if (document.activeElement === first || outside) {
            e.preventDefault();
            last.focus();
          }
        } else if (document.activeElement === last || outside) {
          e.preventDefault();
          first.focus();
        }
      }
    };

    window.addEventListener('keydown', onKeyDown, capture);
    return () => {
      window.cancelAnimationFrame(rafId);
      window.removeEventListener('keydown', onKeyDown, capture);
      if (prevFocused && prevFocused.isConnected) prevFocused.focus();
    };
  }, [active, containerRef, capture]);
}

export interface ModalProps {
  open: boolean;
  onClose: () => void;
  ariaLabel?: string;
  ariaLabelledBy?: string;
  align?: 'center' | 'top';
  maxWidthClassName?: string;
  panelClassName?: string;
  closeOnEscape?: boolean;
  closeOnBackdrop?: boolean;
  children: ReactNode;
}

export function Modal({
  open,
  onClose,
  ariaLabel,
  ariaLabelledBy,
  align = 'center',
  maxWidthClassName = 'max-w-lg',
  panelClassName = '',
  closeOnEscape = true,
  closeOnBackdrop = true,
  children,
}: ModalProps) {
  const modalId = useId();
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;
  const panelRef = useRef<HTMLDivElement | null>(null);
  const { mounted, exiting } = usePresence(open, 160);

  useEffect(() => {
    if (!open) return;
    if (modalStack.length === 0) {
      originalBodyOverflow = document.body.style.overflow;
    }
    modalStack.push(modalId);
    document.body.style.overflow = 'hidden';

    return () => {
      const idx = modalStack.lastIndexOf(modalId);
      if (idx >= 0) modalStack.splice(idx, 1);
      if (modalStack.length === 0) {
        document.body.style.overflow = originalBodyOverflow ?? '';
        originalBodyOverflow = null;
      }
    };
  }, [open, modalId]);

  useFocusTrap(open, panelRef, {
    onEscape: closeOnEscape ? () => onCloseRef.current() : undefined,
    shouldHandleKey: () => modalStack[modalStack.length - 1] === modalId,
    capture: true,
  });

  if (!mounted) return null;

  const alignClass =
    align === 'top'
      ? 'items-start pt-[10vh] sm:pt-[14vh]'
      : 'items-center';

  return createPortal(
    <div
      role="dialog"
      aria-modal="true"
      aria-label={ariaLabel}
      aria-labelledby={ariaLabelledBy}
      onClick={() => {
        if (closeOnBackdrop && !exiting) onCloseRef.current();
      }}
      className={`${
        exiting ? 'animate-backdrop-out pointer-events-none' : 'animate-backdrop-in'
      } fixed inset-0 z-[60] bg-surface/80 backdrop-blur-[2px] flex justify-center p-2.5 sm:p-4 ${alignClass}`}
    >
      <div
        ref={panelRef}
        tabIndex={-1}
        onClick={(e) => e.stopPropagation()}
        className={`${
          exiting ? 'animate-modal-out' : 'animate-modal-in'
        } w-full ${maxWidthClassName} max-w-[calc(100vw-1rem)] max-h-[calc(100dvh-2rem)] bg-surface-container border border-outline rounded-md shadow-2xl overflow-hidden flex flex-col focus:outline-none ${panelClassName}`}
      >
        {children}
      </div>
    </div>,
    document.body,
  );
}
