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
  FileDataResponse,
  FileEntry,
  InspectInfo,
  StagedOp,
} from '../types';
import { fetchFileData, inspectFile } from '../api';
import { invalidateInspectCache } from '../components/Sidebar';
import { useHub } from './HubContext';
import { useToastActions } from './ToastContext';

export type EditorViewMode = 'native' | 'table' | 'preview' | 'convert';

export interface EditorModeIntent {
  mode: EditorViewMode;
  nonce: number;
}

interface EditorContextValue {
  openTabs: string[];
  selectedPath: string | null;
  activeFile: FileEntry | null;
  canEdit: boolean;
  inspectInfo: InspectInfo | null;
  fileData: FileDataResponse | null;
  fileLoading: boolean;
  fileError: string | null;
  activeSheet: string | undefined;
  activeTable: string | undefined;
  effectiveSheet: string | undefined;
  scopeKey: string;
  offset: number;
  limit: number;
  setOffset: (nextOffset: number) => void;
  stagedOps: StagedOp[];
  stagedJq: string;
  stagedBaseEtag: string | null;
  stagedCount: number;
  diffOpenNonce: number;
  editorModeIntent: EditorModeIntent | null;
  openOrFocusTab: (path: string | null) => boolean;
  openTabAtScope: (
    path: string,
    sheet?: string,
    table?: string,
  ) => boolean;
  closeTab: (path: string) => void;
  selectScope: (sheet: string | undefined, table: string | undefined) => boolean;
  requestEditorMode: (mode: EditorViewMode) => void;
  consumeEditorModeIntent: () => void;
  stageOp: (op: StagedOp) => void;
  unstageOp: (pointer: string) => void;
  stageJq: (expr: string) => void;
  clearStaged: () => void;
  openDiffPreview: () => void;
  handleCommitted: () => void;
}

const EditorContext = createContext<EditorContextValue | null>(null);

const PAGE_LIMIT = 100;

