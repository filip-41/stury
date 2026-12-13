import {
  createContext,
  useCallback,
  useContext,
  useMemo,
  useState,
  type ReactNode,
} from 'react';
import type { ActivityEntry } from '../types';

const MAX_ACTIVITY_ENTRIES = 200;

interface ActivityContextValue {
  activity: ActivityEntry[];
  pushActivityEvent: (entry: ActivityEntry) => void;
  mergeActivitySnapshot: (fetched: ActivityEntry[]) => void;
}

const ActivityContext = createContext<ActivityContextValue | null>(null);

export function ActivityProvider({ children }: { children: ReactNode }) {
  const [activity, setActivity] = useState<ActivityEntry[]>([]);

  const pushActivityEvent = useCallback((entry: ActivityEntry) => {
    setActivity((prev) => {
      if (prev.some((a) => a.id === entry.id)) return prev;
      return [entry, ...prev].slice(0, MAX_ACTIVITY_ENTRIES);
    });
  }, []);

  // Merge snapshot with existing live SSE events so an fs refresh never clobbers newer events
  const mergeActivitySnapshot = useCallback((fetched: ActivityEntry[]) => {
    setActivity((prev) => {
      if (prev.length === 0) return fetched.slice(0, MAX_ACTIVITY_ENTRIES);
      const byId = new Map<string, ActivityEntry>();
      for (const item of fetched) byId.set(item.id, item);
      for (const item of prev) {
        if (!byId.has(item.id)) byId.set(item.id, item);
      }
      return Array.from(byId.values())
        .sort((a, b) => b.timestamp - a.timestamp)
        .slice(0, MAX_ACTIVITY_ENTRIES);
    });
  }, []);

  const value = useMemo(
    () => ({ activity, pushActivityEvent, mergeActivitySnapshot }),
    [activity, pushActivityEvent, mergeActivitySnapshot],
  );

  return (
    <ActivityContext.Provider value={value}>
      {children}
    </ActivityContext.Provider>
  );
}

export function useActivity(): ActivityContextValue {
  const ctx = useContext(ActivityContext);
  if (!ctx) throw new Error('useActivity must be used within ActivityProvider');
  return ctx;
}
