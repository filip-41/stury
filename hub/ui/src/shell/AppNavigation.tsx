import { useState, type DragEvent, type ReactNode } from 'react';
import {
  Activity,
  Bookmark,
  Database,
  FileCode2,
  FileSpreadsheet,
  Folder,
  GitCompare,
  LayoutDashboard,
  Lock,
  Menu,
  PanelLeftClose,
  PanelLeftOpen,
  Plus,
  Radio,
  Search,
  ShieldCheck,
  Wand2,
  X,
} from 'lucide-react';
import type { SchemaValidationStatus } from '../components/SchemaView';
import { SECTIONS, type NavSection } from './sections';
import {
  SHORTCUT_MIME,
  SHORTCUT_REORDER_MIME,
  parseShortcutDrag,
  shortcutTooltip,
  type PinnedShortcut,
} from './shortcuts';

function ShortcutIcon({ shortcut }: { shortcut: PinnedShortcut }) {
  const cls = 'w-[16px] h-[16px]';
  switch (shortcut.kind) {
    case 'pool_view':
      if (shortcut.target === 'sources') return <Database className={cls} />;
      if (shortcut.target === 'files') return <FileCode2 className={cls} />;
      return <LayoutDashboard className={cls} />;
    case 'source':
      return <Folder className={cls} />;
    case 'mcp_view':
      return shortcut.target === 'activity' ? (
        <Activity className={cls} />
      ) : (
        <Radio className={cls} />
      );
    case 'schema_mode':
      if (shortcut.target === 'infer') return <Wand2 className={cls} />;
      if (shortcut.target === 'diff') return <GitCompare className={cls} />;
      return <ShieldCheck className={cls} />;
    case 'saved_query':
      return <Bookmark className={cls} />;
    case 'file': {
      const lower = shortcut.target.toLowerCase();
      if (
        lower.endsWith('.xlsx') ||
        lower.endsWith('.xlsm') ||
        lower.endsWith('.ods') ||
        lower.endsWith('.csv') ||
        lower.endsWith('.tsv')
      ) {
        return <FileSpreadsheet className={cls} />;
      }
      return <FileCode2 className={cls} />;
    }
  }
}

function hasShortcutPayload(e: DragEvent): boolean {
  const types = Array.from(e.dataTransfer.types);
  return types.includes(SHORTCUT_MIME);
}

function hasReorderPayload(e: DragEvent): boolean {
  const types = Array.from(e.dataTransfer.types);
  return types.includes(SHORTCUT_REORDER_MIME);
}

