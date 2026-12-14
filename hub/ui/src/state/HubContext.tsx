import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from 'react';
import type {
  AccessLevel,
  ActivityEntry,
  ExposureRule,
  FileEntry,
  McpConfigResponse,
  QueryLang,
  SavedQuery,
  SourceInfo,
  WorkspaceInfo,
} from '../types';
import {
  createRule,
  createSavedQuery,
  createSource,
  deleteRule,
  deleteSavedQuery,
  deleteSource,
  fetchActivity,
  fetchFiles,
  fetchMcpConfig,
  fetchRules,
  fetchSavedQueries,
  fetchSources,
  fetchWorkspace,
  syncAllSources,
  syncSource,
  toggleSourcePause,
  updateMcpConfig,
  updateRule,
  updateSavedQuery,
  updateSource,
} from '../api';
import { isSchemaFile } from '../formats';
import { invalidateInspectCache } from '../components/Sidebar';
import { useActivityActions } from './ActivityContext';
import { useToastActions } from './ToastContext';

export interface SaveQueryInput {
  id?: string;
  name: string;
  lang: QueryLang;
  expr: string;
  file?: string | null;
  description?: string;
}

interface HubContextValue {
  workspace: WorkspaceInfo | null;
  files: FileEntry[];
  schemaFiles: FileEntry[];
  sources: SourceInfo[];
  mountedSourceIds: Set<string>;
  rules: ExposureRule[];
  mcpConfig: McpConfigResponse | null;
  savedQueries: SavedQuery[];
  workspaceError: string | null;
  sseConnected: boolean;
  reloadNonce: number;
  readOnly: boolean;
  enabledToolsCount: number;
  loadHubState: () => Promise<FileEntry[] | null>;
  bumpReloadNonce: () => void;
  connectLocalSource: (body: {
    path: string;
    id?: string;
    schema?: string;
  }) => Promise<SourceInfo>;
  syncAll: () => Promise<void>;
  syncOneSource: (id: string) => Promise<void>;
  toggleSourcePause: (source: SourceInfo) => Promise<void>;
  removeSource: (id: string) => Promise<boolean>;
  toggleAutoSync: () => Promise<void>;
  toggleTool: (toolId: string) => Promise<void>;
  cycleRuleAccess: (rule: ExposureRule) => Promise<void>;
  addRule: (body: {
    pattern: string;
    source: string;
    source_id?: string | null;
    access: AccessLevel;
    schema?: string;
  }) => Promise<void>;
  editRule: (
    id: string,
    body: {
      pattern?: string;
      source?: string;
      source_id?: string | null;
      access?: AccessLevel;
      schema?: string | null;
    },
  ) => Promise<void>;
  removeRule: (id: string) => Promise<void>;
  toggleFileAccess: (file: FileEntry) => Promise<void>;
  saveQuery: (body: SaveQueryInput) => Promise<SavedQuery | null>;
  renameSavedQuery: (id: string, name: string) => Promise<boolean>;
  removeSavedQuery: (id: string) => Promise<boolean>;
}

const HubContext = createContext<HubContextValue | null>(null);

const SSE_BASE_BACKOFF_MS = 1000;
const SSE_MAX_BACKOFF_MS = 30000;

