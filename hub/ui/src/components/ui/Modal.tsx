import { useEffect, useId, type ReactNode } from 'react';
import { createPortal } from 'react-dom';

// Track open modal stack so Escape only closes the topmost modal
const modalStack: string[] = [];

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

  useEffect(() => {
    if (!open) return;
    modalStack.push(modalId);
    const prevOverflow = document.body.style.overflow;
    document.body.style.overflow = 'hidden';

    const onKeyDown = (e: KeyboardEvent) => {
      if (!closeOnEscape) return;
      if (e.key === 'Escape' && modalStack[modalStack.length - 1] === modalId) {
        e.preventDefault();
        e.stopPropagation();
        onClose();
      }
    };
    window.addEventListener('keydown', onKeyDown);

    return () => {
      window.removeEventListener('keydown', onKeyDown);
      const idx = modalStack.lastIndexOf(modalId);
      if (idx >= 0) modalStack.splice(idx, 1);
      if (modalStack.length === 0) {
        document.body.style.overflow = prevOverflow;
      }
    };
  }, [open, modalId, closeOnEscape, onClose]);

  if (!open) return null;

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
        if (closeOnBackdrop) onClose();
      }}
      className={`fixed inset-0 z-50 bg-surface/80 backdrop-blur-[2px] flex justify-center p-2.5 sm:p-4 ${alignClass}`}
    >
      <div
        onClick={(e) => e.stopPropagation()}
        className={`animate-modal-in w-full ${maxWidthClassName} max-w-[calc(100vw-1rem)] max-h-[calc(100dvh-2rem)] bg-surface-container border border-outline rounded-md shadow-2xl overflow-hidden flex flex-col ${panelClassName}`}
      >
        {children}
      </div>
    </div>,
    document.body,
  );
}
