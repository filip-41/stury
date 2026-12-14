import { useEffect, useMemo, useRef, useState } from 'react';
import {
  Activity,
  Columns3,
  FileCode2,
  FileSpreadsheet,
  FolderOpen,
  Hash,
  Network,
  Radio,
  Search,
  Table2,
  Terminal,
  Workflow,
  X,
} from 'lucide-react';
import type {
  FileEntry,
  InspectInfo,
  SearchResultItem,
  SourceInfo,
} from '../types';
import { formatBytes, searchIndex } from '../api';
import { formatLabel } from '../formats';
import type { NavSection } from '../shell/sections';
import type { PoolViewId } from './KnowledgePoolView';
import type { McpSubView } from './McpView';
import { useActivity } from '../state/ActivityContext';
import { useEditor } from '../state/EditorContext';
import { useHub } from '../state/HubContext';
import { Modal } from './ui/Modal';

export type { NavSection };

export interface CommandAction {
  id: string;
  group: 'Sections' | 'Sources' | 'Files' | 'Workbook' | 'Symbols';
  label: string;
  meta?: string;
  icon:
    | 'pool'
    | 'mcp'
    | 'activity'
    | 'explorer'
    | 'query'
    | 'schema'
    | 'file'
    | 'sheet'
    | 'table'
    | 'column'
    | 'key';
  onSelect: () => void;
}

interface QuickCommandModalProps {
  open: boolean;
  files: FileEntry[];
  sources: SourceInfo[];
  activeFile: FileEntry | null;
  inspectInfo: InspectInfo | null;
  enabledToolsCount: number;
  activityCount: number;
  onClose: () => void;
  onJumpSection: (section: NavSection) => void;
  onJumpPoolView: (view: PoolViewId, sourceId?: string | null) => void;
  onJumpMcpView: (sub: McpSubView) => void;
  onOpenFile: (path: string) => void;
  onOpenFileAtScope: (path: string, sheet?: string, table?: string) => void;
  onJumpSheet: (sheet: string) => void;
  onJumpTable: (table: string) => void;
}