export function HubProvider({ children }: { children: ReactNode }) {
  const { pushToast } = useToastActions();
  const { pushActivityEvent, mergeActivitySnapshot } = useActivityActions();

  const [workspace, setWorkspace] = useState<WorkspaceInfo | null>(null);
  const [files, setFiles] = useState<FileEntry[]>([]);
  const [sources, setSources] = useState<SourceInfo[]>([]);
  const [rules, setRules] = useState<ExposureRule[]>([]);
  const [mcpConfig, setMcpConfig] = useState<McpConfigResponse | null>(null);
  const [savedQueries, setSavedQueries] = useState<SavedQuery[]>([]);
  const [workspaceError, setWorkspaceError] = useState<string | null>(null);
  const [sseConnected, setSseConnected] = useState(false);
  const [reloadNonce, setReloadNonce] = useState(0);

  const refreshSeqRef = useRef(0);
  const rulesMutationSeqRef = useRef(0);
  const sourceMutationSeqRef = useRef(0);
  const syncAllSeqRef = useRef(0);
  const enabledToolsRef = useRef<string[]>([]);
  const toolToggleChainRef = useRef<Promise<void>>(Promise.resolve());
  const readOnlyRef = useRef(false);
  const autoSyncRef = useRef(true);
  const autoSyncInFlightRef = useRef(false);

  const readOnly = workspace?.read_only ?? false;
  readOnlyRef.current = readOnly;
  autoSyncRef.current = mcpConfig?.auto_sync ?? workspace?.auto_sync ?? true;

  const bumpReloadNonce = useCallback(() => {
    setReloadNonce((n) => n + 1);
  }, []);

  const loadHubState = useCallback(async (): Promise<FileEntry[] | null> => {
    const seq = ++refreshSeqRef.current;
    try {
      const [ws, fl, srcs, rls, mcp, act, queries] = await Promise.all([
        fetchWorkspace(),
        fetchFiles(),
        fetchSources(),
        fetchRules(),
        fetchMcpConfig(),
        fetchActivity(100),
        fetchSavedQueries().catch(() => null),
      ]);
      if (seq !== refreshSeqRef.current) return null;
      setWorkspace(ws);
      setFiles(fl);
      setSources(srcs);
      setRules(rls);
      setMcpConfig(mcp);
      enabledToolsRef.current = mcp.enabled_tools;
      mergeActivitySnapshot(act);
      if (queries !== null) setSavedQueries(queries);
      setWorkspaceError(null);
      return fl;
    } catch (e) {
      if (seq === refreshSeqRef.current) {
        setWorkspaceError(e instanceof Error ? e.message : String(e));
      }
      return null;
    }
  }, [mergeActivitySnapshot]);

  useEffect(() => {
    void loadHubState();
  }, [loadHubState]);

  // Live SSE filesystem & activity stream with exponential backoff reconnect & catch-up
  useEffect(() => {
    let disposed = false;
    let es: EventSource | null = null;
    let debounceTimer: number | null = null;
    let reconnectTimer: number | null = null;
    let backoffMs = SSE_BASE_BACKOFF_MS;
    let hasConnectedBefore = false;

    const scheduleRefresh = () => {
      if (debounceTimer !== null) window.clearTimeout(debounceTimer);
      debounceTimer = window.setTimeout(() => {
        debounceTimer = null;
        if (disposed) return;
        invalidateInspectCache();
        void loadHubState();
        setReloadNonce((n) => n + 1);
      }, 150);
    };

    const onActivity = (ev: MessageEvent) => {
      try {
        const entry = JSON.parse(ev.data as string) as ActivityEntry;
        pushActivityEvent(entry);
      } catch {
        // Ignore malformed SSE payload
      }
    };

    const connect = () => {
      if (disposed) return;
      es = new EventSource('/api/v1/events');

      es.onopen = () => {
        if (disposed) return;
        setSseConnected(true);
        backoffMs = SSE_BASE_BACKOFF_MS;
        if (hasConnectedBefore) {
          // Catch-up refresh after transient disconnect
          invalidateInspectCache();
          void loadHubState();
          setReloadNonce((n) => n + 1);
        } else {
          hasConnectedBefore = true;
        }
      };

      es.onerror = () => {
        if (disposed) return;
        setSseConnected(false);
        if (es && es.readyState === EventSource.CLOSED) {
          es.close();
          es = null;
          if (reconnectTimer !== null) window.clearTimeout(reconnectTimer);
          const delay = backoffMs;
          backoffMs = Math.min(SSE_MAX_BACKOFF_MS, backoffMs * 2);
          reconnectTimer = window.setTimeout(() => {
            reconnectTimer = null;
            connect();
          }, delay);
        }
      };

      es.addEventListener('fs', scheduleRefresh);
      es.addEventListener('resync', scheduleRefresh);
      es.addEventListener('activity', onActivity as EventListener);
    };

    connect();

    return () => {
      disposed = true;
      if (debounceTimer !== null) window.clearTimeout(debounceTimer);
      if (reconnectTimer !== null) window.clearTimeout(reconnectTimer);
      es?.close();
    };
  }, [loadHubState, pushActivityEvent]);

  const connectLocalSource = useCallback(
    async (body: { path: string; id?: string; schema?: string }) => {
      if (readOnlyRef.current) {
        throw new Error('Workspace is read-only');
      }
      refreshSeqRef.current += 1;
      const res = await createSource({
        path: body.path,
        id: body.id,
        kind: 'local',
        schema: body.schema,
      });
      refreshSeqRef.current += 1;
      setSources(res.sources);
      await loadHubState();
      pushToast('Source mounted', res.source.name);
      return res.source;
    },
    [loadHubState, pushToast],
  );

  const syncAll = useCallback(async () => {
    const seq = ++syncAllSeqRef.current;
    refreshSeqRef.current += 1;
    try {
      const res = await syncAllSources();
      if (seq !== syncAllSeqRef.current) return;
      refreshSeqRef.current += 1;
      setSources(res.sources);
      const [ws, fl] = await Promise.all([fetchWorkspace(), fetchFiles()]);
      if (seq !== syncAllSeqRef.current) return;
      refreshSeqRef.current += 1;
      setWorkspace(ws);
      setFiles(fl);
      invalidateInspectCache();
      setReloadNonce((n) => n + 1);
      pushToast('Pool synced', `${fl.length} files indexed`);
    } catch (e) {
      pushToast(
        'Sync failed',
        e instanceof Error ? e.message : String(e),
        'error',
      );
    }
  }, [pushToast]);

  const syncOneSource = useCallback(
    async (id: string) => {
      try {
        await syncSource(id);
        invalidateInspectCache();
        await loadHubState();
        setReloadNonce((n) => n + 1);
        pushToast('Source synced', id);
      } catch (e) {
        pushToast(
          'Source sync failed',
          e instanceof Error ? e.message : String(e),
          'error',
        );
      }
    },
    [loadHubState, pushToast],
  );

  const handleToggleSourcePause = useCallback(
    async (source: SourceInfo) => {
      if (readOnlyRef.current) return;
      const seq = ++sourceMutationSeqRef.current;
      refreshSeqRef.current += 1;
      const nextStatus = source.paused ? 'active' : 'paused';
      try {
        try {
          await updateSource(source.id, { status: nextStatus });
        } catch {
          await toggleSourcePause(source.id, !source.paused);
        }
        const srcs = await fetchSources();
        if (seq === sourceMutationSeqRef.current) {
          refreshSeqRef.current += 1;
          setSources(srcs);
        }
        pushToast(
          nextStatus === 'paused' ? 'Source paused' : 'Source resumed',
          source.name,
        );
      } catch (e) {
        pushToast(
          'Failed to update source',
          e instanceof Error ? e.message : String(e),
          'error',
        );
      }
    },
    [pushToast],
  );

  const removeSource = useCallback(
    async (id: string): Promise<boolean> => {
      if (readOnlyRef.current) return false;
      refreshSeqRef.current += 1;
      try {
        const res = await deleteSource(id);
        refreshSeqRef.current += 1;
        setSources(res.sources);
        await loadHubState();
        pushToast('Source removed', id, 'info');
        return true;
      } catch (e) {
        pushToast(
          'Failed to remove source',
          e instanceof Error ? e.message : String(e),
          'error',
        );
        return false;
      }
    },
    [loadHubState, pushToast],
  );

  const toggleAutoSync = useCallback(async () => {
    if (readOnlyRef.current || autoSyncInFlightRef.current) return;
    autoSyncInFlightRef.current = true;
    const nextValue = !autoSyncRef.current;
    refreshSeqRef.current += 1;
    try {
      const updated = await updateMcpConfig({ auto_sync: nextValue });
      refreshSeqRef.current += 1;
      setMcpConfig(updated);
      enabledToolsRef.current = updated.enabled_tools;
      autoSyncRef.current = updated.auto_sync;
      const [ws, srcs] = await Promise.all([fetchWorkspace(), fetchSources()]);
      refreshSeqRef.current += 1;
      setWorkspace(ws);
      setSources(srcs);
      pushToast(nextValue ? 'Auto-sync enabled' : 'Auto-sync paused');
    } catch (e) {
      pushToast(
        'Failed to update auto-sync',
        e instanceof Error ? e.message : String(e),
        'error',
      );
    } finally {
      autoSyncInFlightRef.current = false;
    }
  }, [pushToast]);

  const toggleTool = useCallback(
    (toolId: string): Promise<void> => {
      if (readOnlyRef.current) return Promise.resolve();
      const run = async () => {
        refreshSeqRef.current += 1;
        const enabled = new Set(enabledToolsRef.current);
        if (enabled.has(toolId)) enabled.delete(toolId);
        else enabled.add(toolId);
        const nextList = Array.from(enabled);
        enabledToolsRef.current = nextList;
        try {
          const updated = await updateMcpConfig({ enabled_tools: nextList });
          refreshSeqRef.current += 1;
          enabledToolsRef.current = updated.enabled_tools;
          setMcpConfig(updated);
          setWorkspace((prev) =>
            prev
              ? { ...prev, mcp_enabled_tools: updated.enabled_tools.length }
              : prev,
          );
        } catch (e) {
          pushToast(
            'Failed to toggle MCP tool',
            e instanceof Error ? e.message : String(e),
            'error',
          );
          const fresh = await fetchMcpConfig().catch(() => null);
          if (fresh) {
            enabledToolsRef.current = fresh.enabled_tools;
            setMcpConfig(fresh);
          }
        }
      };
      toolToggleChainRef.current = toolToggleChainRef.current.then(run, run);
      return toolToggleChainRef.current;
    },
    [pushToast],
  );

  const cycleRuleAccess = useCallback(
    async (rule: ExposureRule) => {
      if (readOnlyRef.current) return;
      const seq = ++rulesMutationSeqRef.current;
      refreshSeqRef.current += 1;
      const nextAccess: AccessLevel =
        rule.access === 'read_write'
          ? 'read_only'
          : rule.access === 'read_only'
            ? 'excluded'
            : 'read_write';
      try {
        const res = await updateRule(rule.id, { access: nextAccess });
        if (seq !== rulesMutationSeqRef.current) return;
        refreshSeqRef.current += 1;
        setRules(res.rules);
        const fl = await fetchFiles();
        if (seq !== rulesMutationSeqRef.current) return;
        refreshSeqRef.current += 1;
        setFiles(fl);
      } catch (e) {
        pushToast(
          'Failed to update rule',
          e instanceof Error ? e.message : String(e),
          'error',
        );
      }
    },
    [pushToast],
  );

  const addRule = useCallback(
    async (body: {
      pattern: string;
      source: string;
      source_id?: string | null;
      access: AccessLevel;
      schema?: string;
    }) => {
      if (readOnlyRef.current) return;
      const seq = ++rulesMutationSeqRef.current;
      refreshSeqRef.current += 1;
      try {
        const res = await createRule(body);
        if (seq !== rulesMutationSeqRef.current) return;
        refreshSeqRef.current += 1;
        setRules(res.rules);
        const fl = await fetchFiles();
        if (seq !== rulesMutationSeqRef.current) return;
        refreshSeqRef.current += 1;
        setFiles(fl);
      } catch (e) {
        pushToast(
          'Failed to add rule',
          e instanceof Error ? e.message : String(e),
          'error',
        );
        throw e;
      }
    },
    [pushToast],
  );

  const editRule = useCallback(
    async (
      id: string,
      body: {
        pattern?: string;
        source?: string;
        source_id?: string | null;
        access?: AccessLevel;
        schema?: string | null;
      },
    ) => {
      if (readOnlyRef.current) return;
      const seq = ++rulesMutationSeqRef.current;
      refreshSeqRef.current += 1;
      try {
        const res = await updateRule(id, body);
        if (seq !== rulesMutationSeqRef.current) return;
        refreshSeqRef.current += 1;
        setRules(res.rules);
        const fl = await fetchFiles();
        if (seq !== rulesMutationSeqRef.current) return;
        refreshSeqRef.current += 1;
        setFiles(fl);
      } catch (e) {
        pushToast(
          'Failed to update rule',
          e instanceof Error ? e.message : String(e),
          'error',
        );
        throw e;
      }
    },
    [pushToast],
  );

  const removeRule = useCallback(
    async (id: string) => {
      if (readOnlyRef.current) return;
      const seq = ++rulesMutationSeqRef.current;
      refreshSeqRef.current += 1;
      try {
        const res = await deleteRule(id);
        if (seq === rulesMutationSeqRef.current) {
          refreshSeqRef.current += 1;
          setRules(res.rules);
          const fl = await fetchFiles();
          if (seq === rulesMutationSeqRef.current) {
            refreshSeqRef.current += 1;
            setFiles(fl);
          }
        }
        pushToast('Exposure rule removed', undefined, 'info');
      } catch (e) {
        pushToast(
          'Failed to delete rule',
          e instanceof Error ? e.message : String(e),
          'error',
        );
      }
    },
    [pushToast],
  );

  const toggleFileAccess = useCallback(
    async (file: FileEntry) => {
      if (readOnlyRef.current) return;
      const exact = rules.find(
        (r) =>
          r.pattern.trim() === file.path &&
          (r.source === '*' ||
            r.source === file.source_id ||
            r.source_id === file.source_id),
      );
      if (exact) {
        await cycleRuleAccess(exact);
      } else {
        const nextAccess: AccessLevel =
          file.access === 'excluded' ? 'read_write' : 'excluded';
        await addRule({
          pattern: file.path,
          source: file.source_id,
          source_id: file.source_id,
          access: nextAccess,
        }).catch(() => {});
      }
    },
    [rules, cycleRuleAccess, addRule],
  );

  const saveQuery = useCallback(
    async (body: SaveQueryInput): Promise<SavedQuery | null> => {
      if (readOnlyRef.current) return null;
      try {
        if (body.id) {
          const updated = await updateSavedQuery(body.id, {
            name: body.name,
            lang: body.lang,
            expr: body.expr,
            file: body.file,
            description: body.description,
          });
          setSavedQueries((prev) =>
            prev.map((q) => (q.id === updated.id ? updated : q)),
          );
          pushToast('Saved query updated', updated.name);
          return updated;
        }
        const created = await createSavedQuery({
          name: body.name,
          lang: body.lang,
          expr: body.expr,
          file: body.file,
          description: body.description,
        });
        setSavedQueries((prev) => [created, ...prev]);
        pushToast('Query saved', created.name);
        return created;
      } catch (e) {
        pushToast(
          'Failed to save query',
          e instanceof Error ? e.message : String(e),
          'error',
        );
        return null;
      }
    },
    [pushToast],
  );

  const renameSavedQuery = useCallback(
    async (id: string, name: string): Promise<boolean> => {
      if (readOnlyRef.current) return false;
      const nextName = name.trim();
      if (!nextName) return false;
      try {
        const updated = await updateSavedQuery(id, { name: nextName });
        setSavedQueries((prev) =>
          prev.map((q) => (q.id === updated.id ? updated : q)),
        );
        pushToast('Query renamed', nextName);
        return true;
      } catch (e) {
        pushToast(
          'Rename failed',
          e instanceof Error ? e.message : String(e),
          'error',
        );
        return false;
      }
    },
    [pushToast],
  );

  const removeSavedQuery = useCallback(
    async (id: string): Promise<boolean> => {
      if (readOnlyRef.current) return false;
      try {
        await deleteSavedQuery(id);
        setSavedQueries((prev) => prev.filter((q) => q.id !== id));
        pushToast('Saved query deleted', undefined, 'info');
        return true;
      } catch (e) {
        pushToast(
          'Delete failed',
          e instanceof Error ? e.message : String(e),
          'error',
        );
        return false;
      }
    },
    [pushToast],
  );

  const schemaFiles = useMemo(
    () => files.filter((f) => isSchemaFile(f.path)),
    [files],
  );

  const mountedSourceIds = useMemo(
    () => new Set(sources.filter((s) => !s.is_primary).map((s) => s.id)),
    [sources],
  );

  const enabledToolsCount =
    workspace?.mcp_enabled_tools ?? mcpConfig?.enabled_tools.length ?? 0;

  const value = useMemo<HubContextValue>(
    () => ({
      workspace,
      files,
      schemaFiles,
      sources,
      mountedSourceIds,
      rules,
      mcpConfig,
      savedQueries,
      workspaceError,
      sseConnected,
      reloadNonce,
      readOnly,
      enabledToolsCount,
      loadHubState,
      bumpReloadNonce,
      connectLocalSource,
      syncAll,
      syncOneSource,
      toggleSourcePause: handleToggleSourcePause,
      removeSource,
      toggleAutoSync,
      toggleTool,
      cycleRuleAccess,
      addRule,
      editRule,
      removeRule,
      toggleFileAccess,
      saveQuery,
      renameSavedQuery,
      removeSavedQuery,
    }),
    [
      workspace,
      files,
      schemaFiles,
      sources,
      mountedSourceIds,
      rules,
      mcpConfig,
      savedQueries,
      workspaceError,
      sseConnected,
      reloadNonce,
      readOnly,
      enabledToolsCount,
      loadHubState,
      bumpReloadNonce,
      connectLocalSource,
      syncAll,
      syncOneSource,
      handleToggleSourcePause,
      removeSource,
      toggleAutoSync,
      toggleTool,
      cycleRuleAccess,
      addRule,
      editRule,
      removeRule,
      toggleFileAccess,
      saveQuery,
      renameSavedQuery,
      removeSavedQuery,
    ],
  );

  return <HubContext.Provider value={value}>{children}</HubContext.Provider>;
}

export function useHub(): HubContextValue {
  const ctx = useContext(HubContext);
  if (!ctx) throw new Error('useHub must be used within HubProvider');
  return ctx;
}
