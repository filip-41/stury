import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import type { QueryLang, SaveFileResponse } from './types';
import type { SourceTypeFilter } from './connectors/registry';
import { DiffDrawer } from './components/DiffDrawer';
import type { PoolViewId } from './components/KnowledgePoolView';
import type { McpSubView } from './components/McpView';
import { MountSourceModal } from './components/MountSourceModal';
import { ConnectedQuickCommandModal } from './components/QuickCommandModal';
import type {
  SchemaMode,
  SchemaValidationStatus,
} from './components/SchemaView';
import { invalidateInspectCache } from './components/Sidebar';
import { StatusIndicators } from './components/StatusIndicators';
import { ToastContainer } from './components/ToastContainer';
import { hasOpenModal } from './components/ui/Modal';
import { usePresence } from './hooks/usePresence';
import {
  DesktopIconRail,
  TopHeaderBar,
} from './shell/AppNavigation';
import { ContextualSidebar } from './shell/ContextualSidebar';
import { SectionCanvas } from './shell/SectionCanvas';
import type { NavSection } from './shell/sections';
import { ActivityProvider } from './state/ActivityContext';
import { EditorProvider, useEditor } from './state/EditorContext';
import { HubProvider, useHub } from './state/HubContext';
import { ToastProvider, useToastActions } from './state/ToastContext';

const FOCUSABLE_SELECTOR =
  'a[href], button:not(:disabled), textarea:not(:disabled), input:not(:disabled), select:not(:disabled), [tabindex]:not([tabindex="-1"])';

