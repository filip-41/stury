import { useState, type DragEvent } from 'react';
import {
  Activity,
  Bookmark,
  Check,
  Database,
  FileCode2,
  GitCompare,
  LayoutDashboard,
  Pencil,
  Radio,
  ShieldCheck,
  Trash2,
  Wand2,
  X,
} from 'lucide-react';
import type { SavedQuery } from '../types';
import { formatDotColor, formatLabel } from '../formats';
import { useActivity } from '../state/ActivityContext';
import { useEditor } from '../state/EditorContext';
import { useHub } from '../state/HubContext';
import type { PoolViewId } from '../components/KnowledgePoolView';
import type { McpSubView } from '../components/McpView';
import type { SchemaMode } from '../components/SchemaView';
import { FileTreeNav } from '../components/Sidebar';
import { ConfirmButton } from '../components/ui/ConfirmButton';
import { SECTIONS, type NavSection } from './sections';
import {
  createShortcut,
  serializeShortcutDrag,
  type PinnedShortcut,
} from './shortcuts';

interface ContextualSidebarProps {
  isMobile?: boolean;
  sidebarCollapsed?: boolean;
  section: NavSection;
  poolView: PoolViewId;
  selectedSourceId: string | null;
  mcpSubView: McpSubView;
  queryInputPath: string | null;
  queryPreviewPath: string | null;
  activeSavedQueryId: string | null;
  schemaMode: SchemaMode;
  selectedSchemaPath: string;
  onCloseMobile: () => void;
  onNavigateSection: (sec: NavSection) => void;
  onNavigatePool: (view: PoolViewId, sourceId?: string | null) => void;
  onSelectMcpSubView: (sub: McpSubView) => void;
  onLoadSavedQuery: (sq: SavedQuery) => void;
  onDeletedSavedQuery: (id: string) => void;
  onToggleQueryPreview: (path: string) => void;
  onSelectSchemaFile: (path: string) => void;
  onSetSchemaMode: (mode: SchemaMode) => void;
  onShortcutDragStateChange?: (dragging: boolean) => void;
}

function makeDragProps(
  enabled: boolean,
  shortcut: PinnedShortcut,
  onDragStateChange?: (dragging: boolean) => void,
) {
  if (!enabled) return {};
  return {
    draggable: true,
    onDragStart: (e: DragEvent) => {
      serializeShortcutDrag(e.dataTransfer, shortcut);
      onDragStateChange?.(true);
    },
    onDragEnd: () => {
      onDragStateChange?.(false);
    },
  };
}

/** Isolated leaf so only the MCP sidebar re-renders on high-frequency SSE activity. */
function McpSidebarLinks({
  mcpSubView,
  enabledToolsCount,
  enableDrag,
  onSelect,
  onShortcutDragStateChange,
}: {
  mcpSubView: McpSubView;
  enabledToolsCount: number;
  enableDrag: boolean;
  onSelect: (sub: McpSubView) => void;
  onShortcutDragStateChange?: (dragging: boolean) => void;
}) {
  const { activity } = useActivity();
  const items = [
    {
      id: 'gateway' as McpSubView,
      label: 'Gateway & Tools',
      icon: Radio,
      badge: `${enabledToolsCount}`,
    },
    {
      id: 'activity' as McpSubView,
      label: 'Agent Activity',
      icon: Activity,
      badge: String(activity.length),
    },
  ] as const;

  return (
    <div className="flex flex-col gap-0.5 overflow-y-auto pr-0.5">
      {items.map((item) => {
        const Icon = item.icon;
        const active = mcpSubView === item.id;
        return (
          <button
            key={item.id}
            type="button"
            {...makeDragProps(
              enableDrag,
              createShortcut('mcp_view', item.id, item.label),
              onShortcutDragStateChange,
            )}
            onClick={() => onSelect(item.id)}
            className={`flex items-center justify-between px-2 py-1.5 rounded-sm text-xs transition-colors ${
              enableDrag ? 'cursor-grab active:cursor-grabbing' : ''
            } ${
              active
                ? 'bg-surface-container text-on-surface font-medium'
                : 'text-on-surface-variant hover:bg-surface-container/60 hover:text-on-surface'
            }`}
          >
            <span className="flex items-center gap-2 min-w-0">
              <Icon
                className={`w-3.5 h-3.5 shrink-0 ${
                  active ? 'text-primary' : 'opacity-75'
                }`}
              />
              <span className="truncate">{item.label}</span>
            </span>
            <span className="font-mono text-[11px] tabular-nums text-on-surface-variant">
              {item.badge}
            </span>
          </button>
        );
      })}
    </div>
  );
}