export function DesktopIconRail({
  section,
  stagedCount,
  statusNode,
  shortcuts,
  isDraggingShortcut,
  isShortcutActive,
  onGoHome,
  onSelectSection,
  onActivateShortcut,
  onPinShortcut,
  onUnpinShortcut,
  onReorderShortcut,
}: {
  section: NavSection;
  stagedCount: number;
  statusNode?: ReactNode;
  shortcuts: PinnedShortcut[];
  isDraggingShortcut: boolean;
  isShortcutActive: (shortcut: PinnedShortcut) => boolean;
  onGoHome: () => void;
  onSelectSection: (sec: NavSection) => void;
  onActivateShortcut: (shortcut: PinnedShortcut) => void;
  onPinShortcut: (shortcut: PinnedShortcut) => void;
  onUnpinShortcut: (id: string) => void;
  onReorderShortcut: (fromId: string, toId: string) => void;
}) {
  const [railDragOver, setRailDragOver] = useState(false);
  const [reorderOverId, setReorderOverId] = useState<string | null>(null);

  const activeIdx = Math.max(
    0,
    SECTIONS.findIndex((s) => s.id === section),
  );

  const showShortcutArea =
    shortcuts.length > 0 || isDraggingShortcut || railDragOver;

  const handleRailDragOver = (e: DragEvent) => {
    if (hasShortcutPayload(e)) {
      e.preventDefault();
      e.dataTransfer.dropEffect = 'copy';
      if (!railDragOver) setRailDragOver(true);
    } else if (hasReorderPayload(e)) {
      e.preventDefault();
      e.dataTransfer.dropEffect = 'move';
    }
  };

  const handleRailDragLeave = (e: DragEvent) => {
    const next = e.relatedTarget as Node | null;
    if (next && e.currentTarget.contains(next)) return;
    setRailDragOver(false);
    setReorderOverId(null);
  };

  const handleRailDrop = (e: DragEvent) => {
    setRailDragOver(false);
    setReorderOverId(null);
    if (hasShortcutPayload(e)) {
      e.preventDefault();
      const parsed = parseShortcutDrag(e.dataTransfer);
      if (parsed) onPinShortcut(parsed);
    } else if (hasReorderPayload(e) && shortcuts.length > 0) {
      e.preventDefault();
      const fromId = e.dataTransfer.getData(SHORTCUT_REORDER_MIME);
      const lastId = shortcuts[shortcuts.length - 1]?.id;
      if (fromId && lastId && fromId !== lastId) {
        onReorderShortcut(fromId, lastId);
      }
    }
  };

  return (
    <aside
      aria-label="Main navigation"
      onDragOver={handleRailDragOver}
      onDragLeave={handleRailDragLeave}
      onDrop={handleRailDrop}
      className="hidden md:flex w-[52px] shrink-0 flex-col items-center justify-between pb-3 bg-surface-container-low border-r border-outline-variant select-none"
    >
      <div className="w-full flex flex-col items-center min-h-0 flex-1 overflow-hidden">
        {/* Top brand slot aligned strictly to h-11 (44px) hairline — bare crisp mark */}
        <div className="h-11 w-full flex items-center justify-center border-b border-outline-variant shrink-0">
          <button
            type="button"
            title="stury-hub — Dashboard"
            onClick={onGoHome}
            className="btn-press w-8 h-8 rounded-sm hover:bg-surface-container/60 flex items-center justify-center transition-colors"
          >
            <img
              src="/icon.png"
              alt="stury"
              className="w-[18px] h-[18px] object-contain"
            />
          </button>
        </div>

        {/* Core 5 navigation icons with single persistent gliding cyan indicator bar */}
        <nav className="relative mt-2.5 flex flex-col items-center gap-1.5 shrink-0">
          <span
            aria-hidden="true"
            style={{
              transform: `translate3d(0, calc(${activeIdx} * 2.625rem), 0)`,
            }}
            className="pointer-events-none absolute left-0 top-1.5 h-6 w-[2px] rounded-r-full bg-primary shadow-[0_0_8px_rgba(4,242,246,0.55)] transition-transform duration-200 ease-[cubic-bezier(0.16,1,0.3,1)] z-10"
          />
          {SECTIONS.map((item) => {
            const Icon = item.icon;
            const active = section === item.id;
            return (
              <button
                key={item.id}
                type="button"
                title={item.label}
                aria-label={item.label}
                aria-current={active ? 'page' : undefined}
                onClick={() => onSelectSection(item.id)}
                className={`relative w-9 h-9 rounded-sm flex items-center justify-center transition-colors duration-150 ${
                  active
                    ? 'bg-surface-container text-primary'
                    : 'text-on-surface-variant hover:bg-surface-container/70 hover:text-on-surface'
                }`}
              >
                <Icon className="w-[18px] h-[18px]" aria-hidden="true" />
                {item.id === 'explorer' && stagedCount > 0 && (
                  <span
                    title={`${stagedCount} pending change(s)`}
                    className="absolute top-1.5 right-1.5 w-1.5 h-1.5 rounded-full bg-warning"
                  />
                )}
              </button>
            );
          })}
        </nav>

        {/* Pinned Shortcuts + Drag Drop Zone */}
        {showShortcutArea && (
          <>
            <div className="w-6 h-px bg-outline-variant/80 my-2.5 shrink-0" />
            <div
              aria-label="Pinned shortcuts"
              className="w-full flex-1 min-h-0 overflow-y-auto no-scrollbar flex flex-col items-center gap-1.5 py-0.5"
            >
              {shortcuts.map((sc) => {
                const active = isShortcutActive(sc);
                const isDropTarget = reorderOverId === sc.id;
                return (
                  <div
                    key={sc.id}
                    draggable
                    onDragStart={(e) => {
                      e.dataTransfer.effectAllowed = 'move';
                      e.dataTransfer.setData(SHORTCUT_REORDER_MIME, sc.id);
                      e.dataTransfer.setData('text/plain', sc.label);
                    }}
                    onDragOver={(e) => {
                      if (hasReorderPayload(e)) {
                        e.preventDefault();
                        e.stopPropagation();
                        e.dataTransfer.dropEffect = 'move';
                        if (reorderOverId !== sc.id) setReorderOverId(sc.id);
                      }
                    }}
                    onDragLeave={(e) => {
                      const next = e.relatedTarget as Node | null;
                      if (next && e.currentTarget.contains(next)) return;
                      if (reorderOverId === sc.id) setReorderOverId(null);
                    }}
                    onDrop={(e) => {
                      if (hasReorderPayload(e)) {
                        e.preventDefault();
                        e.stopPropagation();
                        const fromId = e.dataTransfer.getData(
                          SHORTCUT_REORDER_MIME,
                        );
                        setReorderOverId(null);
                        if (fromId && fromId !== sc.id) {
                          onReorderShortcut(fromId, sc.id);
                        }
                      }
                    }}
                    onDragEnd={() => setReorderOverId(null)}
                    className={`group relative flex items-center justify-center ${
                      isDropTarget
                        ? 'before:content-[""] before:absolute before:-top-1 before:left-1 before:right-1 before:h-0.5 before:rounded-full before:bg-primary'
                        : ''
                    }`}
                  >
                    <button
                      type="button"
                      title={shortcutTooltip(sc)}
                      aria-label={sc.label}
                      onClick={() => onActivateShortcut(sc)}
                      onContextMenu={(e) => {
                        e.preventDefault();
                        onUnpinShortcut(sc.id);
                      }}
                      className={`w-9 h-9 rounded-sm flex items-center justify-center transition-colors duration-150 ${
                        active
                          ? 'bg-surface-container text-primary ring-1 ring-primary/35'
                          : 'text-on-surface-variant hover:bg-surface-container/70 hover:text-on-surface'
                      }`}
                    >
                      <ShortcutIcon shortcut={sc} />
                    </button>
                    <button
                      type="button"
                      title={`Unpin ${sc.label}`}
                      aria-label={`Unpin ${sc.label}`}
                      onClick={(e) => {
                        e.stopPropagation();
                        onUnpinShortcut(sc.id);
                      }}
                      className="opacity-0 group-hover:opacity-100 focus:opacity-100 transition-opacity absolute -top-1 -right-1 w-3.5 h-3.5 rounded-full bg-surface-container-highest border border-outline text-on-surface-variant hover:text-on-surface hover:border-primary/60 flex items-center justify-center"
                    >
                      <X className="w-2.5 h-2.5" />
                    </button>
                  </div>
                );
              })}

              {(isDraggingShortcut || railDragOver) && (
                <div
                  title="Drop to pin shortcut"
                  className={`w-9 h-9 rounded-sm border border-dashed flex items-center justify-center transition-all shrink-0 animate-rail-drop ${
                    railDragOver
                      ? 'border-primary bg-primary/15 text-primary scale-105'
                      : 'border-primary/60 bg-primary/8 text-primary/80'
                  }`}
                >
                  <Plus className="w-3.5 h-3.5" />
                </div>
              )}
            </div>
          </>
        )}
      </div>

      <div className="flex flex-col items-center pt-2 shrink-0">{statusNode}</div>
    </aside>
  );
}

