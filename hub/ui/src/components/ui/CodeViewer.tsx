import { useEffect, useMemo, useRef, useState } from 'react';
import { Check, Copy, WrapText } from 'lucide-react';
import { tokenizeCodeLine, type CodeToken } from '../../formats';
import { useCopyFeedback } from '../../hooks/useCopyFeedback';

const VIRTUALIZE_THRESHOLD = 200;
const OVERSCAN_LINES = 30;
const WRAPPED_PAGE_STEP = 500;
const SCROLL_BLOCK_LINES = 10;
const TOKEN_CACHE_MAX = 2000;

function quantizeVisibleStart(scrollTop: number, rowHeight: number): number {
  return (
    Math.floor(scrollTop / (rowHeight * SCROLL_BLOCK_LINES)) *
    SCROLL_BLOCK_LINES
  );
}

export interface CodeViewerProps {
  content: string;
  format: string;
  wrapLines?: boolean;
  onWrapChange?: (wrap: boolean) => void;
  showLineNumbers?: boolean;
  showToolbar?: boolean;
  compact?: boolean;
  className?: string;
  onCopied?: () => void;
}

export function CodeViewer({
  content,
  format,
  wrapLines: controlledWrap,
  onWrapChange,
  showLineNumbers = true,
  showToolbar = false,
  compact = false,
  className = '',
  onCopied,
}: CodeViewerProps) {
  const [internalWrap, setInternalWrap] = useState(false);
  const wrapLines = controlledWrap ?? internalWrap;
  const toggleWrap = () => {
    const next = !wrapLines;
    if (onWrapChange) onWrapChange(next);
    else setInternalWrap(next);
  };

  const { copied, copy } = useCopyFeedback();

  const lines = useMemo(() => content.split('\n'), [content]);
  const lineCount = lines.length;
  const rowHeight = compact ? 20 : 24;
  const shouldVirtualize = lineCount > VIRTUALIZE_THRESHOLD && !wrapLines;

  // Per-(content, format) token cache so scrolling never re-tokenizes lines
  const tokenCache = useMemo(
    () => new Map<number, CodeToken[]>(),
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [content, format],
  );

  const scrollRef = useRef<HTMLDivElement | null>(null);
  // Quantized first visible line index (avoids per-pixel re-renders)
  const [visibleStart, setVisibleStart] = useState(0);
  const [viewportH, setViewportH] = useState(600);
  const [wrappedLimit, setWrappedLimit] = useState(WRAPPED_PAGE_STEP);

  // Reset scroll & wrapped page cap when content identity changes
  useEffect(() => {
    setWrappedLimit(WRAPPED_PAGE_STEP);
    if (scrollRef.current) {
      scrollRef.current.scrollTop = 0;
    }
    setVisibleStart(0);
  }, [content]);

  // Sync quantized visibleStart & viewport height whenever virtualization toggles
  useEffect(() => {
    const el = scrollRef.current;
    if (!el || !shouldVirtualize) return;
    setVisibleStart(quantizeVisibleStart(el.scrollTop, rowHeight));
    setViewportH(el.clientHeight || 600);
    if (typeof ResizeObserver === 'undefined') return;
    const ro = new ResizeObserver((entries) => {
      for (const entry of entries) {
        if (entry.contentRect.height > 0) {
          setViewportH(entry.contentRect.height);
        }
      }
    });
    ro.observe(el);
    return () => ro.disconnect();
  }, [shouldVirtualize, rowHeight]);

  const { startIdx, endIdx } = useMemo(() => {
    if (!shouldVirtualize) {
      const cap = wrapLines && lineCount > wrappedLimit ? wrappedLimit : lineCount;
      return { startIdx: 0, endIdx: cap };
    }
    const clampedStart = Math.min(visibleStart, Math.max(0, lineCount - 1));
    const visibleCount = Math.ceil(viewportH / rowHeight);
    const s = Math.max(0, clampedStart - OVERSCAN_LINES);
    const e = Math.min(
      lineCount,
      clampedStart + visibleCount + SCROLL_BLOCK_LINES + OVERSCAN_LINES,
    );
    return { startIdx: s, endIdx: e };
  }, [shouldVirtualize, wrapLines, lineCount, wrappedLimit, visibleStart, rowHeight, viewportH]);

  const tokenizedSlice = useMemo(() => {
    const out: CodeToken[][] = [];
    for (let idx = startIdx; idx < endIdx; idx += 1) {
      let cached = tokenCache.get(idx);
      if (!cached) {
        cached = tokenizeCodeLine(lines[idx], format);
        if (tokenCache.size >= TOKEN_CACHE_MAX) {
          const oldest = tokenCache.keys().next().value;
          if (oldest !== undefined) tokenCache.delete(oldest);
        }
        tokenCache.set(idx, cached);
      }
      out.push(cached);
    }
    return out;
  }, [lines, startIdx, endIdx, format, tokenCache]);

  const gutterWidthClass =
    lineCount >= 10000
      ? 'w-14'
      : lineCount >= 1000
        ? 'w-12'
        : compact
          ? 'w-8'
          : 'w-10';

  const rowPadClass = compact ? 'px-3' : 'px-3 md:px-5';
  const textSizeClass = compact
    ? 'text-[11.5px] leading-5'
    : 'text-[12.5px] leading-6';

  return (
    <div className={`relative flex flex-col min-h-0 h-full bg-surface ${className}`}>
      {showToolbar && (
        <div className="px-3 py-1.5 border-b border-outline-variant bg-surface-container-low/60 flex items-center justify-between gap-2 shrink-0 text-[11px]">
          <span className="font-mono text-on-surface-variant tabular-nums">
            {lineCount.toLocaleString()} {lineCount === 1 ? 'line' : 'lines'}
          </span>
          <div className="flex items-center gap-1.5">
            <button
              type="button"
              title={wrapLines ? 'Disable line wrap' : 'Enable line wrap'}
              onClick={toggleWrap}
              className={`p-1 rounded-xs border transition-colors ${
                wrapLines
                  ? 'bg-surface-container-high border-primary/50 text-primary'
                  : 'bg-surface border-outline-variant text-on-surface-variant hover:text-on-surface'
              }`}
            >
              <WrapText className="w-3.5 h-3.5" />
            </button>
            <button
              type="button"
              onClick={async () => {
                const ok = await copy(content);
                if (ok) onCopied?.();
              }}
              className="btn-press inline-flex items-center gap-1 px-2 py-0.5 rounded-xs bg-surface border border-outline-variant text-xs font-medium text-on-surface hover:text-primary"
            >
              {copied ? (
                <Check className="animate-check-pop w-3 h-3 text-success" />
              ) : (
                <Copy className="w-3 h-3" />
              )}
              <span>{copied ? 'Copied' : 'Copy'}</span>
            </button>
          </div>
        </div>
      )}

      <div
        ref={scrollRef}
        onScroll={
          shouldVirtualize
            ? (e) => {
                const next = quantizeVisibleStart(
                  e.currentTarget.scrollTop,
                  rowHeight,
                );
                setVisibleStart((prev) => (prev === next ? prev : next));
              }
            : undefined
        }
        className="flex-1 min-h-0 overflow-auto font-mono"
      >
        {shouldVirtualize ? (
          <div
            className="relative py-2 min-w-full w-max"
            style={{ height: lineCount * rowHeight + 16 }}
          >
            <div
              style={{
                transform: `translate3d(0, ${startIdx * rowHeight}px, 0)`,
              }}
              className={textSizeClass}
            >
              {tokenizedSlice.map((tokens, offset) => {
                const lineNum = startIdx + offset + 1;
                return (
                  <div
                    key={lineNum}
                    style={{ height: rowHeight }}
                    className={`flex items-baseline hover:bg-surface-container-low/70 ${rowPadClass} transition-colors`}
                  >
                    {showLineNumbers && (
                      <span
                        className={`${gutterWidthClass} shrink-0 text-right pr-3.5 text-outline select-none text-[11px] tabular-nums`}
                      >
                        {lineNum}
                      </span>
                    )}
                    <span className="whitespace-pre">
                      {tokens.map((tok, ti) => (
                        <span key={ti} className={tok.cls}>
                          {tok.text}
                        </span>
                      ))}
                    </span>
                  </div>
                );
              })}
            </div>
          </div>
        ) : (
          <div
            className={`py-2.5 ${textSizeClass} ${
              wrapLines ? '' : 'min-w-full w-max'
            }`}
          >
            {tokenizedSlice.map((tokens, offset) => {
              const lineNum = startIdx + offset + 1;
              return (
                <div
                  key={lineNum}
                  className={`flex hover:bg-surface-container-low/70 ${rowPadClass} transition-colors`}
                >
                  {showLineNumbers && (
                    <span
                      className={`${gutterWidthClass} shrink-0 text-right pr-3.5 text-outline select-none text-[11px] tabular-nums`}
                    >
                      {lineNum}
                    </span>
                  )}
                  <span
                    className={
                      wrapLines
                        ? 'whitespace-pre-wrap break-all'
                        : 'whitespace-pre'
                    }
                  >
                    {tokens.map((tok, ti) => (
                      <span key={ti} className={tok.cls}>
                        {tok.text}
                      </span>
                    ))}
                  </span>
                </div>
              );
            })}
            {wrapLines && endIdx < lineCount && (
              <div className="px-4 py-3 flex items-center gap-2 border-t border-outline-variant/60 mt-2">
                <span className="text-xs text-on-surface-variant font-sans">
                  Showing {endIdx.toLocaleString()} of {lineCount.toLocaleString()} wrapped lines
                </span>
                <button
                  type="button"
                  onClick={() => setWrappedLimit((n) => n + WRAPPED_PAGE_STEP)}
                  className="px-2.5 py-1 rounded-xs bg-surface-container border border-outline-variant text-xs font-sans text-primary hover:bg-surface-container-high"
                >
                  Load +{Math.min(WRAPPED_PAGE_STEP, lineCount - endIdx)} lines
                </button>
              </div>
            )}
          </div>
        )}
      </div>
    </div>
  );
}
