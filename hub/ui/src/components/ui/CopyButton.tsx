import type { ReactNode } from 'react';
import { Check, Copy } from 'lucide-react';
import { useCopyFeedback } from '../../hooks/useCopyFeedback';

export interface CopyButtonProps {
  text: string;
  label?: string;
  copiedLabel?: string;
  icon?: ReactNode;
  iconClassName?: string;
  checkClassName?: string;
  className?: string;
  title?: string;
  ariaLabel?: string;
  disabled?: boolean;
  durationMs?: number;
  onCopied?: () => void;
  onFailed?: () => void;
}

export function CopyButton({
  text, label, copiedLabel = 'Copied', icon, iconClassName = 'w-3.5 h-3.5',
  checkClassName = 'text-primary', className = '', title, ariaLabel,
  disabled = false, durationMs = 1500, onCopied, onFailed,
}: CopyButtonProps) {
  const { copied, copy } = useCopyFeedback(durationMs);
  return (
    <button
      type="button"
      disabled={disabled}
      title={title}
      aria-label={ariaLabel ?? title}
      onClick={async () => {
        if (await copy(text)) onCopied?.();
        else onFailed?.();
      }}
      className={className}
    >
      {copied ? (
        <Check className={`animate-check-pop ${iconClassName} ${checkClassName}`} />
      ) : (
        (icon ?? <Copy className={iconClassName} />)
      )}
      {label !== undefined && <span>{copied ? copiedLabel : label}</span>}
    </button>
  );
}
