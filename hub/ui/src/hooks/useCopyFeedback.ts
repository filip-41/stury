import { useCallback, useEffect, useRef, useState } from 'react';
import { copyText } from '../api';

const DEFAULT_KEY = '__default__';

export function useCopyFeedback(durationMs = 1500) {
  const [copiedKey, setCopiedKey] = useState<string | null>(null);
  const timerRef = useRef<number | null>(null);

  const clearTimer = useCallback(() => {
    if (timerRef.current !== null) {
      window.clearTimeout(timerRef.current);
      timerRef.current = null;
    }
  }, []);

  useEffect(() => clearTimer, [clearTimer]);

  const copy = useCallback(
    async (text: string, key: string = DEFAULT_KEY): Promise<boolean> => {
      const ok = await copyText(text);
      if (ok) {
        clearTimer();
        setCopiedKey(key);
        timerRef.current = window.setTimeout(() => {
          timerRef.current = null;
          setCopiedKey(null);
        }, durationMs);
      }
      return ok;
    },
    [clearTimer, durationMs],
  );

  const isCopied = useCallback(
    (key: string = DEFAULT_KEY) => copiedKey === key,
    [copiedKey],
  );

  return {
    copied: copiedKey !== null,
    copiedKey,
    isCopied,
    copy,
  };
}
