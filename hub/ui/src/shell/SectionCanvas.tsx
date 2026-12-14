import { lazy, Suspense, useEffect, useState } from 'react';
import type { FileEntry, QueryLang, SavedQuery, SaveFileResponse } from '../types';
import type { SourceTypeFilter } from '../connectors/registry';
import {
  KnowledgePoolView,
  type PoolViewId,
} from '../components/KnowledgePoolView';
import type { McpSubView } from '../components/McpView';
import type {
  SchemaMode,
  SchemaValidationStatus,
} from '../components/SchemaView';
import { useActivity } from '../state/ActivityContext';
import { useEditor } from '../state/EditorContext';
import { useHub } from '../state/HubContext';
import { useToastActions } from '../state/ToastContext';
import type { NavSection } from './sections';

const LazyFileEditorView = lazy(() =>
  import('../components/FileEditorView').then((m) => ({
    default: m.FileEditorView,
  })),
);
const LazyQueryView = lazy(() =>
  import('../components/QueryView').then((m) => ({ default: m.QueryView })),
);
const LazySchemaView = lazy(() =>
  import('../components/SchemaView').then((m) => ({ default: m.SchemaView })),
);
const LazyMcpView = lazy(() =>
  import('../components/McpView').then((m) => ({ default: m.McpView })),
);

function SectionFallback() {
  return (
    <div className="p-6 space-y-2.5 max-w-xl">
      <div className="h-4 rounded-xs animate-shimmer w-1/3" />
      <div className="h-3.5 rounded-xs animate-shimmer w-5/6" />
      <div className="h-3.5 rounded-xs animate-shimmer w-2/3" />
    </div>
  );
}

/** Isolated leaf so high-frequency SSE activity only re-renders McpView. */
function ConnectedMcpView({
  subView,
  onOpenFile,
}: {
  subView: McpSubView;
  onOpenFile: (path: string) => void;
}) {
  const { workspace, mcpConfig, files, sseConnected, toggleAutoSync, toggleTool } =
    useHub();
  const { activity } = useActivity();
  const { pushToast } = useToastActions();

  return (
    <LazyMcpView
      subView={subView}
      workspace={workspace}
      mcpConfig={mcpConfig}
      activity={activity}
      files={files}
      sseConnected={sseConnected}
      onToggleAutoSync={toggleAutoSync}
      onToggleTool={toggleTool}
      onOpenFile={onOpenFile}
      onNotify={(title, detail) => pushToast(title, detail)}
    />
  );
}

export interface SectionCanvasProps {
  section: NavSection;
  poolView: PoolViewId;
  selectedSourceId: string | null;
  sourceFilter: SourceTypeFilter;
  mcpSubView: McpSubView;
  queryLang: QueryLang;
  queryExpr: string;
  queryRunNonce: number;
  queryInputFile: FileEntry | null;
  queryPreviewFile: FileEntry | null;
  activeSavedQuery: SavedQuery | null;
  schemaMode: SchemaMode;
  selectedSchemaPath: string;
  onSourceFilterChange: (filter: SourceTypeFilter) => void;
  onNavigatePool: (view: PoolViewId, sourceId?: string | null) => void;
  onJumpMcp: (sub: McpSubView) => void;
  onOpenConnectModal: () => void;
  onOpenFile: (path: string) => void;
  onQueryFile: (path: string) => void;
  onValidateFile: (path: string) => void;
  onBrowseSource: (sourceId: string) => void;
  onQuerySource: (sourceId: string) => void;
  onQueryLangChange: (lang: QueryLang) => void;
  onQueryExprChange: (expr: string) => void;
  onConsumeQueryRunNonce: () => void;
  onSelectQueryInputFile: (path: string | null) => void;
  onCloseQueryPreviewFile: () => void;
  onSavedQueryCreatedOrUpdated: (id: string) => void;
  onSchemaModeChange: (mode: SchemaMode) => void;
  onSelectSchemaPath: (path: string) => void;
  onSchemaStatusChange: (status: SchemaValidationStatus) => void;
  onEditDrawerOpenChange: (open: boolean) => void;
  onFileSaved: (res: SaveFileResponse, openInTab: boolean) => void;
}