export function TopHeaderBar({
  section,
  workspaceName,
  readOnly,
  breadcrumbTail,
  sidebarCollapsed,
  schemaStatus,
  mobileStatusNode,
  onOpenMobileMenu,
  onToggleSidebar,
  onRootCrumbClick,
  onOpenQuickCmd,
}: {
  section: NavSection;
  workspaceName: string;
  readOnly: boolean;
  breadcrumbTail: string;
  sidebarCollapsed: boolean;
  schemaStatus: SchemaValidationStatus;
  mobileStatusNode?: ReactNode;
  onOpenMobileMenu: () => void;
  onToggleSidebar: () => void;
  onRootCrumbClick: () => void;
  onOpenQuickCmd: () => void;
}) {
  return (
    <header className="h-11 shrink-0 bg-surface border-b border-outline-variant px-3 md:px-5 flex items-center justify-between gap-3">
      <div className="flex items-center gap-2 min-w-0">
        <button
          type="button"
          aria-label="Open menu"
          onClick={onOpenMobileMenu}
          className="md:hidden min-w-[32px] min-h-[32px] p-1.5 -ml-1 rounded-sm text-on-surface-variant hover:text-on-surface hover:bg-surface-container flex items-center justify-center"
        >
          <Menu className="w-4 h-4" />
        </button>

        <button
          type="button"
          title={sidebarCollapsed ? 'Expand sidebar' : 'Collapse sidebar'}
          aria-label={sidebarCollapsed ? 'Expand sidebar' : 'Collapse sidebar'}
          onClick={onToggleSidebar}
          className="hidden md:inline-flex p-1.5 -ml-1 rounded-sm text-on-surface-variant hover:text-on-surface hover:bg-surface-container transition-colors shrink-0"
        >
          {sidebarCollapsed ? (
            <PanelLeftOpen className="w-4 h-4" />
          ) : (
            <PanelLeftClose className="w-4 h-4" />
          )}
        </button>

        <nav
          aria-label="Breadcrumb"
          className="flex items-center gap-1.5 min-w-0 text-xs"
        >
          <button
            type="button"
            title="Go to Dashboard"
            onClick={onRootCrumbClick}
            className="hidden sm:inline-flex items-center gap-1.5 font-mono text-on-surface-variant hover:text-on-surface transition-colors shrink-0"
          >
            <span>{workspaceName}</span>
          </button>
          {readOnly && (
            <span
              title="Read-only workspace"
              aria-label="Read-only workspace"
              className="hidden sm:inline-flex items-center text-warning/90 shrink-0"
            >
              <Lock className="w-3 h-3" />
            </span>
          )}
          <span
            className="hidden sm:inline text-outline shrink-0"
            aria-hidden="true"
          >
            ›
          </span>
          <span
            className={`truncate font-medium ${
              section === 'explorer' ? 'font-mono' : ''
            } text-on-surface`}
          >
            {breadcrumbTail}
          </span>
        </nav>
      </div>

      <div className="flex items-center gap-2.5 shrink-0">
        {mobileStatusNode && (
          <div className="md:hidden flex items-center">{mobileStatusNode}</div>
        )}
        {section === 'schema' && schemaStatus.state !== 'idle' && (
          <span className="inline-flex items-center gap-1.5 font-mono text-xs text-on-surface-variant">
            <span
              className={`w-1.5 h-1.5 rounded-full ${
                schemaStatus.state === 'valid' ? 'bg-success' : 'bg-error'
              }`}
            />
            <span
              className={
                schemaStatus.state === 'valid'
                  ? 'text-on-surface'
                  : 'text-error'
              }
            >
              {schemaStatus.state === 'valid'
                ? 'Valid'
                : `${schemaStatus.errorCount ?? 0} errors`}
            </span>
          </span>
        )}

        {/* Generous Linear-style Search Bar */}
        <button
          type="button"
          onClick={onOpenQuickCmd}
          aria-label="Search files, symbols, commands"
          className="btn-press inline-flex items-center justify-center sm:justify-between gap-2 p-1.5 sm:px-2.5 sm:py-1.5 sm:w-56 md:w-72 lg:w-80 rounded-sm bg-surface-container-low/80 border border-outline-variant text-xs text-on-surface-variant hover:text-on-surface hover:border-outline transition-colors"
        >
          <span className="inline-flex items-center gap-2 min-w-0">
            <Search className="w-3.5 h-3.5 shrink-0" />
            <span className="hidden sm:inline truncate text-[12px] text-on-surface-variant/85">
              Search files, symbols, commands...
            </span>
          </span>
          <kbd className="hidden sm:inline-block shrink-0 font-mono text-[10px] leading-none px-1.5 py-0.5 rounded-xs bg-surface text-on-surface-variant border border-outline-variant">
            ⌘K
          </kbd>
        </button>
      </div>
    </header>
  );
}