const SCHEMA_MODES: Array<{
  id: SchemaMode;
  label: string;
  icon: typeof ShieldCheck;
}> = [
  { id: 'validate', label: 'Validate', icon: ShieldCheck },
  { id: 'infer', label: 'Infer', icon: Wand2 },
  { id: 'diff', label: 'Diff', icon: GitCompare },
];

export function ContextualSidebar({
  isMobile = false,
  sidebarCollapsed = false,
  section,
  poolView,
  selectedSourceId,
  mcpSubView,
  queryInputPath,
  queryPreviewPath,
  activeSavedQueryId,
  schemaMode,
  selectedSchemaPath,
  onCloseMobile,
  onNavigateSection,
  onNavigatePool,
  onSelectMcpSubView,
  onLoadSavedQuery,
  onDeletedSavedQuery,
  onToggleQueryPreview,
  onSelectSchemaFile,
  onSetSchemaMode,
  onShortcutDragStateChange,
}: ContextualSidebarProps) {
  const {
    files,
    schemaFiles,
    sources,
    mountedSourceIds,
    savedQueries,
    readOnly,
    enabledToolsCount,
    renameSavedQuery,
    removeSavedQuery,
  } = useHub();

  const editor = useEditor();

  const [renamingQueryId, setRenamingQueryId] = useState<string | null>(null);
  const [renameQueryDraft, setRenameQueryDraft] = useState('');

  const enableDrag = !isMobile;
  const maybeCloseMobile = () => {
    if (isMobile) onCloseMobile();
  };

  const commitRename = async (id: string) => {
    if (readOnly) {
      setRenamingQueryId(null);
      return;
    }
    const trimmed = renameQueryDraft.trim();
    if (!trimmed) {
      setRenamingQueryId(null);
      return;
    }
    const ok = await renameSavedQuery(id, trimmed);
    if (ok) setRenamingQueryId(null);
  };

  const showSourcesCount = sources.length > 1 || files.length > 0;

  return (
    <div
      className={`flex flex-col h-full min-h-0 select-none ${
        isMobile ? 'pb-safe' : ''
      }`}
    >
      {/* Top Logo bar aligned strictly to h-11 (44px) hairline across rail + header */}
      <div
        className={`shrink-0 border-b border-outline-variant px-2.5 flex items-center justify-between gap-2 ${
          isMobile
            ? 'min-h-11 pt-[max(0.5rem,env(safe-area-inset-top))] pb-2'
            : 'h-11'
        }`}
      >
        <button
          type="button"
          title="Go to Dashboard"
          onClick={() => {
            onNavigateSection('pool');
            onNavigatePool('dashboard', null);
            maybeCloseMobile();
          }}
          className="flex items-center px-1 hover:opacity-90 transition-opacity"
        >
          <img
            src="/header.png"
            alt="stury"
            className="h-4 w-auto object-contain shrink-0"
          />
        </button>

        {isMobile && (
          <button
            type="button"
            aria-label="Close navigation menu"
            onClick={onCloseMobile}
            className="min-w-[32px] min-h-[32px] p-1.5 rounded-sm text-on-surface-variant hover:text-on-surface hover:bg-surface-container flex items-center justify-center"
          >
            <X className="w-4 h-4" />
          </button>
        )}
      </div>

      {/* Mobile Section Nav */}
      {isMobile && (
        <div className="px-2.5 pt-2.5 shrink-0">
          <nav aria-label="Main sections" className="flex flex-col gap-0.5">
            {SECTIONS.map((item) => {
              const Icon = item.icon;
              const active = section === item.id;
              return (
                <button
                  key={item.id}
                  type="button"
                  aria-current={active ? 'page' : undefined}
                  onClick={() => {
                    onNavigateSection(item.id);
                    onCloseMobile();
                  }}
                  className={`relative flex items-center justify-between px-2 py-2 rounded-sm text-xs transition-colors ${
                    active
                      ? 'bg-surface-container text-primary font-medium'
                      : 'text-on-surface-variant hover:bg-surface-container/60 hover:text-on-surface'
                  }`}
                >
                  <span className="flex items-center gap-2.5 min-w-0">
                    <Icon className="w-4 h-4 shrink-0" aria-hidden="true" />
                    <span className="truncate">{item.label}</span>
                  </span>
                  {item.id === 'explorer' && editor.stagedCount > 0 && (
                    <span className="w-1.5 h-1.5 rounded-full bg-warning shrink-0" />
                  )}
                </button>
              );
            })}
          </nav>
        </div>
      )}

      {/* Contextual Body per Category */}
      <div
        className={`flex-1 min-h-0 flex flex-col px-2.5 py-2.5 ${
          isMobile
            ? 'mt-2 border-t border-outline-variant overflow-y-auto'
            : 'overflow-hidden'
        }`}
      >
        {/* 1. KNOWLEDGE POOL SIDEBAR */}
        {section === 'pool' && (
          <div className="flex flex-col gap-3.5 overflow-y-auto pr-0.5">
            <div className="flex flex-col gap-0.5">
              {(
                [
                  {
                    id: 'dashboard' as PoolViewId,
                    label: 'Dashboard',
                    icon: LayoutDashboard,
                    badge: null,
                  },
                  {
                    id: 'sources' as PoolViewId,
                    label: 'Sources',
                    icon: Database,
                    badge: showSourcesCount ? String(sources.length) : null,
                  },
                  {
                    id: 'files' as PoolViewId,
                    label: 'Indexed Files',
                    icon: FileCode2,
                    badge: files.length > 0 ? String(files.length) : null,
                  },
                ] as const
              ).map((item) => {
                const Icon = item.icon;
                const active = poolView === item.id;
                return (
                  <button
                    key={item.id}
                    type="button"
                    {...makeDragProps(
                      enableDrag,
                      createShortcut('pool_view', item.id, item.label),
                      onShortcutDragStateChange,
                    )}
                    onClick={() => {
                      onNavigatePool(item.id, null);
                      maybeCloseMobile();
                    }}
                    className={`flex items-center justify-between px-2 py-1.5 rounded-sm text-xs transition-colors ${
                      enableDrag ? 'cursor-grab active:cursor-grabbing' : ''
                    } ${
                      active
                        ? 'bg-surface-container text-on-surface font-medium'
                        : 'text-on-surface-variant hover:bg-surface-container/60 hover:text-on-surface'
                    }`}
                  >
                    <span className="flex items-center gap-2 min-w-0">
                      <Icon
                        className={`w-3.5 h-3.5 shrink-0 ${
                          active ? 'text-primary' : 'opacity-75'
                        }`}
                      />
                      <span className="truncate">{item.label}</span>
                    </span>
                    {item.badge !== null && (
                      <span className="font-mono text-[11px] tabular-nums text-on-surface-variant">
                        {item.badge}
                      </span>
                    )}
                  </button>
                );
              })}
            </div>

            {(files.length > 0 || sources.length > 1) && (
              <div className="flex flex-col gap-0.5 pt-2.5 border-t border-outline-variant/80">
                <span className="px-2 py-1 font-label text-[11px] font-medium text-on-surface-variant">
                  Mounted Sources
                </span>
                {sources.map((src) => {
                  const active =
                    poolView === 'source_config' && selectedSourceId === src.id;
                  return (
                    <button
                      key={src.id}
                      type="button"
                      {...makeDragProps(
                        enableDrag,
                        createShortcut('source', src.id, src.name, src.path),
                        onShortcutDragStateChange,
                      )}
                      onClick={() => {
                        onNavigatePool('source_config', src.id);
                        maybeCloseMobile();
                      }}
                      className={`flex items-center justify-between gap-2 px-2 py-1.5 rounded-sm text-xs transition-colors ${
                        enableDrag ? 'cursor-grab active:cursor-grabbing' : ''
                      } ${
                        active
                          ? 'bg-surface-container text-primary font-medium'
                          : 'text-on-surface-variant hover:bg-surface-container/60 hover:text-on-surface'
                      }`}
                    >
                      <span className="flex items-center gap-2 min-w-0">
                        <span
                          className={`w-1.5 h-1.5 rounded-full shrink-0 ${
                            src.paused ? 'bg-warning' : 'bg-success'
                          }`}
                        />
                        <span className="truncate">{src.name}</span>
                      </span>
                      <span className="font-mono text-[11px] text-on-surface-variant tabular-nums shrink-0">
                        {src.file_count}
                      </span>
                    </button>
                  );
                })}
              </div>
            )}
          </div>
        )}

        {/* 2. WORKSPACE FILES SIDEBAR */}
        {section === 'explorer' && (
          <FileTreeNav
            files={files}
            mountedSourceIds={mountedSourceIds}
            selectedPath={editor.selectedPath}
            openTabs={editor.openTabs}
            inspectInfo={editor.inspectInfo}
            activeSheet={editor.activeSheet}
            activeTable={editor.activeTable}
            sidebarCollapsed={isMobile ? false : sidebarCollapsed}
            enableShortcutDrag={enableDrag}
            onShortcutDragStateChange={onShortcutDragStateChange}
            onSelect={(p) => {
              if (editor.openOrFocusTab(p)) maybeCloseMobile();
            }}
            onSelectSheet={(s) => {
              if (editor.selectScope(s, undefined)) {
                editor.requestEditorMode('table');
                maybeCloseMobile();
              }
            }}
            onSelectTable={(t) => {
              if (editor.selectScope(editor.activeSheet, t)) {
                editor.requestEditorMode('table');
                maybeCloseMobile();
              }
            }}
          />
        )}

        {/* 3. QUERY WORKBENCH SIDEBAR */}
        {section === 'query' && (
          <div
            className={`flex flex-col gap-3 ${
              isMobile ? '' : 'min-h-0 flex-1 overflow-hidden'
            }`}
          >
            <div
              className={`flex flex-col gap-0.5 pr-0.5 ${
                isMobile ? '' : 'shrink-0 max-h-52 overflow-y-auto'
              }`}
            >
              <div className="px-2 py-1 flex items-center justify-between">
                <span className="font-label text-[11px] font-medium text-on-surface-variant flex items-center gap-1.5">
                  <Bookmark className="w-3 h-3 text-secondary" />
                  <span>Saved Queries</span>
                </span>
                <span className="font-mono text-[11px] text-on-surface-variant tabular-nums">
                  {savedQueries.length}
                </span>
              </div>

              {savedQueries.length === 0 ? (
                <div className="mx-1 px-2.5 py-2.5 rounded-sm border border-dashed border-outline-variant/80 text-[11px] text-on-surface-variant leading-relaxed">
                  No saved queries yet. Write a query and click{' '}
                  <span className="text-on-surface font-medium">Save</span> in
                  the toolbar.
                </div>
              ) : (
                savedQueries.map((sq) => {
                  const active = activeSavedQueryId === sq.id;
                  const isRenaming = !readOnly && renamingQueryId === sq.id;
                  return (
                    <div
                      key={sq.id}
                      {...makeDragProps(
                        enableDrag && !isRenaming,
                        createShortcut(
                          'saved_query',
                          sq.id,
                          sq.name,
                          sq.lang.toUpperCase(),
                        ),
                        onShortcutDragStateChange,
                      )}
                      className={`group flex items-center justify-between gap-1 px-2 py-1.5 rounded-sm text-xs transition-colors ${
                        enableDrag && !isRenaming
                          ? 'cursor-grab active:cursor-grabbing'
                          : ''
                      } ${
                        active
                          ? 'bg-surface-container text-primary font-medium'
                          : 'text-on-surface-variant hover:bg-surface-container/60 hover:text-on-surface'
                      }`}
                    >
                      {isRenaming ? (
                        <div className="flex items-center gap-1 flex-1 min-w-0">
                          <input
                            type="text"
                            autoFocus
                            value={renameQueryDraft}
                            onChange={(e) =>
                              setRenameQueryDraft(e.target.value)
                            }
                            onKeyDown={(e) => {
                              if (e.key === 'Enter') void commitRename(sq.id);
                              if (e.key === 'Escape') {
                                e.stopPropagation();
                                setRenamingQueryId(null);
                              }
                            }}
                            className="flex-1 min-w-0 px-1.5 py-0.5 rounded-xs bg-surface border border-primary text-xs text-on-surface focus:outline-none"
                          />
                          <button
                            type="button"
                            aria-label="Confirm rename"
                            onClick={() => void commitRename(sq.id)}
                            className="p-1 text-success hover:bg-surface-container-high rounded-xs"
                          >
                            <Check className="w-3 h-3" />
                          </button>
                        </div>
                      ) : (
                        <>
                          <button
                            type="button"
                            onClick={() => {
                              onLoadSavedQuery(sq);
                              maybeCloseMobile();
                            }}
                            title={sq.description || sq.expr}
                            className="flex-1 min-w-0 text-left truncate"
                          >
                            {sq.name}
                          </button>
                          <span className="font-mono text-[9.5px] uppercase text-on-surface-variant/80 shrink-0">
                            {sq.lang}
                          </span>
                          {!readOnly && (
                            <div className="flex items-center gap-0.5 opacity-80 md:opacity-0 md:group-hover:opacity-100 focus-within:opacity-100 transition-opacity shrink-0">
                              <button
                                type="button"
                                title="Rename query"
                                aria-label={`Rename ${sq.name}`}
                                onClick={() => {
                                  setRenamingQueryId(sq.id);
                                  setRenameQueryDraft(sq.name);
                                }}
                                className="min-w-[28px] min-h-[28px] md:min-w-0 md:min-h-0 p-1 md:p-0.5 rounded-xs text-on-surface-variant hover:text-primary flex items-center justify-center"
                              >
                                <Pencil className="w-3 h-3" />
                              </button>
                              <ConfirmButton
                                title="Delete saved query"
                                ariaLabel={`Delete ${sq.name}`}
                                confirmLabel="Del?"
                                onConfirm={async () => {
                                  const ok = await removeSavedQuery(sq.id);
                                  if (ok) onDeletedSavedQuery(sq.id);
                                }}
                                className="min-w-[28px] min-h-[28px] md:min-w-0 md:min-h-0 p-1 md:p-0.5 rounded-xs text-on-surface-variant hover:text-error flex items-center justify-center"
                                confirmClassName="px-1.5 py-0.5 rounded-xs bg-error text-on-error text-[10px] font-semibold"
                              >
                                <Trash2 className="w-3 h-3" />
                              </ConfirmButton>
                            </div>
                          )}
                        </>
                      )}
                    </div>
                  );
                })
              )}
            </div>

            {/* Workspace Files (clicking opens Preview Drawer — NEVER overwrites query!) */}
            <div
              className={`flex flex-col gap-0.5 pt-2.5 border-t border-outline-variant/80 pr-0.5 ${
                isMobile ? '' : 'min-h-0 flex-1 overflow-y-auto'
              }`}
            >
              <div className="px-2 py-1 flex items-center justify-between">
                <span className="font-label text-[11px] font-medium text-on-surface-variant">
                  Workspace Files
                </span>
                <span className="font-mono text-[10px] text-on-surface-variant/80">
                  {files.length > 0 ? 'preview' : '0'}
                </span>
              </div>
              {files.length === 0 ? (
                <div className="mx-1 px-2.5 py-2.5 rounded-sm border border-dashed border-outline-variant/80 text-[11px] text-on-surface-variant">
                  No indexed files yet. Mount a folder or add files to query
                  them.
                </div>
              ) : (
                files.map((f) => {
                  const isPreviewing = queryPreviewPath === f.path;
                  const isBound = queryInputPath === f.path;
                  const basename = f.path.split('/').pop() ?? f.path;
                  return (
                    <button
                      key={f.path}
                      type="button"
                      {...makeDragProps(
                        enableDrag,
                        createShortcut('file', f.path, basename, f.path),
                        onShortcutDragStateChange,
                      )}
                      onClick={() => {
                        onToggleQueryPreview(f.path);
                        maybeCloseMobile();
                      }}
                      title={`Preview ${f.path}`}
                      className={`w-full flex items-center justify-between gap-1.5 px-2 py-1.5 rounded-sm text-left transition-colors ${
                        enableDrag ? 'cursor-grab active:cursor-grabbing' : ''
                      } ${
                        isPreviewing
                          ? 'bg-surface-container text-primary font-medium'
                          : 'text-on-surface-variant hover:bg-surface-container/60 hover:text-on-surface'
                      }`}
                    >
                      <span className="flex items-center gap-1.5 min-w-0">
                        <span
                          className="w-1.5 h-1.5 rounded-full shrink-0"
                          style={{ backgroundColor: formatDotColor(f.format) }}
                        />
                        <span className="font-mono text-mono-sm truncate">
                          {f.path}
                        </span>
                      </span>
                      <span className="flex items-center gap-1 shrink-0">
                        {isBound && (
                          <span className="font-mono text-[9px] text-secondary">
                            in
                          </span>
                        )}
                        <span className="font-mono text-[9.5px] uppercase text-on-surface-variant/80">
                          {formatLabel(f.format)}
                        </span>
                      </span>
                    </button>
                  );
                })
              )}
            </div>
          </div>
        )}

        {/* 4. SCHEMAS SIDEBAR */}
        {section === 'schema' && (
          <div
            className={`flex flex-col gap-3 ${
              isMobile ? '' : 'min-h-0 flex-1 overflow-hidden'
            }`}
          >
            {/* Compact draggable Schema Mode links */}
            <div className="flex flex-col gap-0.5 shrink-0">
              {SCHEMA_MODES.map((m) => {
                const Icon = m.icon;
                const active = schemaMode === m.id;
                return (
                  <button
                    key={m.id}
                    type="button"
                    {...makeDragProps(
                      enableDrag,
                      createShortcut('schema_mode', m.id, m.label),
                      onShortcutDragStateChange,
                    )}
                    onClick={() => {
                      onSetSchemaMode(m.id);
                      maybeCloseMobile();
                    }}
                    className={`flex items-center gap-2 px-2 py-1.5 rounded-sm text-xs transition-colors ${
                      enableDrag ? 'cursor-grab active:cursor-grabbing' : ''
                    } ${
                      active
                        ? 'bg-surface-container text-on-surface font-medium'
                        : 'text-on-surface-variant hover:bg-surface-container/60 hover:text-on-surface'
                    }`}
                  >
                    <Icon
                      className={`w-3.5 h-3.5 shrink-0 ${
                        active ? 'text-primary' : 'opacity-75'
                      }`}
                    />
                    <span className="truncate">{m.label}</span>
                  </button>
                );
              })}
            </div>

            <div
              className={`flex flex-col gap-0.5 pt-2.5 border-t border-outline-variant/80 pr-0.5 ${
                isMobile ? '' : 'shrink-0 max-h-40 overflow-y-auto'
              }`}
            >
              <div className="px-2 py-1 flex items-center justify-between">
                <span className="font-label text-[11px] font-medium text-on-surface-variant">
                  Schema Files
                </span>
                <span className="font-mono text-[11px] text-on-surface-variant tabular-nums">
                  {schemaFiles.length}
                </span>
              </div>
              {schemaFiles.length === 0 ? (
                <div className="mx-1 px-2.5 py-2 rounded-sm border border-dashed border-outline-variant/80 text-[11px] text-on-surface-variant">
                  No <code className="font-mono">*schema*</code> files yet. Use
                  Infer to create one.
                </div>
              ) : (
                schemaFiles.map((f) => {
                  const active = selectedSchemaPath === f.path;
                  const basename = f.path.split('/').pop() ?? f.path;
                  return (
                    <button
                      key={f.path}
                      type="button"
                      {...makeDragProps(
                        enableDrag,
                        createShortcut('file', f.path, basename, f.path),
                        onShortcutDragStateChange,
                      )}
                      onClick={() => {
                        onSetSchemaMode('validate');
                        onSelectSchemaFile(active ? '' : f.path);
                        maybeCloseMobile();
                      }}
                      title={f.path}
                      className={`w-full flex items-center justify-between gap-2 px-2 py-1.5 rounded-sm text-left transition-colors ${
                        enableDrag ? 'cursor-grab active:cursor-grabbing' : ''
                      } ${
                        active
                          ? 'bg-surface-container text-secondary font-medium'
                          : 'text-on-surface-variant hover:bg-surface-container/60 hover:text-on-surface'
                      }`}
                    >
                      <span className="font-mono text-mono-sm truncate">
                        {f.path}
                      </span>
                    </button>
                  );
                })
              )}
            </div>

            <div
              className={`flex flex-col gap-0.5 pt-2.5 border-t border-outline-variant/80 pr-0.5 ${
                isMobile ? '' : 'min-h-0 flex-1 overflow-y-auto'
              }`}
            >
              <div className="px-2 py-1 flex items-center justify-between">
                <span className="font-label text-[11px] font-medium text-on-surface-variant">
                  Workspace Files
                </span>
                <span className="font-mono text-[11px] text-on-surface-variant tabular-nums">
                  {files.length}
                </span>
              </div>
              {files.length === 0 ? (
                <div className="mx-1 px-2.5 py-2 rounded-sm border border-dashed border-outline-variant/80 text-[11px] text-on-surface-variant">
                  No indexed files yet. Mount a folder or add files to validate
                  or infer schemas.
                </div>
              ) : (
                files.map((f) => {
                  const active = f.path === editor.selectedPath;
                  const basename = f.path.split('/').pop() ?? f.path;
                  return (
                    <button
                      key={f.path}
                      type="button"
                      {...makeDragProps(
                        enableDrag,
                        createShortcut('file', f.path, basename, f.path),
                        onShortcutDragStateChange,
                      )}
                      onClick={() => {
                        if (editor.openOrFocusTab(f.path)) maybeCloseMobile();
                      }}
                      title={f.path}
                      className={`w-full flex items-center justify-between gap-2 px-2 py-1.5 rounded-sm text-left transition-colors ${
                        enableDrag ? 'cursor-grab active:cursor-grabbing' : ''
                      } ${
                        active
                          ? 'bg-surface-container text-primary font-medium'
                          : 'text-on-surface-variant hover:bg-surface-container/60 hover:text-on-surface'
                      }`}
                    >
                      <span className="flex items-center gap-1.5 min-w-0">
                        <span
                          className="w-1.5 h-1.5 rounded-full shrink-0"
                          style={{ backgroundColor: formatDotColor(f.format) }}
                        />
                        <span className="font-mono text-mono-sm truncate">
                          {f.path}
                        </span>
                      </span>
                      <span className="font-mono text-[9.5px] uppercase text-on-surface-variant/80 shrink-0">
                        {formatLabel(f.format)}
                      </span>
                    </button>
                  );
                })
              )}
            </div>
          </div>
        )}

        {/* 5. MCP SIDEBAR */}
        {section === 'mcp' && (
          <McpSidebarLinks
            mcpSubView={mcpSubView}
            enabledToolsCount={enabledToolsCount}
            enableDrag={enableDrag}
            onSelect={(sub) => {
              onSelectMcpSubView(sub);
              maybeCloseMobile();
            }}
            onShortcutDragStateChange={onShortcutDragStateChange}
          />
        )}
      </div>
    </div>
  );
}