export function QuickCommandModal({
  open,
  files,
  sources,
  activeFile,
  inspectInfo,
  enabledToolsCount,
  activityCount,
  onClose,
  onJumpSection,
  onJumpPoolView,
  onJumpMcpView,
  onOpenFile,
  onOpenFileAtScope,
  onJumpSheet,
  onJumpTable,
}: QuickCommandModalProps) {
  const [query, setQuery] = useState('');
  const [selectedIdx, setSelectedIdx] = useState(0);
  const [remoteState, setRemoteState] = useState<{
    query: string;
    results: SearchResultItem[];
  }>({ query: '', results: [] });
  const inputRef = useRef<HTMLInputElement | null>(null);
  const itemRefs = useRef<Map<number, HTMLButtonElement>>(new Map());

  useEffect(() => {
    if (!open) return;
    setQuery('');
    setSelectedIdx(0);
    setRemoteState({ query: '', results: [] });
    window.requestAnimationFrame(() => inputRef.current?.focus());
  }, [open]);

  useEffect(() => {
    if (!open) return;
    const trimmed = query.trim();
    if (!trimmed) {
      setRemoteState({ query: '', results: [] });
      return;
    }
    const ctrl = new AbortController();
    const timer = window.setTimeout(() => {
      searchIndex(trimmed, 24, ctrl.signal)
        .then((res) => {
          if (!ctrl.signal.aborted) {
            setRemoteState({ query: trimmed, results: res });
          }
        })
        .catch(() => {
          if (!ctrl.signal.aborted) {
            setRemoteState({ query: trimmed, results: [] });
          }
        });
    }, 80);
    return () => {
      ctrl.abort();
      window.clearTimeout(timer);
    };
  }, [open, query]);

  const remoteResults =
    remoteState.query === query.trim() ? remoteState.results : [];

  const items = useMemo<CommandAction[]>(() => {
    const sections: CommandAction[] = [
      {
        id: 'nav:pool-dashboard',
        group: 'Sections',
        label: 'Knowledge Pool — Dashboard',
        meta: 'Overview',
        icon: 'pool',
        onSelect: () => {
          onJumpSection('pool');
          onJumpPoolView('dashboard', null);
        },
      },
      {
        id: 'nav:pool-sources',
        group: 'Sections',
        label: 'Knowledge Pool — Sources',
        meta: `${sources.length} mounted`,
        icon: 'pool',
        onSelect: () => {
          onJumpSection('pool');
          onJumpPoolView('sources', null);
        },
      },
      {
        id: 'nav:pool-files',
        group: 'Sections',
        label: 'Knowledge Pool — Indexed Files',
        meta: `${files.length} files`,
        icon: 'pool',
        onSelect: () => {
          onJumpSection('pool');
          onJumpPoolView('files', null);
        },
      },
      {
        id: 'nav:explorer',
        group: 'Sections',
        label: 'Workspace Files',
        meta: 'Native · Table · Preview · Convert',
        icon: 'explorer',
        onSelect: () => onJumpSection('explorer'),
      },
      {
        id: 'nav:query',
        group: 'Sections',
        label: 'Query Workbench',
        meta: 'SQL · jq · JSONPath · XPath · CSS',
        icon: 'query',
        onSelect: () => onJumpSection('query'),
      },
      {
        id: 'nav:schema',
        group: 'Sections',
        label: 'Schemas',
        meta: 'Validate · Infer · Diff',
        icon: 'schema',
        onSelect: () => onJumpSection('schema'),
      },
      {
        id: 'nav:mcp-gateway',
        group: 'Sections',
        label: 'MCP — Gateway & Tools',
        meta: `${enabledToolsCount} tools`,
        icon: 'mcp',
        onSelect: () => {
          onJumpSection('mcp');
          onJumpMcpView('gateway');
        },
      },
      {
        id: 'nav:mcp-activity',
        group: 'Sections',
        label: 'MCP — Agent Activity',
        meta: `${activityCount} events`,
        icon: 'activity',
        onSelect: () => {
          onJumpSection('mcp');
          onJumpMcpView('activity');
        },
      },
    ];

    const q = query.trim().toLowerCase();
    if (!q) {
      const list = [...sections];
      if (activeFile && inspectInfo?.sheets) {
        for (const sh of inspectInfo.sheets) {
          list.push({
            id: `sheet:${sh.name}`,
            group: 'Workbook',
            label: `${activeFile.path} › ${sh.name}`,
            meta: `Sheet · ${sh.row_count} rows`,
            icon: 'sheet',
            onSelect: () => onJumpSheet(sh.name),
          });
          for (const tbl of sh.tables ?? []) {
            list.push({
              id: `table:${tbl.name}`,
              group: 'Workbook',
              label: `${activeFile.path} › ${tbl.display_name ?? tbl.name}`,
              meta: `Table · ${tbl.ref}`,
              icon: 'table',
              onSelect: () => onJumpTable(tbl.name),
            });
          }
        }
      }
      for (const f of files) {
        list.push({
          id: `file:${f.path}`,
          group: 'Files',
          label: f.path,
          meta: `${formatLabel(f.format)} · ${formatBytes(f.size)}`,
          icon: 'file',
          onSelect: () => onOpenFile(f.path),
        });
      }
      return list.slice(0, 16);
    }

    const out: CommandAction[] = [];
    const seen = new Set<string>();

    for (const hit of remoteResults) {
      const key =
        hit.kind === 'file'
          ? `file:${hit.path}`
          : `${hit.kind}:${hit.path}:${hit.sheet ?? ''}:${hit.table ?? ''}:${hit.name}`;
      if (seen.has(key)) continue;
      seen.add(key);

      if (hit.kind === 'file') {
        out.push({
          id: `search:${key}`,
          group: 'Files',
          label: hit.path,
          meta: formatLabel(hit.format),
          icon: 'file',
          onSelect: () => onOpenFileAtScope(hit.path),
        });
      } else if (hit.kind === 'sheet') {
        out.push({
          id: `search:${key}`,
          group: 'Symbols',
          label: `${hit.path} › ${hit.name}`,
          meta: 'Sheet',
          icon: 'sheet',
          onSelect: () => onOpenFileAtScope(hit.path, hit.sheet ?? hit.name),
        });
      } else if (hit.kind === 'table') {
        out.push({
          id: `search:${key}`,
          group: 'Symbols',
          label: `${hit.path} › ${hit.name}`,
          meta: 'Table',
          icon: 'table',
          onSelect: () =>
            onOpenFileAtScope(
              hit.path,
              hit.sheet ?? undefined,
              hit.table ?? hit.name,
            ),
        });
      } else if (hit.kind === 'column') {
        out.push({
          id: `search:${key}`,
          group: 'Symbols',
          label: `${hit.name} — ${hit.path}`,
          meta: hit.sheet ? `Column · ${hit.sheet}` : 'Column',
          icon: 'column',
          onSelect: () => onOpenFileAtScope(hit.path, hit.sheet ?? undefined),
        });
      } else {
        out.push({
          id: `search:${key}`,
          group: 'Symbols',
          label: `${hit.name} — ${hit.path}`,
          meta: `Key · ${formatLabel(hit.format)}`,
          icon: 'key',
          onSelect: () => onOpenFileAtScope(hit.path),
        });
      }
    }

    for (const f of files) {
      const key = `file:${f.path}`;
      if (seen.has(key)) continue;
      if (
        f.path.toLowerCase().includes(q) ||
        f.format.toLowerCase().includes(q)
      ) {
        seen.add(key);
        out.push({
          id: `file:${f.path}`,
          group: 'Files',
          label: f.path,
          meta: `${formatLabel(f.format)} · ${formatBytes(f.size)}`,
          icon: 'file',
          onSelect: () => onOpenFile(f.path),
        });
      }
    }

    for (const src of sources) {
      if (
        src.name.toLowerCase().includes(q) ||
        src.id.toLowerCase().includes(q)
      ) {
        out.push({
          id: `src:${src.id}`,
          group: 'Sources',
          label: `Source Settings — ${src.name}`,
          meta: `${src.file_count} files`,
          icon: 'pool',
          onSelect: () => {
            onJumpSection('pool');
            onJumpPoolView('source_config', src.id);
          },
        });
      }
    }

    for (const s of sections) {
      if (
        s.label.toLowerCase().includes(q) ||
        (s.meta?.toLowerCase().includes(q) ?? false)
      ) {
        out.push(s);
      }
    }

    return out.slice(0, 18);
  }, [
    files,
    sources,
    activeFile,
    inspectInfo,
    enabledToolsCount,
    activityCount,
    query,
    remoteResults,
    onJumpSection,
    onJumpPoolView,
    onJumpMcpView,
    onOpenFile,
    onOpenFileAtScope,
    onJumpSheet,
    onJumpTable,
  ]);

  useEffect(() => {
    setSelectedIdx((idx) =>
      items.length === 0 ? 0 : Math.min(idx, items.length - 1),
    );
  }, [items.length]);

  useEffect(() => {
    const el = itemRefs.current.get(selectedIdx);
    el?.scrollIntoView({ block: 'nearest' });
  }, [selectedIdx]);

  const renderIcon = (kind: CommandAction['icon']) => {
    switch (kind) {
      case 'pool':
        return <Network className="w-3.5 h-3.5 text-primary shrink-0" />;
      case 'mcp':
        return <Radio className="w-3.5 h-3.5 text-secondary shrink-0" />;
      case 'activity':
        return <Activity className="w-3.5 h-3.5 text-success shrink-0" />;
      case 'explorer':
        return <FolderOpen className="w-3.5 h-3.5 text-primary shrink-0" />;
      case 'query':
        return <Terminal className="w-3.5 h-3.5 text-primary shrink-0" />;
      case 'schema':
        return <Workflow className="w-3.5 h-3.5 text-secondary shrink-0" />;
      case 'sheet':
        return <FileSpreadsheet className="w-3.5 h-3.5 text-success shrink-0" />;
      case 'table':
        return <Table2 className="w-3.5 h-3.5 text-secondary shrink-0" />;
      case 'column':
        return <Columns3 className="w-3.5 h-3.5 text-primary shrink-0" />;
      case 'key':
        return <Hash className="w-3.5 h-3.5 text-warning shrink-0" />;
      default:
        return (
          <FileCode2 className="w-3.5 h-3.5 text-on-surface-variant shrink-0" />
        );
    }
  };

  const runSelected = (item: CommandAction | undefined) => {
    if (!item) return;
    item.onSelect();
    onClose();
  };

  return (
    <Modal
      open={open}
      onClose={onClose}
      ariaLabel="Quick command and file jump"
      align="top"
      maxWidthClassName="max-w-lg"
    >
      <div className="px-3.5 py-2.5 border-b border-outline-variant flex items-center gap-2.5 shrink-0">
        <Search className="w-4 h-4 text-on-surface-variant shrink-0" />
        <input
          ref={inputRef}
          type="text"
          value={query}
          onChange={(e) => {
            setQuery(e.target.value);
            setSelectedIdx(0);
          }}
          onKeyDown={(e) => {
            if (e.key === 'ArrowDown') {
              e.preventDefault();
              if (items.length > 0) {
                setSelectedIdx((i) => (i + 1) % items.length);
              }
            } else if (e.key === 'ArrowUp') {
              e.preventDefault();
              if (items.length > 0) {
                setSelectedIdx((i) => (i - 1 + items.length) % items.length);
              }
            } else if (e.key === 'Enter') {
              e.preventDefault();
              runSelected(items[selectedIdx]);
            }
          }}
          placeholder="Search files, sheets, tables, columns, sources..."
          className="flex-1 bg-transparent border-0 p-0 font-body text-sm text-on-surface placeholder:text-on-surface-variant focus:outline-none focus:ring-0"
        />
        <button
          type="button"
          aria-label="Close quick command"
          onClick={onClose}
          className="w-8 h-8 md:w-6 md:h-6 rounded-sm text-on-surface-variant hover:text-on-surface hover:bg-surface-container-high flex items-center justify-center shrink-0"
        >
          <X className="w-3.5 h-3.5" />
        </button>
      </div>

      <div className="max-h-80 overflow-y-auto py-1">
        {items.length === 0 ? (
          <div className="px-4 py-8 text-center text-xs text-on-surface-variant">
            No matching files, symbols, or commands
          </div>
        ) : (
          items.map((item, idx) => {
            const active = idx === selectedIdx;
            const prevGroup = idx > 0 ? items[idx - 1].group : null;
            const showGroupHeader = item.group !== prevGroup;
            return (
              <div key={item.id}>
                {showGroupHeader && (
                  <div
                    className={`px-3.5 py-1 text-[10px] font-medium uppercase tracking-wider text-on-surface-variant/75 bg-surface-container-low/50 ${
                      idx > 0 ? 'mt-1 border-t border-outline-variant/50' : ''
                    }`}
                  >
                    {item.group}
                  </div>
                )}
                <button
                  ref={(node) => {
                    if (node) itemRefs.current.set(idx, node);
                    else itemRefs.current.delete(idx);
                  }}
                  type="button"
                  onMouseEnter={() => setSelectedIdx(idx)}
                  onClick={() => runSelected(item)}
                  className={`w-full px-3.5 py-2 flex items-center justify-between gap-3 text-left transition-colors ${
                    active
                      ? 'bg-surface-container-high text-on-surface'
                      : 'text-on-surface-variant hover:bg-surface-container-high/50'
                  }`}
                >
                  <span className="flex items-center gap-2.5 min-w-0">
                    {renderIcon(item.icon)}
                    <span
                      className={`truncate ${
                        item.group === 'Files' || item.group === 'Symbols'
                          ? 'font-mono text-xs text-on-surface'
                          : 'font-body text-xs text-on-surface'
                      }`}
                    >
                      {item.label}
                    </span>
                  </span>
                  {item.meta && (
                    <span className="font-mono text-[11px] text-on-surface-variant shrink-0">
                      {item.meta}
                    </span>
                  )}
                </button>
              </div>
            );
          })
        )}
      </div>

      <div className="px-3.5 py-1.5 border-t border-outline-variant bg-surface-container-low flex items-center justify-between text-[11px] font-mono text-on-surface-variant shrink-0">
        <span>↑↓ navigate · ↵ select</span>
        <span>esc close</span>
      </div>
    </Modal>
  );
}

/** Connected wrapper that isolates ActivityContext subscription from AppShell. */
export function ConnectedQuickCommandModal(
  props: Omit<
    QuickCommandModalProps,
    | 'files'
    | 'sources'
    | 'activeFile'
    | 'inspectInfo'
    | 'enabledToolsCount'
    | 'activityCount'
  >,
) {
  const { files, sources, enabledToolsCount } = useHub();
  const { activeFile, inspectInfo } = useEditor();
  const { activity } = useActivity();
  return (
    <QuickCommandModal
      {...props}
      files={files}
      sources={sources}
      activeFile={activeFile}
      inspectInfo={inspectInfo}
      enabledToolsCount={enabledToolsCount}
      activityCount={activity.length}
    />
  );
}
