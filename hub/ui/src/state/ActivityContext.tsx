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

export interface ActivityActionsValue {
  pushActivityEvent: (entry: ActivityEntry) => void;
  mergeActivitySnapshot: (fetched: ActivityEntry[]) => void;
}

interface ActivityStateValue {
  activity: ActivityEntry[];
}

const ActivityStateContext = createContext<ActivityStateValue | null>(null);
const ActivityActionsContext = createContext<ActivityActionsValue | null>(null);

export function ActivityProvider({ children }: { children: ReactNode }) {
  const [activity, setActivity] = useState<ActivityEntry[]>([]);

  const pushActivityEvent = useCallback((entry: ActivityEntry) => {
    setActivity((prev) => {
      if (prev.some((a) => a.id === entry.id)) return prev;
      return [entry, ...prev].slice(0, MAX_ACTIVITY_ENTRIES);
    });
  }, []);

  // Merge snapshot with existing live SSE events; return prev unchanged when nothing changed
  const mergeActivitySnapshot = useCallback((fetched: ActivityEntry[]) => {
    setActivity((prev) => {
      if (prev.length === 0) {
        if (fetched.length === 0) return prev;
        return fetched.slice(0, MAX_ACTIVITY_ENTRIES);
      }
      const byId = new Map<string, ActivityEntry>();
      for (const item of fetched) byId.set(item.id, item);
      for (const item of prev) {
        if (!byId.has(item.id)) byId.set(item.id, item);
      }
      const merged = Array.from(byId.values())
        .sort((a, b) => b.timestamp - a.timestamp)
        .slice(0, MAX_ACTIVITY_ENTRIES);

      if (
        merged.length === prev.length &&
        merged.every(
          (item, idx) =>
            item.id === prev[idx].id &&
            item.timestamp === prev[idx].timestamp &&
            item.status === prev[idx].status,
        )
      ) {
        return prev;
      }
      return merged;
    });
  }, []);

  const stateValue = useMemo(() => ({ activity }), [activity]);
  const actionsValue = useMemo<ActivityActionsValue>(
    () => ({ pushActivityEvent, mergeActivitySnapshot }),
    [pushActivityEvent, mergeActivitySnapshot],
  );

  return (
    <ActivityActionsContext.Provider value={actionsValue}>
      <ActivityStateContext.Provider value={stateValue}>
        {children}
      </ActivityStateContext.Provider>
    </ActivityActionsContext.Provider>
  );
}

export function useActivityActions(): ActivityActionsValue {
  const ctx = useContext(ActivityActionsContext);
  if (!ctx) {
    throw new Error('useActivityActions must be used within ActivityProvider');
  }
  return ctx;
}

export function useActivity(): ActivityStateValue & ActivityActionsValue {
  const state = useContext(ActivityStateContext);
  const actions = useContext(ActivityActionsContext);
  if (!state || !actions) {
    throw new Error('useActivity must be used within ActivityProvider');
  }
  return useMemo(() => ({ ...state, ...actions }), [state, actions]);
}
