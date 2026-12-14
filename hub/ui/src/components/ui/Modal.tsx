import { useEffect, useId, useRef, type ReactNode } from 'react';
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

    const previouslyFocused =
      document.activeElement instanceof HTMLElement
        ? document.activeElement
        : null;

    if (modalStack.length === 0) {
      originalBodyOverflow = document.body.style.overflow;
    }
    modalStack.push(modalId);
    document.body.style.overflow = 'hidden';

    // Focus the panel if nothing inside it was autofocused
    const focusTimer = window.requestAnimationFrame(() => {
      const panel = panelRef.current;
      if (panel && !panel.contains(document.activeElement)) {
        const firstFocusable =
          panel.querySelector<HTMLElement>(FOCUSABLE_SELECTOR);
        (firstFocusable ?? panel).focus();
      }
    });

    const onKeyDown = (e: KeyboardEvent) => {
      if (modalStack[modalStack.length - 1] !== modalId) return;

      if (e.key === 'Escape' && closeOnEscape) {
        e.preventDefault();
        e.stopPropagation();
        e.stopImmediatePropagation();
        onCloseRef.current();
        return;
      }

      if (e.key === 'Tab') {
        const panel = panelRef.current;
        if (!panel) return;
        const focusables = Array.from(
          panel.querySelectorAll<HTMLElement>(FOCUSABLE_SELECTOR),
        ).filter((el) => el.offsetParent !== null);
        if (focusables.length === 0) {
          e.preventDefault();
          return;
        }
        const first = focusables[0];
        const last = focusables[focusables.length - 1];
        if (e.shiftKey) {
          if (
            document.activeElement === first ||
            !panel.contains(document.activeElement)
          ) {
            e.preventDefault();
            last.focus();
          }
        } else if (
          document.activeElement === last ||
          !panel.contains(document.activeElement)
        ) {
          e.preventDefault();
          first.focus();
        }
      }
    };
    window.addEventListener('keydown', onKeyDown, true);

    return () => {
      window.cancelAnimationFrame(focusTimer);
      window.removeEventListener('keydown', onKeyDown, true);
      const idx = modalStack.lastIndexOf(modalId);
      if (idx >= 0) modalStack.splice(idx, 1);
      if (modalStack.length === 0) {
        document.body.style.overflow = originalBodyOverflow ?? '';
        originalBodyOverflow = null;
      }
      if (previouslyFocused && previouslyFocused.isConnected) {
        previouslyFocused.focus();
      }
    };
  }, [open, modalId, closeOnEscape]);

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