export function EditorProvider({ children }: { children: ReactNode }) {
  const { files, reloadNonce, readOnly, loadHubState, bumpReloadNonce } =
    useHub();
  const { pushToast } = useToastActions();

  const [openTabs, setOpenTabs] = useState<string[]>([]);
  const [selectedPath, setSelectedPath] = useState<string | null>(null);
  const [editorModeIntent, setEditorModeIntent] =
    useState<EditorModeIntent | null>(null);
  const modeSeqRef = useRef(0);
  const diffNonceRef = useRef(0);
  const tabsInitializedRef = useRef(false);

  const [inspectInfo, setInspectInfo] = useState<InspectInfo | null>(null);
  const [fileData, setFileData] = useState<FileDataResponse | null>(null);
  const [fileLoading, setFileLoading] = useState(false);
  const [fileError, setFileError] = useState<string | null>(null);
  const [activeSheet, setActiveSheet] = useState<string | undefined>(undefined);
  const [activeTable, setActiveTable] = useState<string | undefined>(undefined);
  const [offset, setOffset] = useState(0);

  const [stagedOps, setStagedOps] = useState<StagedOp[]>([]);
  const [stagedJq, setStagedJq] = useState('');
  const [stagedBaseEtag, setStagedBaseEtag] = useState<string | null>(null);
  const [diffOpenNonce, setDiffOpenNonce] = useState(0);

  const openTabsRef = useRef(openTabs);
  openTabsRef.current = openTabs;
  const selectedPathRef = useRef(selectedPath);
  selectedPathRef.current = selectedPath;
  const activeSheetRef = useRef(activeSheet);
  activeSheetRef.current = activeSheet;
  const activeTableRef = useRef(activeTable);
  activeTableRef.current = activeTable;
  const stagedOpsRef = useRef(stagedOps);
  stagedOpsRef.current = stagedOps;
  const stagedJqRef = useRef(stagedJq);
  stagedJqRef.current = stagedJq;
  const stagedCount = stagedOps.length + (stagedJq.trim() ? 1 : 0);
  const stagedCountRef = useRef(stagedCount);
  stagedCountRef.current = stagedCount;

  const clearStaged = useCallback(() => {
    stagedCountRef.current = 0;
    stagedOpsRef.current = [];
    stagedJqRef.current = '';
    setStagedOps([]);
    setStagedJq('');
    setStagedBaseEtag(null);
    setDiffOpenNonce(0);
  }, []);

  const confirmDiscardIfDirty = useCallback(
    (actionLabel: string): boolean => {
      if (stagedCountRef.current === 0) return true;
      const ok = window.confirm(
        `You have ${stagedCountRef.current} unsaved staged ${
          stagedCountRef.current === 1 ? 'edit' : 'edits'
        }. Discard them and ${actionLabel}?`,
      );
      if (ok) clearStaged();
      return ok;
    },
    [clearStaged],
  );

  // Boot initial tab once and prune deleted files on subsequent refreshes
  useEffect(() => {
    if (files.length === 0) {
      if (tabsInitializedRef.current) {
        clearStaged();
        setOpenTabs([]);
        setSelectedPath(null);
        setActiveSheet(undefined);
        setActiveTable(undefined);
        setOffset(0);
        setInspectInfo(null);
        setFileData(null);
        setFileError(null);
      }
      return;
    }
    const pathSet = new Set(files.map((f) => f.path));
    if (!tabsInitializedRef.current) {
      tabsInitializedRef.current = true;
      setOpenTabs([files[0].path]);
      setSelectedPath(files[0].path);
      return;
    }
    setOpenTabs((prev) => {
      const filtered = prev.filter((p) => pathSet.has(p));
      return filtered.length === prev.length ? prev : filtered;
    });
    if (selectedPathRef.current && !pathSet.has(selectedPathRef.current)) {
      clearStaged();
      setSelectedPath(null);
      setActiveSheet(undefined);
      setActiveTable(undefined);
      setOffset(0);
      setInspectInfo(null);
      setFileData(null);
      setFileError(null);
    }
  }, [files, clearStaged]);

  // Load inspect metadata whenever selectedPath or reloadNonce changes
  useEffect(() => {
    if (!selectedPath) {
      setInspectInfo(null);
      return;
    }
    const ctrl = new AbortController();
    inspectFile(selectedPath, ctrl.signal)
      .then((info) => {
        if (!ctrl.signal.aborted) setInspectInfo(info);
      })
      .catch(() => {
        if (!ctrl.signal.aborted) setInspectInfo(null);
      });
    return () => ctrl.abort();
  }, [selectedPath, reloadNonce]);

  // Load structured/paginated file data for Table/Tree & ETag surgical edits
  useEffect(() => {
    if (!selectedPath) {
      setFileData(null);
      setFileError(null);
      setFileLoading(false);
      return;
    }
    const ctrl = new AbortController();
    setFileLoading(true);
    setFileError(null);
    fetchFileData(
      selectedPath,
      {
        sheet: activeTable ? undefined : activeSheet,
        table: activeTable,
        offset,
        limit: PAGE_LIMIT,
      },
      ctrl.signal,
    )
      .then((res) => {
        if (!ctrl.signal.aborted) setFileData(res);
      })
      .catch((e) => {
        if (!ctrl.signal.aborted) {
          setFileError(e instanceof Error ? e.message : String(e));
        }
      })
      .finally(() => {
        if (!ctrl.signal.aborted) setFileLoading(false);
      });
    return () => ctrl.abort();
  }, [selectedPath, activeSheet, activeTable, offset, reloadNonce]);

  const selectScope = useCallback(
    (sheet: string | undefined, table: string | undefined): boolean => {
      if (sheet === activeSheetRef.current && table === activeTableRef.current) {
        return true;
      }
      if (!confirmDiscardIfDirty('switch sheet/table')) return false;
      setDiffOpenNonce(0);
      activeSheetRef.current = sheet;
      activeTableRef.current = table;
      setActiveSheet(sheet);
      setActiveTable(table);
      setOffset(0);
      return true;
    },
    [confirmDiscardIfDirty],
  );

  const openOrFocusTab = useCallback(
    (path: string | null): boolean => {
      if (!path) {
        if (!confirmDiscardIfDirty('clear selection')) return false;
        setDiffOpenNonce(0);
        selectedPathRef.current = null;
        activeSheetRef.current = undefined;
        activeTableRef.current = undefined;
        setSelectedPath(null);
        setActiveSheet(undefined);
        setActiveTable(undefined);
        setOffset(0);
        return true;
      }
      if (path !== selectedPathRef.current) {
        if (!confirmDiscardIfDirty(`open ${path.split('/').pop() ?? path}`)) {
          return false;
        }
        setDiffOpenNonce(0);
        selectedPathRef.current = path;
        activeSheetRef.current = undefined;
        activeTableRef.current = undefined;
        setSelectedPath(path);
        setActiveSheet(undefined);
        setActiveTable(undefined);
        setOffset(0);
        setInspectInfo(null);
        setFileData(null);
        setFileError(null);
      }
      setOpenTabs((prev) => (prev.includes(path) ? prev : [...prev, path]));
      return true;
    },
    [confirmDiscardIfDirty],
  );

  // Atomic open + scope selection (single discard prompt, no stale sheet/table closure)
  const openTabAtScope = useCallback(
    (path: string, sheet?: string, table?: string): boolean => {
      const sameFile = path === selectedPathRef.current;
      const sameScope =
        sheet === activeSheetRef.current && table === activeTableRef.current;

      if (!sameFile) {
        if (!confirmDiscardIfDirty(`open ${path.split('/').pop() ?? path}`)) {
          return false;
        }
        setDiffOpenNonce(0);
        selectedPathRef.current = path;
        activeSheetRef.current = sheet;
        activeTableRef.current = table;
        setSelectedPath(path);
        setActiveSheet(sheet);
        setActiveTable(table);
        setOffset(0);
        setInspectInfo(null);
        setFileData(null);
        setFileError(null);
      } else if (!sameScope) {
        if (!confirmDiscardIfDirty('switch sheet/table')) return false;
        setDiffOpenNonce(0);
        activeSheetRef.current = sheet;
        activeTableRef.current = table;
        setActiveSheet(sheet);
        setActiveTable(table);
        setOffset(0);
      }
      setOpenTabs((prev) => (prev.includes(path) ? prev : [...prev, path]));
      return true;
    },
    [confirmDiscardIfDirty],
  );

  // Compute next tabs & fallback outside state updater so side effects never run inside updater
  const closeTab = useCallback(
    (path: string) => {
      const currentTabs = openTabsRef.current;
      const isClosingActive = path === selectedPathRef.current;
      if (isClosingActive && !confirmDiscardIfDirty('close this tab')) {
        return;
      }
      const idx = currentTabs.indexOf(path);
      const nextTabs = currentTabs.filter((p) => p !== path);
      setOpenTabs(nextTabs);
      if (isClosingActive) {
        setDiffOpenNonce(0);
        const fallback =
          nextTabs.length > 0
            ? nextTabs[Math.min(idx, nextTabs.length - 1)]
            : null;
        selectedPathRef.current = fallback;
        activeSheetRef.current = undefined;
        activeTableRef.current = undefined;
        setSelectedPath(fallback);
        setActiveSheet(undefined);
        setActiveTable(undefined);
        setOffset(0);
        setInspectInfo(null);
        setFileData(null);
        setFileError(null);
      }
    },
    [confirmDiscardIfDirty],
  );

  const requestEditorMode = useCallback((mode: EditorViewMode) => {
    modeSeqRef.current += 1;
    setEditorModeIntent({ mode, nonce: modeSeqRef.current });
  }, []);

  const consumeEditorModeIntent = useCallback(() => {
    setEditorModeIntent(null);
  }, []);

  const stageOp = useCallback(
    (op: StagedOp) => {
      if (!stagedBaseEtag && fileData?.etag) setStagedBaseEtag(fileData.etag);
      const prev = stagedOpsRef.current;
      const idx = prev.findIndex((p) => p.pointer === op.pointer);
      const next =
        idx >= 0 ? prev.map((p, i) => (i === idx ? op : p)) : [...prev, op];
      stagedOpsRef.current = next;
      stagedCountRef.current =
        next.length + (stagedJqRef.current.trim() ? 1 : 0);
      setStagedOps(next);
    },
    [stagedBaseEtag, fileData?.etag],
  );

  const unstageOp = useCallback((pointer: string) => {
    const next = stagedOpsRef.current.filter((p) => p.pointer !== pointer);
    stagedOpsRef.current = next;
    stagedCountRef.current =
      next.length + (stagedJqRef.current.trim() ? 1 : 0);
    setStagedOps(next);
    if (next.length === 0 && !stagedJqRef.current.trim()) {
      setStagedBaseEtag(null);
    }
  }, []);

  const stageJq = useCallback(
    (expr: string) => {
      if (expr.trim() && !stagedBaseEtag && fileData?.etag) {
        setStagedBaseEtag(fileData.etag);
      }
      stagedJqRef.current = expr;
      stagedCountRef.current =
        stagedOpsRef.current.length + (expr.trim() ? 1 : 0);
      if (!expr.trim() && stagedOpsRef.current.length === 0) {
        setStagedBaseEtag(null);
      }
      setStagedJq(expr);
    },
    [stagedBaseEtag, fileData?.etag],
  );

  const openDiffPreview = useCallback(() => {
    diffNonceRef.current += 1;
    setDiffOpenNonce(diffNonceRef.current);
  }, []);

  const handleCommitted = useCallback(() => {
    const path = selectedPathRef.current;
    clearStaged();
    if (path) invalidateInspectCache(path);
    bumpReloadNonce();
    void loadHubState();
    pushToast('Changes applied to disk', path ?? undefined);
  }, [clearStaged, bumpReloadNonce, loadHubState, pushToast]);

  const activeFile = useMemo(
    () => files.find((f) => f.path === selectedPath) ?? null,
    [files, selectedPath],
  );

  const canEdit =
    !readOnly &&
    Boolean(activeFile) &&
    Boolean(fileData) &&
    activeFile?.format !== 'plain' &&
    activeFile?.editable !== false;

  const effectiveSheet = activeTable
    ? undefined
    : (activeSheet ?? inspectInfo?.sheets?.[0]?.name);

  const scopeKey = `${selectedPath ?? ''}|${activeSheet ?? ''}|${activeTable ?? ''}`;

  const value = useMemo<EditorContextValue>(
    () => ({
      openTabs,
      selectedPath,
      activeFile,
      canEdit,
      inspectInfo,
      fileData,
      fileLoading,
      fileError,
      activeSheet,
      activeTable,
      effectiveSheet,
      scopeKey,
      offset,
      limit: PAGE_LIMIT,
      setOffset,
      stagedOps,
      stagedJq,
      stagedBaseEtag,
      stagedCount,
      diffOpenNonce,
      editorModeIntent,
      openOrFocusTab,
      openTabAtScope,
      closeTab,
      selectScope,
      requestEditorMode,
      consumeEditorModeIntent,
      stageOp,
      unstageOp,
      stageJq,
      clearStaged,
      openDiffPreview,
      handleCommitted,
    }),
    [
      openTabs,
      selectedPath,
      activeFile,
      canEdit,
      inspectInfo,
      fileData,
      fileLoading,
      fileError,
      activeSheet,
      activeTable,
      effectiveSheet,
      scopeKey,
      offset,
      stagedOps,
      stagedJq,
      stagedBaseEtag,
      stagedCount,
      diffOpenNonce,
      editorModeIntent,
      openOrFocusTab,
      openTabAtScope,
      closeTab,
      selectScope,
      requestEditorMode,
      consumeEditorModeIntent,
      stageOp,
      unstageOp,
      stageJq,
      clearStaged,
      openDiffPreview,
      handleCommitted,
    ],
  );

  return (
    <EditorContext.Provider value={value}>{children}</EditorContext.Provider>
  );
}

export function useEditor(): EditorContextValue {
  const ctx = useContext(EditorContext);
  if (!ctx) throw new Error('useEditor must be used within EditorProvider');
  return ctx;
}
