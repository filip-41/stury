import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type KeyboardEvent,
  type ReactNode,
} from 'react';

export interface SegmentedOption<T extends string> {
  id: T;
  label: string;
  icon?: ReactNode;
  disabled?: boolean;
  title?: string;
}

interface SegmentedControlProps<T extends string> {
  options: ReadonlyArray<SegmentedOption<T>>;
  value: T | null;
  onChange: (value: T) => void;
  ariaLabel?: string;
  size?: 'xs' | 'sm';
  accent?: 'primary' | 'neutral';
  fullWidth?: boolean;
  className?: string;
}

/**
 * Compact Linear-style segmented control with a GPU-composited sliding pill indicator
 * and WAI-ARIA roving tabIndex keyboard navigation.
 */
export function SegmentedControl<T extends string>({
  options,
  value,
  onChange,
  ariaLabel,
  size = 'sm',
  accent = 'primary',
  fullWidth = false,
  className = '',
}: SegmentedControlProps<T>) {
  const containerRef = useRef<HTMLDivElement | null>(null);
  const btnRefs = useRef<Map<string, HTMLButtonElement>>(new Map());
  const valueRef = useRef(value);
  valueRef.current = value;
  const prevValueRef = useRef(value);
  const hasPaintedRef = useRef(false);

  const [pill, setPill] = useState<{
    x: number;
    w: number;
    ready: boolean;
    animate: boolean;
  }>({ x: 0, w: 0, ready: false, animate: false });

  const optionSignature = options.map((o) => `${o.id}:${o.label}`).join('\0');

  const measure = useCallback((shouldAnimate: boolean) => {
    const currentValue = valueRef.current;
    const activeBtn =
      currentValue !== null ? btnRefs.current.get(currentValue) : undefined;
    const container = containerRef.current;
    if (!activeBtn || !container) {
      setPill((prev) =>
        prev.w === 0
          ? prev
          : { x: 0, w: 0, ready: prev.ready, animate: false },
      );
      return;
    }
    const x = activeBtn.offsetLeft;
    const w = activeBtn.offsetWidth;
    setPill((prev) => {
      const nextAnimate = shouldAnimate && prev.ready && prev.w > 0;
      if (
        prev.x === x &&
        prev.w === w &&
        prev.ready &&
        prev.animate === nextAnimate
      ) {
        return prev;
      }
      return { x, w, ready: true, animate: nextAnimate };
    });
  }, []);

  // Enable smooth transitions only after initial paint completes
  useEffect(() => {
    const raf = window.requestAnimationFrame(() => {
      hasPaintedRef.current = true;
    });
    return () => window.cancelAnimationFrame(raf);
  }, []);

  // Snap on initial paint / option changes; animate only on user value switches after paint
  useLayoutEffect(() => {
    const valueChanged = prevValueRef.current !== value;
    prevValueRef.current = value;
    measure(hasPaintedRef.current && valueChanged);
  }, [value, optionSignature, measure]);

  // Snap (never animate) on container resizes and font loading completion
  useLayoutEffect(() => {
    const el = containerRef.current;
    if (!el) return;
    let ro: ResizeObserver | undefined;
    if (typeof ResizeObserver !== 'undefined') {
      ro = new ResizeObserver(() => measure(false));
      ro.observe(el);
    }
    let cancelled = false;
    if (typeof document !== 'undefined' && document.fonts?.ready) {
      void document.fonts.ready.then(() => {
        if (!cancelled) measure(false);
      });
    }
    return () => {
      cancelled = true;
      ro?.disconnect();
    };
  }, [measure]);

  const activeEnabledIdx = options.findIndex(
    (opt) => opt.id === value && !opt.disabled,
  );
  const firstEnabledIdx = options.findIndex((opt) => !opt.disabled);
  const focusableIdx =
    activeEnabledIdx >= 0 ? activeEnabledIdx : firstEnabledIdx;

  const handleKeyDown = (e: KeyboardEvent<HTMLButtonElement>, currentIdx: number) => {
    const len = options.length;
    if (len === 0) return;

    const findNextEnabled = (startIdx: number, step: 1 | -1): number => {
      for (let i = 1; i <= len; i += 1) {
        const candidate = (startIdx + i * step + len) % len;
        if (!options[candidate].disabled) return candidate;
      }
      return -1;
    };

    let targetIdx = -1;
    if (e.key === 'ArrowRight') {
      targetIdx = findNextEnabled(currentIdx, 1);
    } else if (e.key === 'ArrowLeft') {
      targetIdx = findNextEnabled(currentIdx, -1);
    } else if (e.key === 'Home') {
      targetIdx = options.findIndex((opt) => !opt.disabled);
    } else if (e.key === 'End') {
      for (let i = len - 1; i >= 0; i -= 1) {
        if (!options[i].disabled) {
          targetIdx = i;
          break;
        }
      }
    } else {
      return;
    }

    if (targetIdx < 0) return;
    e.preventDefault();
    const targetOpt = options[targetIdx];
    if (targetOpt.id !== value) {
      onChange(targetOpt.id);
    }
    btnRefs.current.get(targetOpt.id)?.focus();
  };

  const padCls =
    size === 'xs' ? 'px-2 py-0.5 text-[11px]' : 'px-2.5 py-1 text-xs';
  const activeTextCls =
    accent === 'primary'
      ? 'text-primary font-semibold'
      : 'text-on-surface font-medium';

  return (
    <div
      ref={containerRef}
      role="tablist"
      aria-label={ariaLabel}
      className={`relative ${
        fullWidth ? 'flex w-full' : 'inline-flex'
      } items-center rounded-sm border border-outline-variant bg-surface p-0.5 overflow-x-auto no-scrollbar max-w-full ${className}`}
    >
      {pill.w > 0 && (
        <span
          aria-hidden="true"
          style={{
            width: pill.w,
            transform: `translate3d(${pill.x}px, 0, 0)`,
          }}
          className={`pointer-events-none absolute top-0.5 bottom-0.5 left-0 rounded-xs bg-surface-container-high shadow-[0_1px_2px_rgba(0,0,0,0.35)] ${
            pill.animate
              ? 'transition-[transform,width] duration-180 ease-[cubic-bezier(0.16,1,0.3,1)]'
              : ''
          }`}
        />
      )}
      {options.map((opt, idx) => {
        const active = opt.id === value;
        return (
          <button
            key={opt.id}
            ref={(node) => {
              if (node) btnRefs.current.set(opt.id, node);
              else btnRefs.current.delete(opt.id);
            }}
            type="button"
            role="tab"
            aria-selected={active}
            tabIndex={idx === focusableIdx ? 0 : -1}
            disabled={opt.disabled}
            title={opt.title}
            onClick={() => onChange(opt.id)}
            onKeyDown={(e) => handleKeyDown(e, idx)}
            className={`relative z-10 inline-flex items-center justify-center gap-1.5 ${
              fullWidth ? 'flex-1' : ''
            } ${padCls} rounded-xs font-medium whitespace-nowrap transition-colors duration-150 disabled:opacity-40 ${
              active
                ? activeTextCls
                : 'text-on-surface-variant hover:text-on-surface'
            }`}
          >
            {opt.icon}
            <span>{opt.label}</span>
          </button>
        );
      })}
    </div>
  );
}
