import {
  useCallback,
  useLayoutEffect,
  useRef,
  useState,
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
 * Compact Linear-style segmented control with a GPU-composited sliding pill indicator.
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
  const [pill, setPill] = useState<{
    x: number;
    w: number;
    ready: boolean;
  }>({ x: 0, w: 0, ready: false });

  const measure = useCallback(() => {
    const activeBtn = value !== null ? btnRefs.current.get(value) : undefined;
    const container = containerRef.current;
    if (!activeBtn || !container) {
      setPill((prev) => (prev.w === 0 ? prev : { x: 0, w: 0, ready: prev.ready }));
      return;
    }
    const x = activeBtn.offsetLeft;
    const w = activeBtn.offsetWidth;
    setPill((prev) => {
      if (prev.x === x && prev.w === w && prev.ready) return prev;
      return { x, w, ready: true };
    });
  }, [value]);

  useLayoutEffect(() => {
    measure();
  }, [measure, options]);

  useLayoutEffect(() => {
    const el = containerRef.current;
    if (!el || typeof ResizeObserver === 'undefined') return;
    const ro = new ResizeObserver(() => measure());
    ro.observe(el);
    return () => ro.disconnect();
  }, [measure]);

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
            pill.ready
              ? 'transition-[transform,width] duration-180 ease-[cubic-bezier(0.16,1,0.3,1)]'
              : ''
          }`}
        />
      )}
      {options.map((opt) => {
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
            disabled={opt.disabled}
            title={opt.title}
            onClick={() => onChange(opt.id)}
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