export function SectionCanvas({
  section,
  poolView,
  selectedSourceId,
  sourceFilter,
  mcpSubView,
  queryLang,
  queryExpr,
  queryRunNonce,
  queryInputFile,
  queryPreviewFile,
  activeSavedQuery,
  schemaMode,
  selectedSchemaPath,
  onSourceFilterChange,
  onNavigatePool,
  onJumpMcp,
  onOpenConnectModal,
  onOpenFile,
  onQueryFile,
  onValidateFile,
  onBrowseSource,
  onQuerySource,
  onQueryLangChange,
  onQueryExprChange,
  onConsumeQueryRunNonce,
  onSelectQueryInputFile,
  onCloseQueryPreviewFile,
  onSavedQueryCreatedOrUpdated,
  onSchemaModeChange,
  onSelectSchemaPath,
  onSchemaStatusChange,
  onEditDrawerOpenChange,
  onFileSaved,
}: SectionCanvasProps) {
  const hub = useHub();
  const editor = useEditor();
  const { pushToast } = useToastActions();

  // Lazy-mount workbench sections on first visit, then keep mounted behind `hidden`
  // so inline schemas, validation diagnostics, query results, and editor state persist across hops.
  const [visited, setVisited] = useState({
    explorer: section === 'explorer',
    query: section === 'query',
    schema: section === 'schema',
  });

  const mountExplorer = visited.explorer || section === 'explorer';
  const mountQuery = visited.query || section === 'query';
  const mountSchema = visited.schema || section === 'schema';

  useEffect(() => {
    if (section === 'explorer' && !visited.explorer) {
      setVisited((prev) => ({ ...prev, explorer: true }));
    } else if (section === 'query' && !visited.query) {
      setVisited((prev) => ({ ...prev, query: true }));
    } else if (section === 'schema' && !visited.schema) {
      setVisited((prev) => ({ ...prev, schema: true }));
    }
  }, [section, visited.explorer, visited.query, visited.schema]);

  return (
    <div className="h-full w-full overflow-hidden">
      {section === 'pool' && (
        <div className="h-full w-full overflow-hidden">
          <KnowledgePoolView
            workspace={hub.workspace}
            workspaceError={hub.workspaceError}
            files={hub.files}
            schemaFiles={hub.schemaFiles}
            sources={hub.sources}
            rules={hub.rules}
            mcpConfig={hub.mcpConfig}
            poolView={poolView}
            selectedSourceId={selectedSourceId}
            sourceFilter={sourceFilter}
            onSourceFilterChange={onSourceFilterChange}
            onNavigatePool={onNavigatePool}
            onJumpMcp={onJumpMcp}
            onOpenConnectModal={onOpenConnectModal}
            sseConnected={hub.sseConnected}
            onSyncAll={hub.syncAll}
            onSyncSource={hub.syncOneSource}
            onToggleSourcePause={hub.toggleSourcePause}
            onRemoveSource={async (id) => {
              const ok = await hub.removeSource(id);
              if (ok && selectedSourceId === id) onNavigatePool('sources', null);
              return ok;
            }}
            onToggleAutoSync={hub.toggleAutoSync}
            onCycleRuleAccess={hub.cycleRuleAccess}
            onAddRule={hub.addRule}
            onUpdateRule={hub.editRule}
            onDeleteRule={hub.removeRule}
            onToggleFileAccess={hub.toggleFileAccess}
            onOpenFile={onOpenFile}
            onQueryFile={onQueryFile}
            onValidateFile={onValidateFile}
            onBrowseSource={onBrowseSource}
            onQuerySource={onQuerySource}
            onNotify={(title, detail) => pushToast(title, detail)}
          />
        </div>
      )}

      {mountExplorer && (
        <div
          className={
            section === 'explorer' ? 'h-full w-full overflow-hidden' : 'hidden'
          }
        >
          <Suspense fallback={<SectionFallback />}>
            <LazyFileEditorView
              isActive={section === 'explorer'}
              files={hub.files}
              openTabs={editor.openTabs}
              activeTabPath={editor.selectedPath}
              activeFile={editor.activeFile}
              fileData={editor.fileData}
              inspectInfo={editor.inspectInfo}
              fileLoading={editor.fileLoading}
              fileError={editor.fileError}
              readOnly={hub.readOnly}
              activeSheet={editor.activeSheet}
              activeTable={editor.activeTable}
              offset={editor.offset}
              limit={editor.limit}
              reloadNonce={hub.reloadNonce}
              stagedOps={editor.stagedOps}
              stagedJq={editor.stagedJq}
              requestedMode={editor.editorModeIntent?.mode}
              requestedModeNonce={editor.editorModeIntent?.nonce ?? 0}
              onConsumeRequestedMode={editor.consumeEditorModeIntent}
              onSelectTab={(p) => {
                editor.openOrFocusTab(p);
              }}
              onCloseTab={editor.closeTab}
              onSelectSheet={(s) => {
                editor.selectScope(s, undefined);
              }}
              onSelectTable={(t) => {
                editor.selectScope(editor.activeSheet, t);
              }}
              onPageChange={editor.setOffset}
              onStageOp={editor.stageOp}
              onUnstageOp={editor.unstageOp}
              onStageJq={editor.stageJq}
              onDiscardEdits={editor.clearStaged}
              onOpenDiffPreview={editor.openDiffPreview}
              onEditDrawerOpenChange={onEditDrawerOpenChange}
              onFileSaved={onFileSaved}
              onNotify={(title, detail) => pushToast(title, detail)}
            />
          </Suspense>
        </div>
      )}

      {mountQuery && (
        <div
          className={
            section === 'query' ? 'h-full w-full overflow-hidden' : 'hidden'
          }
        >
          <Suspense fallback={<SectionFallback />}>
            <LazyQueryView
              isActive={section === 'query'}
              lang={queryLang}
              onLangChange={onQueryLangChange}
              expr={queryExpr}
              onExprChange={onQueryExprChange}
              runNonce={queryRunNonce}
              onConsumeRunNonce={onConsumeQueryRunNonce}
              reloadNonce={hub.reloadNonce}
              activeFile={queryInputFile}
              onSelectInputFile={onSelectQueryInputFile}
              previewFile={queryPreviewFile}
              onClosePreviewFile={onCloseQueryPreviewFile}
              activeSavedQuery={activeSavedQuery}
              readOnly={hub.readOnly}
              onSaveQuery={async (body) => {
                const saved = await hub.saveQuery(body);
                if (saved) onSavedQueryCreatedOrUpdated(saved.id);
              }}
              onFileSaved={onFileSaved}
              onNotify={(title, detail, kind) => pushToast(title, detail, kind)}
            />
          </Suspense>
        </div>
      )}

      {mountSchema && (
        <div
          className={
            section === 'schema' ? 'h-full w-full overflow-hidden' : 'hidden'
          }
        >
          <Suspense fallback={<SectionFallback />}>
            <LazySchemaView
              mode={schemaMode}
              onModeChange={onSchemaModeChange}
              files={hub.files}
              schemaFiles={hub.schemaFiles}
              activeFile={editor.activeFile}
              onSelectTargetFile={(p) => {
                editor.openOrFocusTab(p);
              }}
              activeSheet={editor.activeSheet}
              activeTable={editor.activeTable}
              selectedSchemaPath={selectedSchemaPath}
              onSelectSchemaPath={onSelectSchemaPath}
              readOnly={hub.readOnly}
              onOpenFileInEditor={onOpenFile}
              onFileSaved={onFileSaved}
              onStatusChange={onSchemaStatusChange}
              onNotify={(title, detail) => pushToast(title, detail)}
            />
          </Suspense>
        </div>
      )}

      {section === 'mcp' && (
        <div className="h-full w-full overflow-hidden">
          <Suspense fallback={<SectionFallback />}>
            <ConnectedMcpView subView={mcpSubView} onOpenFile={onOpenFile} />
          </Suspense>
        </div>
      )}
    </div>
  );
}
