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
import { ToastProvider, useToast } from './state/ToastContext';

function AppShell() {
  const hub = useHub();
  const editor = useEditor();
  const { toasts, pushToast, dismissToast } = useToast();

  const [section, setSection] = useState<NavSection>('pool');
  const [poolView, setPoolView] = useState<PoolViewId>('dashboard');
  const [selectedSourceId, setSelectedSourceId] = useState<string | null>(null);
  const [sourceFilter, setSourceFilter] = useState<SourceTypeFilter>('all');
  const [mcpSubView, setMcpSubView] = useState<McpSubView>('gateway');
  const [sidebarCollapsed, setSidebarCollapsed] = useState(false);
  const [mobileDrawerOpen, setMobileDrawerOpen] = useState(false);

  const [queryLang, setQueryLang] = useState<QueryLang>('sql');
  const [queryExpr, setQueryExpr] = useState<string>('SELECT * FROM _ LIMIT 25');
  const [queryInputPath, setQueryInputPath] = useState<string | null>(null);
  const [queryPreviewPath, setQueryPreviewPath] = useState<string | null>(null);
  const [queryRunNonce, setQueryRunNonce] = useState(0);
  const [activeSavedQueryId, setActiveSavedQueryId] = useState<string | null>(
    null,
  );
  const queryInitRef = useRef(false);

  const [schemaMode, setSchemaMode] = useState<SchemaMode>('validate');
  const [selectedSchemaPath, setSelectedSchemaPath] = useState<string>('');
  const [schemaStatus, setSchemaStatus] = useState<SchemaValidationStatus>({
    state: 'idle',
  });

  const [quickCmdOpen, setQuickCmdOpen] = useState(false);
  const [connectModalOpen, setConnectModalOpen] = useState(false);

  useEffect(() => {
    if (!queryInitRef.current && hub.files[0]) {
      queryInitRef.current = true;
      setQueryInputPath(hub.files[0].path);
      setQueryExpr(`SELECT * FROM '${hub.files[0].path}' LIMIT 25`);
    }
  }, [hub.files]);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        setConnectModalOpen(false);
        setQuickCmdOpen((prev) => !prev);
      } else if (e.key === 'Escape' && mobileDrawerOpen) {
        setMobileDrawerOpen(false);
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [mobileDrawerOpen]);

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
      if (!editor.openOrFocusTab(path)) return;
      if (!editor.selectScope(sheet, table)) return;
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
    setQueryInputPath(path);
    setQueryLang('sql');
    setQueryExpr(`SELECT * FROM '${path}' LIMIT 25`);
    setQueryRunNonce((n) => n + 1);
    setSection('query');
    setMobileDrawerOpen(false);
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

      {!sidebarCollapsed && (
        <aside
          aria-label="Contextual sidebar"
          className="hidden md:flex w-[248px] shrink-0 flex-col h-full bg-surface-container-low border-r border-outline-variant overflow-hidden"
        >
          <ContextualSidebar {...sidebarProps} />
        </aside>
      )}

      {mobileDrawerOpen && (
        <div
          role="dialog"
          aria-modal="true"
          aria-label="Navigation menu"
          onClick={() => setMobileDrawerOpen(false)}
          className="md:hidden fixed inset-0 z-50 bg-surface/75 backdrop-blur-[2px] flex"
        >
          <aside
            onClick={(e) => e.stopPropagation()}
            className="animate-drawer-left-in w-[280px] max-w-[84vw] h-full bg-surface-container-low border-r border-outline shadow-2xl flex flex-col overflow-hidden"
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
            onQueryExprChange={setQueryExpr}
            onConsumeQueryRunNonce={() => setQueryRunNonce(0)}
            onSelectQueryInputFile={setQueryInputPath}
            onCloseQueryPreviewFile={() => setQueryPreviewPath(null)}
            onSavedQueryCreatedOrUpdated={setActiveSavedQueryId}
            onSchemaModeChange={setSchemaMode}
            onSelectSchemaPath={setSelectedSchemaPath}
            onSchemaStatusChange={setSchemaStatus}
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
          onConsumeOpenNonce={editor.consumeDiffOpenNonce}
          onDiscard={editor.clearStaged}
          onCommitted={editor.handleCommitted}
        />
      )}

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

      <ToastContainer toasts={toasts} onDismiss={dismissToast} />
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
