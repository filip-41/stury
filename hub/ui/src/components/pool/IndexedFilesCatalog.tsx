import { useMemo, useState } from 'react';
import {
  FolderOpen,
  Search,
  ShieldCheck,
  SlidersHorizontal,
  Terminal,
} from 'lucide-react';
import type { FileEntry, SourceInfo } from '../../types';
import { formatBytes } from '../../api';
import { formatBadgeClass, formatDotColor, formatLabel } from '../../formats';
import {
  accessBadgeClass,
  accessLabel,
  type FormatDistributionItem,
} from './poolUtils';

type FileSortKey = 'path' | 'size' | 'format' | 'rows' | 'mtime';

interface IndexedFilesCatalogProps {
  files: FileEntry[];
  sources: SourceInfo[];
  formatDistribution: FormatDistributionItem[];
  formatFilter: string;
  readOnly: boolean;
  onFormatFilterChange: (fmt: string) => void;
  onToggleFileAccess: (file: FileEntry) => Promise<void> | void;
  onOpenFile: (path: string) => void;
  onQueryFile: (path: string) => void;
  onValidateFile: (path: string) => void;
}

export function IndexedFilesCatalog({
  files,
  sources,
  formatDistribution,
  formatFilter,
  readOnly,
  onFormatFilterChange,
  onToggleFileAccess,
  onOpenFile,
  onQueryFile,
  onValidateFile,
}: IndexedFilesCatalogProps) {
  const [fileSearch, setFileSearch] = useState('');
  const [fileSort, setFileSort] = useState<FileSortKey>('path');
  const [fileSortDesc, setFileSortDesc] = useState(false);

  const maxFileSize = useMemo(
    () => files.reduce((m, f) => Math.max(m, f.size || 0), 1),
    [files],
  );

  const exposedFilesCount = useMemo(
    () => files.filter((f) => f.access !== 'excluded').length,
    [files],
  );

  const sourceNameById = useMemo(() => {
    const map = new Map<string, string>();
    for (const s of sources) map.set(s.id, s.name);
    return map;
  }, [sources]);

  const filteredFiles = useMemo(() => {
    const q = fileSearch.trim().toLowerCase();
    const list = files.filter((file) => {
      const baseFmt = file.format.split(':')[0].toLowerCase();
      if (formatFilter !== 'all' && baseFmt !== formatFilter) return false;
      if (!q) return true;
      return (
        file.path.toLowerCase().includes(q) ||
        file.format.toLowerCase().includes(q) ||
        file.source_id.toLowerCase().includes(q)
      );
    });
    return [...list].sort((a, b) => {
      let cmp = 0;
      if (fileSort === 'path') cmp = a.path.localeCompare(b.path);
      else if (fileSort === 'size') cmp = a.size - b.size;
      else if (fileSort === 'format') cmp = a.format.localeCompare(b.format);
      else if (fileSort === 'rows') {
        cmp = (a.row_count ?? 0) - (b.row_count ?? 0);
      } else cmp = a.mtime - b.mtime;
      return fileSortDesc ? -cmp : cmp;
    });
  }, [files, fileSearch, formatFilter, fileSort, fileSortDesc]);

  return (
    <div className="animate-view-in h-full flex flex-col bg-surface overflow-hidden">
      {/* Search, Format Pills & Sort Toolbar */}
      <div className="px-4 md:px-6 py-2.5 border-b border-outline-variant bg-surface-container-low/50 flex flex-wrap items-center justify-between gap-2.5 shrink-0">
        <div className="flex items-center gap-1.5 overflow-x-auto no-scrollbar max-w-full py-0.5">
          <button
            type="button"
            onClick={() => onFormatFilterChange('all')}
            className={`px-2.5 py-1 rounded-sm text-xs font-medium whitespace-nowrap transition-colors ${
              formatFilter === 'all'
                ? 'bg-primary text-on-primary font-semibold'
                : 'bg-surface border border-outline-variant text-on-surface-variant hover:text-on-surface'
            }`}
          >
            All ({files.length})
          </button>
          {formatDistribution.map((f) => {
            const active = formatFilter === f.fmt;
            return (
              <button
                key={f.fmt}
                type="button"
                onClick={() => onFormatFilterChange(active ? 'all' : f.fmt)}
                className={`inline-flex items-center gap-1.5 px-2.5 py-1 rounded-sm text-xs font-mono whitespace-nowrap border transition-colors ${
                  active
                    ? 'bg-surface-container-high border-primary/60 text-primary font-semibold'
                    : 'bg-surface border-outline-variant text-on-surface-variant hover:text-on-surface'
                }`}
              >
                <span
                  className="w-1.5 h-1.5 rounded-full"
                  style={{ backgroundColor: formatDotColor(f.fmt) }}
                />
                <span className="uppercase">{f.fmt}</span>
                <span className="opacity-70 tabular-nums">{f.count}</span>
              </button>
            );
          })}
        </div>

        <div className="flex flex-wrap items-center gap-2 w-full sm:w-auto">
          <div className="relative flex-1 sm:w-56">
            <Search className="w-3.5 h-3.5 text-on-surface-variant absolute left-2.5 top-1/2 -translate-y-1/2 pointer-events-none" />
            <input
              type="text"
              value={fileSearch}
              onChange={(e) => setFileSearch(e.target.value)}
              placeholder="Search paths, sources, formats..."
              className="w-full pl-8 pr-2.5 py-1 text-xs bg-surface border border-outline-variant rounded-sm text-on-surface placeholder:text-on-surface-variant/70 focus:outline-none focus:border-primary"
            />
          </div>

          <div className="inline-flex items-center gap-1 shrink-0">
            <SlidersHorizontal className="w-3.5 h-3.5 text-on-surface-variant" />
            <select
              aria-label="Sort files"
              value={`${fileSort}:${fileSortDesc ? 'desc' : 'asc'}`}
              onChange={(e) => {
                const [k, dir] = e.target.value.split(':');
                setFileSort(k as FileSortKey);
                setFileSortDesc(dir === 'desc');
              }}
              className="px-2 py-1 rounded-sm bg-surface border border-outline-variant text-xs text-on-surface focus:outline-none focus:border-primary"
            >
              <option value="path:asc">Name A → Z</option>
              <option value="path:desc">Name Z → A</option>
              <option value="size:desc">Largest first</option>
              <option value="size:asc">Smallest first</option>
              <option value="rows:desc">Most rows</option>
              <option value="format:asc">Format</option>
              <option value="mtime:desc">Recently modified</option>
            </select>
          </div>
        </div>
      </div>

      {/* File Catalog */}
      <div className="flex-1 overflow-y-auto">
        <div className="max-w-6xl px-4 md:px-8 py-5 space-y-3">
          <div className="flex flex-wrap items-baseline justify-between gap-2">
            <h1 className="font-headline text-headline-md font-semibold text-on-surface">
              Indexed Files
            </h1>
            <span className="font-mono text-xs text-on-surface-variant tabular-nums">
              {filteredFiles.length} of {files.length} files ·{' '}
              {exposedFilesCount} MCP exposed
            </span>
          </div>

          {filteredFiles.length === 0 ? (
            <div className="py-14 px-4 rounded-md border border-dashed border-outline-variant text-center text-xs text-on-surface-variant space-y-2.5">
              <div>
                {files.length === 0
                  ? 'No files are indexed in this workspace yet. Mount a local directory or add files to your workspace folder.'
                  : 'No indexed files match your current search or format filter.'}
              </div>
              {files.length > 0 && (formatFilter !== 'all' || fileSearch.trim() !== '') && (
                <button
                  type="button"
                  onClick={() => {
                    setFileSearch('');
                    onFormatFilterChange('all');
                  }}
                  className="btn-press inline-flex items-center px-3 py-1 rounded-sm bg-surface-container border border-outline-variant text-xs font-medium text-primary hover:bg-surface-container-high"
                >
                  Reset filters
                </button>
              )}
            </div>
          ) : (
            <div className="rounded-md border border-outline-variant bg-surface-container-low/60 divide-y divide-outline-variant/60 overflow-hidden">
              {filteredFiles.map((file) => {
                const srcDisplay =
                  sourceNameById.get(file.source_id) ?? file.source_id;
                const sizeRatio = Math.max(
                  4,
                  Math.round((file.size / maxFileSize) * 100),
                );
                const dir = file.path.includes('/')
                  ? file.path.slice(0, file.path.lastIndexOf('/') + 1)
                  : '';
                const basename = file.path.includes('/')
                  ? file.path.slice(file.path.lastIndexOf('/') + 1)
                  : file.path;

                return (
                  <div
                    key={file.path}
                    onDoubleClick={() => onOpenFile(file.path)}
                    className="group px-3.5 py-2.5 flex flex-col md:flex-row md:items-center justify-between gap-2.5 hover:bg-surface-container/70 transition-colors"
                  >
                    {/* File Identity + Telemetry Chips */}
                    <div className="flex items-start md:items-center gap-2.5 md:gap-3 min-w-0 flex-1">
                      <span
                        className={`shrink-0 mt-0.5 md:mt-0 min-w-[4rem] text-center font-mono text-[10px] font-semibold px-1.5 py-0.5 rounded-xs border uppercase ${formatBadgeClass(
                          file.format,
                        )}`}
                      >
                        {formatLabel(file.format)}
                      </span>

                      <div className="min-w-0 flex-1">
                        <div className="flex flex-wrap items-center gap-1.5 min-w-0">
                          <button
                            type="button"
                            onClick={() => onOpenFile(file.path)}
                            className="font-mono text-xs text-on-surface hover:text-primary transition-colors text-left truncate max-w-full"
                            title={file.path}
                          >
                            {dir && (
                              <span className="text-on-surface-variant">
                                {dir}
                              </span>
                            )}
                            <span className="font-medium">{basename}</span>
                          </button>
                          <span className="text-[10.5px] px-1.5 py-[1px] rounded-xs bg-surface border border-outline-variant/70 text-on-surface-variant shrink-0">
                            {srcDisplay}
                          </span>
                        </div>

                        <div className="flex flex-wrap items-center gap-1.5 mt-1">
                          {file.row_count !== undefined && file.row_count > 0 && (
                            <span className="font-mono text-[10px] px-1.5 py-[1px] rounded-xs bg-surface-container text-primary/90 tabular-nums">
                              {file.row_count.toLocaleString()} rows
                            </span>
                          )}
                          {(file.sheets_count ?? 0) > 0 && (
                            <span className="font-mono text-[10px] px-1.5 py-[1px] rounded-xs bg-success-container/60 text-on-success-container tabular-nums">
                              {file.sheets_count}{' '}
                              {file.sheets_count === 1 ? 'sheet' : 'sheets'}
                            </span>
                          )}
                          {(file.tables_count ?? 0) > 0 && (
                            <span className="font-mono text-[10px] px-1.5 py-[1px] rounded-xs bg-secondary-container/70 text-on-secondary-container tabular-nums">
                              {file.tables_count}{' '}
                              {file.tables_count === 1 ? 'table' : 'tables'}
                            </span>
                          )}
                          {file.has_formulas && (
                            <span className="font-mono text-[10px] px-1.5 py-[1px] rounded-xs bg-secondary-container text-secondary border border-secondary/30">
                              fx formulas
                            </span>
                          )}
                          {file.is_binary && (
                            <span className="font-mono text-[10px] px-1.5 py-[1px] rounded-xs bg-surface border border-outline-variant text-on-surface-variant">
                              binary
                            </span>
                          )}
                        </div>
                      </div>
                    </div>

                    {/* Size Mini-Bar + Access Badge + Quick Actions (clean full-width row on mobile) */}
                    <div className="flex flex-wrap items-center justify-between md:justify-end gap-2.5 sm:gap-3 shrink-0">
                      <div className="w-20 sm:w-24 flex flex-col items-start md:items-end gap-1">
                        <span className="font-mono text-[11px] text-on-surface-variant tabular-nums">
                          {formatBytes(file.size)}
                        </span>
                        <div className="w-full h-1 rounded-full bg-surface overflow-hidden">
                          <div
                            className="h-full rounded-full transition-all"
                            style={{
                              width: `${sizeRatio}%`,
                              backgroundColor: formatDotColor(file.format),
                              opacity: 0.85,
                            }}
                          />
                        </div>
                      </div>

                      <button
                        type="button"
                        disabled={readOnly}
                        onClick={() => void onToggleFileAccess(file)}
                        title={
                          readOnly
                            ? 'Read-only mount'
                            : 'Click to toggle MCP exposure access'
                        }
                        className={`text-[10.5px] font-medium px-2 py-0.5 rounded-xs border whitespace-nowrap disabled:opacity-60 disabled:cursor-not-allowed transition-opacity hover:opacity-85 ${accessBadgeClass(
                          file.access,
                        )}`}
                      >
                        {accessLabel(file.access)}
                      </button>

                      <div className="flex items-center gap-1 opacity-100 md:opacity-0 md:group-hover:opacity-100 md:focus-within:opacity-100 transition-opacity">
                        <button
                          type="button"
                          onClick={() => onOpenFile(file.path)}
                          className="btn-press inline-flex items-center gap-1 px-2 py-1 rounded-xs bg-surface-container border border-outline-variant text-[11px] font-medium text-primary hover:bg-surface-container-high"
                        >
                          <FolderOpen className="w-3 h-3" />
                          <span>Open</span>
                        </button>
                        <button
                          type="button"
                          onClick={() => onQueryFile(file.path)}
                          className="btn-press inline-flex items-center gap-1 px-2 py-1 rounded-xs bg-surface-container border border-outline-variant text-[11px] font-medium text-on-surface-variant hover:text-on-surface hover:bg-surface-container-high"
                        >
                          <Terminal className="w-3 h-3" />
                          <span>Query</span>
                        </button>
                        <button
                          type="button"
                          onClick={() => onValidateFile(file.path)}
                          className="btn-press inline-flex items-center gap-1 px-2 py-1 rounded-xs bg-surface-container border border-outline-variant text-[11px] font-medium text-on-surface-variant hover:text-secondary hover:bg-surface-container-high"
                        >
                          <ShieldCheck className="w-3 h-3" />
                          <span>Validate</span>
                        </button>
                      </div>
                    </div>
                  </div>
                );
              })}
            </div>
          )}
        </div>
      </div>
    </div>
  );
}