function escapeSqlPath(path: string): string {
  return path.replace(/'/g, "''");
}

function AppShell() {
  const hub = useHub();
  const editor = useEditor();
  const { pushToast } = useToastActions();

  const [section, setSection] = useState<NavSection>('pool');
  const [poolView, setPoolView] = useState<PoolViewId>('dashboard');
  const [selectedSourceId, setSelectedSourceId] = useState<string | null>(null);
  const [sourceFilter, setSourceFilter] = useState<SourceTypeFilter>('all');
  const [mcpSubView, setMcpSubView] = useState<McpSubView>('gateway');
  const [sidebarCollapsed, setSidebarCollapsed] = useState(false);
  const [mobileDrawerOpen, setMobileDrawerOpen] = useState(false);
  const [editDrawerOpen, setEditDrawerOpen] = useState(false);

  const [queryLang, setQueryLang] = useState<QueryLang>('sql');
  const [queryExpr, setQueryExpr] = useState<string>('SELECT * FROM _ LIMIT 25');
  const [queryInputPath, setQueryInputPath] = useState<string | null>(null);
  const [queryPreviewPath, setQueryPreviewPath] = useState<string | null>(null);
  const [queryRunNonce, setQueryRunNonce] = useState(0);
  const [activeSavedQueryId, setActiveSavedQueryId] = useState<string | null>(
    null,
  );
  const queryInitRef = useRef(false);
  const queryEditedRef = useRef(false);
  const queryNonceRef = useRef(0);
  const mobileDrawerRef = useRef<HTMLElement | null>(null);

  const [schemaMode, setSchemaMode] = useState<SchemaMode>('validate');
  const [selectedSchemaPath, setSelectedSchemaPath] = useState<string>('');
  const [schemaStatus, setSchemaStatus] = useState<SchemaValidationStatus>({
    state: 'idle',
  });

  const [quickCmdOpen, setQuickCmdOpen] = useState(false);
  const [connectModalOpen, setConnectModalOpen] = useState(false);

  const mobileDrawerPresence = usePresence(mobileDrawerOpen, 170);
  const quickCmdPresence = usePresence(quickCmdOpen, 160);

  // Initialize default SQL query from first file unless user already edited queryExpr
  useEffect(() => {
    if (!queryInitRef.current && hub.files[0]) {
      queryInitRef.current = true;
      setQueryInputPath(hub.files[0].path);
      if (!queryEditedRef.current) {
        setQueryExpr(`SELECT * FROM '${escapeSqlPath(hub.files[0].path)}' LIMIT 25`);
      }
    }
  }, [hub.files]);

  // Prune deleted schema file selection
  useEffect(() => {
    if (
      selectedSchemaPath &&
      !hub.files.some((f) => f.path === selectedSchemaPath)
    ) {
      setSelectedSchemaPath('');
    }
  }, [hub.files, selectedSchemaPath]);

  // Reset mobile drawer cleanly when resizing into desktop breakpoint
  useEffect(() => {
    if (typeof window === 'undefined' || !window.matchMedia) return;
    const mql = window.matchMedia('(min-width: 768px)');
    const onChange = (e: MediaQueryListEvent) => {
      if (e.matches) setMobileDrawerOpen(false);
    };
    if (mql.matches) setMobileDrawerOpen(false);
    mql.addEventListener('change', onChange);
    return () => mql.removeEventListener('change', onChange);
  }, []);

  // Global Cmd/Ctrl+K shortcut
  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        setConnectModalOpen(false);
        setMobileDrawerOpen(false);
        setQuickCmdOpen((prev) => !prev);
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, []);

  // Mobile drawer Escape handling (respecting open modals), focus trap & focus restore
  useEffect(() => {
    if (!mobileDrawerOpen) return;
    const prevFocused =
      document.activeElement instanceof HTMLElement
        ? document.activeElement
        : null;

    const rafId = window.requestAnimationFrame(() => {
      const aside = mobileDrawerRef.current;
      if (aside && !aside.contains(document.activeElement)) {
        const first = aside.querySelector<HTMLElement>(FOCUSABLE_SELECTOR);
        (first ?? aside).focus();
      }
    });

    const onKeyDown = (e: KeyboardEvent) => {
      if (hasOpenModal()) return;
      if (e.key === 'Escape') {
        e.preventDefault();
        setMobileDrawerOpen(false);
        return;
      }
      if (e.key === 'Tab') {
        const aside = mobileDrawerRef.current;
        if (!aside) return;
        const focusables = Array.from(
          aside.querySelectorAll<HTMLElement>(FOCUSABLE_SELECTOR),
        ).filter((el) => el.offsetParent !== null);
        if (focusables.length === 0) {
          e.preventDefault();
          return;
        }
        const first = focusables[0];
        const last = focusables[focusables.length - 1];
        if (e.shiftKey) {
          if (
            document.activeElement === first ||
            !aside.contains(document.activeElement)
          ) {
            e.preventDefault();
            last.focus();
          }
        } else if (
          document.activeElement === last ||
          !aside.contains(document.activeElement)
        ) {
          e.preventDefault();
          first.focus();
        }
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => {
      window.cancelAnimationFrame(rafId);
      window.removeEventListener('keydown', onKeyDown);
      if (prevFocused && prevFocused.isConnected) prevFocused.focus();
    };
  }, [mobileDrawerOpen]);

  const handleUserQueryExprChange = useCallback((next: string) => {
    queryEditedRef.current = true;
    setQueryExpr(next);
  }, []);

  const navigatePool = useCallback((view: PoolViewId, srcId?: string | null) => {
    setPoolView(view);
    if (srcId !== undefined) setSelectedSourceId(srcId);
  }, []);

  const openFileInExplorer = useCallback(
    (path: string) => {
      if (!editor.openOrFocusTab(path)) return;
      setSection('explorer');
      setMobileDrawerOpen(false);
    },
    [editor],
  );

  const openFileAtScope = useCallback(
    (path: string, sheet?: string, table?: string) => {
      if (!editor.openTabAtScope(path, sheet, table)) return;
      if (sheet || table) editor.requestEditorMode('table');
      setSection('explorer');
      setMobileDrawerOpen(false);
    },
    [editor],
  );

  const handleFileSaved = useCallback(
    (res: SaveFileResponse, openInTab: boolean) => {
      invalidateInspectCache(res.path);
      if (res.path === editor.selectedPath) hub.bumpReloadNonce();
      void hub.loadHubState().then(() => {
        if (openInTab) openFileInExplorer(res.path);
      });
      pushToast(
        res.created ? 'File created in workspace' : 'File overwritten',
        res.path,
        'success',
        !openInTab
          ? {
              label: 'Open in Editor',
              onClick: () => openFileInExplorer(res.path),
            }
          : undefined,
      );
    },
    [editor.selectedPath, hub, openFileInExplorer, pushToast],
  );

  const handleQueryFile = useCallback((path: string) => {
    queryInitRef.current = true;
    queryEditedRef.current = true;
    setActiveSavedQueryId(null);
    setQueryInputPath(path);
    setQueryLang('sql');
    setQueryExpr(`SELECT * FROM '${escapeSqlPath(path)}' LIMIT 25`);
    queryNonceRef.current += 1;
    setQueryRunNonce(queryNonceRef.current);
    setSection('query');
    setMobileDrawerOpen(false);
  }, []);

  const consumeQueryRunNonce = useCallback(() => {
    setQueryRunNonce(0);
  }, []);

  const handleValidateFile = useCallback(
    (path: string) => {
      if (!editor.openOrFocusTab(path)) return;
      setSchemaMode('validate');
      setSection('schema');
      setMobileDrawerOpen(false);
    },
    [editor],
  );

  const queryInputFile =
    hub.files.find((f) => f.path === queryInputPath) ?? null;
  const queryPreviewFile =
    hub.files.find((f) => f.path === queryPreviewPath) ?? null;
  const activeSavedQuery =
    hub.savedQueries.find((q) => q.id === activeSavedQueryId) ?? null;
  const activeSourceObj = selectedSourceId
    ? (hub.sources.find((s) => s.id === selectedSourceId) ?? null)
    : null;
  const wsName = hub.workspace?.name ?? 'workspace';

  const breadcrumbTail = useMemo(() => {
    if (section === 'pool') {
      if (poolView === 'source_config' && activeSourceObj) {
        return `Sources › ${activeSourceObj.name}`;
      }
      return poolView === 'sources'
        ? 'Sources'
        : poolView === 'files'
          ? 'Indexed Files'
          : 'Dashboard';
    }
    if (section === 'explorer') {
      return editor.activeFile ? editor.activeFile.path : 'Workspace Files';
    }
    if (section === 'query') {
      return activeSavedQuery
        ? `Query · ${activeSavedQuery.name}`
        : 'Query Workbench';
    }
    if (section === 'schema') {
      return schemaMode === 'validate'
        ? 'Schemas · Validate'
        : schemaMode === 'infer'
          ? 'Schemas · Infer'
          : 'Schemas · Diff';
    }
    return mcpSubView === 'activity'
      ? 'MCP · Agent Activity'
      : 'MCP · Gateway & Tools';
  }, [
    section,
    poolView,
    activeSourceObj,
    editor.activeFile,
    activeSavedQuery,
    schemaMode,
    mcpSubView,
  ]);

  const sidebarProps = {
    section,
    poolView,
    selectedSourceId,
    mcpSubView,
    queryInputPath,
    queryPreviewPath,
    activeSavedQueryId,
    selectedSchemaPath,
    onCollapseDesktop: () => setSidebarCollapsed(true),
    onCloseMobile: () => setMobileDrawerOpen(false),
    onNavigateSection: setSection,
    onNavigatePool: navigatePool,
    onSelectMcpSubView: setMcpSubView,
    onLoadSavedQuery: (sq: NonNullable<typeof activeSavedQuery>) => {
      queryInitRef.current = true;
      queryEditedRef.current = true;
      setActiveSavedQueryId(sq.id);
      setQueryLang(sq.lang);
      setQueryExpr(sq.expr);
      if (sq.file) setQueryInputPath(sq.file);
    },
    onDeletedSavedQuery: (id: string) => {
      if (activeSavedQueryId === id) setActiveSavedQueryId(null);
    },
    onToggleQueryPreview: (path: string) =>
      setQueryPreviewPath((prev) => (prev === path ? null : path)),
    onSelectSchemaFile: setSelectedSchemaPath,
    onSetSchemaMode: setSchemaMode,
  };

  const jumpMcpGateway = useCallback(() => {
    setSection('mcp');
    setMcpSubView('gateway');
    setMobileDrawerOpen(false);
  }, []);

  const desktopStatusDot = (
    <StatusIndicators
      workspace={hub.workspace}
      mcpConfig={hub.mcpConfig}
      sources={hub.sources}
      fileCount={hub.files.length}
      sseConnected={hub.sseConnected}
      hasError={Boolean(hub.workspaceError)}
      placement="right"
      onJumpMcp={jumpMcpGateway}
      onSyncAll={hub.syncAll}
    />
  );

  const mobileStatusDot = (
    <StatusIndicators
      workspace={hub.workspace}
      mcpConfig={hub.mcpConfig}
      sources={hub.sources}
      fileCount={hub.files.length}
      sseConnected={hub.sseConnected}
      hasError={Boolean(hub.workspaceError)}
      placement="bottom-end"
      onJumpMcp={jumpMcpGateway}
      onSyncAll={hub.syncAll}
    />
  );

  return (
    <div className="h-[100dvh] w-screen flex flex-col md:flex-row overflow-hidden bg-surface text-on-surface">
      <DesktopIconRail
        section={section}
        stagedCount={editor.stagedCount}
        statusNode={desktopStatusDot}
        onGoHome={() => {
          setSection('pool');
          navigatePool('dashboard', null);
        }}
        onSelectSection={(sec) => {
          setSection(sec);
          if (sidebarCollapsed) setSidebarCollapsed(false);
        }}
      />

      {/* Smoothly Collapsible Desktop Contextual Sidebar */}
      <aside
        aria-label="Contextual sidebar"
        aria-hidden={sidebarCollapsed || undefined}
        inert={sidebarCollapsed || undefined}
        className={`hidden md:flex shrink-0 flex-col h-full bg-surface-container-low overflow-hidden transition-[width] duration-200 ease-[cubic-bezier(0.16,1,0.3,1)] ${
          sidebarCollapsed ? 'w-0' : 'w-[248px]'
        }`}
      >
        <div
          className={`w-[248px] h-full min-h-0 flex flex-col border-r border-outline-variant transition-[opacity,transform] duration-180 ease-[cubic-bezier(0.16,1,0.3,1)] ${
            sidebarCollapsed
              ? 'opacity-0 -translate-x-2 pointer-events-none'
              : 'opacity-100 translate-x-0'
          }`}
        >
          <ContextualSidebar {...sidebarProps} sidebarCollapsed={sidebarCollapsed} />
        </div>
      </aside>

      {/* Mobile Slide-Out Navigation Drawer with Enter + Exit Presence */}
      {mobileDrawerPresence.mounted && (
        <div
          role="dialog"
          aria-modal="true"
          aria-label="Navigation menu"
          onClick={() => {
            if (!mobileDrawerPresence.exiting) setMobileDrawerOpen(false);
          }}
          className={`${
            mobileDrawerPresence.exiting
              ? 'animate-backdrop-out pointer-events-none'
              : 'animate-backdrop-in'
          } md:hidden fixed inset-0 z-40 bg-surface/75 backdrop-blur-[2px] flex`}
        >
          <aside
            ref={mobileDrawerRef}
            tabIndex={-1}
            onClick={(e) => e.stopPropagation()}
            className={`${
              mobileDrawerPresence.exiting
                ? 'animate-drawer-left-out'
                : 'animate-drawer-left-in'
            } w-[280px] max-w-[84vw] h-full bg-surface-container-low border-r border-outline shadow-2xl flex flex-col overflow-hidden focus:outline-none`}
          >
            <ContextualSidebar {...sidebarProps} isMobile />
          </aside>
        </div>
      )}

      <div className="flex-1 flex flex-col min-w-0 min-h-0 overflow-hidden">
        <TopHeaderBar
          section={section}
          workspaceName={wsName}
          breadcrumbTail={breadcrumbTail}
          sidebarCollapsed={sidebarCollapsed}
          schemaStatus={schemaStatus}
          mobileStatusNode={mobileStatusDot}
          onOpenMobileMenu={() => setMobileDrawerOpen(true)}
          onExpandSidebar={() => setSidebarCollapsed(false)}
          onRootCrumbClick={() => {
            if (section === 'pool') navigatePool('dashboard', null);
            else if (section === 'explorer') editor.selectScope(undefined, undefined);
            else if (section === 'mcp') setMcpSubView('gateway');
          }}
          onOpenQuickCmd={() => setQuickCmdOpen(true)}
        />

        {hub.workspaceError && (
          <div className="px-4 py-2 bg-error-container border-b border-error/40 text-xs text-on-error-container flex items-center justify-between gap-2 shrink-0">
            <span className="truncate">
              Workspace sync error: {hub.workspaceError}
            </span>
            <button
              type="button"
              onClick={() => void hub.loadHubState()}
              className="underline font-medium hover:opacity-80 shrink-0"
            >
              Retry
            </button>
          </div>
        )}

        <div className="flex-1 min-h-0 overflow-hidden relative">
          <SectionCanvas
            section={section}
            poolView={poolView}
            selectedSourceId={selectedSourceId}
            sourceFilter={sourceFilter}
            mcpSubView={mcpSubView}
            queryLang={queryLang}
            queryExpr={queryExpr}
            queryRunNonce={queryRunNonce}
            queryInputFile={queryInputFile}
            queryPreviewFile={queryPreviewFile}
            activeSavedQuery={activeSavedQuery}
            schemaMode={schemaMode}
            selectedSchemaPath={selectedSchemaPath}
            onSourceFilterChange={setSourceFilter}
            onNavigatePool={navigatePool}
            onJumpMcp={(sub) => {
              setSection('mcp');
              setMcpSubView(sub);
            }}
            onOpenConnectModal={() => setConnectModalOpen(true)}
            onOpenFile={openFileInExplorer}
            onQueryFile={handleQueryFile}
            onValidateFile={handleValidateFile}
            onBrowseSource={(sourceId) => {
              const first = hub.files.find((f) => f.source_id === sourceId);
              if (first) openFileInExplorer(first.path);
              else setSection('explorer');
            }}
            onQuerySource={(sourceId) => {
              const first = hub.files.find((f) => f.source_id === sourceId);
              if (first) handleQueryFile(first.path);
              else setSection('query');
            }}
            onQueryLangChange={setQueryLang}
            onQueryExprChange={handleUserQueryExprChange}
            onConsumeQueryRunNonce={consumeQueryRunNonce}
            onSelectQueryInputFile={setQueryInputPath}
            onCloseQueryPreviewFile={() => setQueryPreviewPath(null)}
            onSavedQueryCreatedOrUpdated={setActiveSavedQueryId}
            onSchemaModeChange={setSchemaMode}
            onSelectSchemaPath={setSelectedSchemaPath}
            onSchemaStatusChange={setSchemaStatus}
            onEditDrawerOpenChange={setEditDrawerOpen}
            onFileSaved={handleFileSaved}
          />
        </div>
      </div>

      {editor.activeFile && editor.fileData && editor.stagedCount > 0 && (
        <DiffDrawer
          key={editor.scopeKey}
          path={editor.activeFile.path}
          etag={editor.stagedBaseEtag ?? editor.fileData.etag}
          sheet={editor.effectiveSheet}
          table={editor.activeTable}
          stagedOps={editor.stagedOps}
          stagedJq={editor.stagedJq}
          readOnly={!editor.canEdit}
          openNonce={editor.diffOpenNonce}
          hidePillOnMobile={section === 'explorer' && editDrawerOpen}
          onDiscard={editor.clearStaged}
          onCommitted={editor.handleCommitted}
        />
      )}

      {quickCmdPresence.mounted && (
        <ConnectedQuickCommandModal
          open={quickCmdOpen}
          onClose={() => setQuickCmdOpen(false)}
          onJumpSection={setSection}
          onJumpPoolView={navigatePool}
          onJumpMcpView={setMcpSubView}
          onOpenFile={openFileInExplorer}
          onOpenFileAtScope={openFileAtScope}
          onJumpSheet={(sheet) => {
            if (!editor.selectScope(sheet, undefined)) return;
            editor.requestEditorMode('table');
            setSection('explorer');
          }}
          onJumpTable={(table) => {
            if (!editor.selectScope(editor.activeSheet, table)) return;
            editor.requestEditorMode('table');
            setSection('explorer');
          }}
        />
      )}

      <MountSourceModal
        open={connectModalOpen}
        workspaceName={wsName}
        readOnly={hub.readOnly}
        onClose={() => setConnectModalOpen(false)}
        onMountLocal={hub.connectLocalSource}
        onMounted={(src) => {
          setSection('pool');
          navigatePool('source_config', src.id);
        }}
      />

      <ToastContainer />
    </div>
  );
}

export default function App() {
  return (
    <ToastProvider>
      <ActivityProvider>
        <HubProvider>
          <EditorProvider>
            <AppShell />
          </EditorProvider>
        </HubProvider>
      </ActivityProvider>
    </ToastProvider>
  );
}
