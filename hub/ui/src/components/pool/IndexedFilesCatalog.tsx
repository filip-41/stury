import { useMemo, useState } from 'react';
import {
  FolderOpen,
  Search,
  ShieldCheck,
  SlidersHorizontal,
  Terminal,
} from 'lucide-react';
import type { AccessLevel, FileEntry, SourceInfo } from '../../types';
import { formatBytes } from '../../api';
import { formatDotColor, formatLabel } from '../../formats';
import { accessLabel, type FormatDistributionItem } from './poolUtils';

type FileSortKey = 'path' | 'size' | 'format' | 'rows' | 'mtime';

function accessDotClass(access: AccessLevel): string {
  switch (access) {
    case 'read_write':
      return 'bg-success';
    case 'read_only':
      return 'bg-primary';
    case 'excluded':
      return 'bg-outline';
  }
}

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
      {/* Search, Format Filter & Sort Toolbar */}
      <div className="px-5 md:px-7 py-2.5 border-b border-outline-variant/60 bg-surface-container-low/40 flex flex-wrap items-center justify-between gap-2.5 shrink-0">
        <div className="flex items-center gap-1 overflow-x-auto no-scrollbar max-w-full py-0.5">
          <button
            type="button"
            onClick={() => onFormatFilterChange('all')}
            className={`px-2 py-1 rounded-sm text-xs whitespace-nowrap transition-colors ${
              formatFilter === 'all'
                ? 'bg-surface-container text-on-surface font-medium'
                : 'text-on-surface-variant hover:text-on-surface hover:bg-surface-container/50'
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
                className={`inline-flex items-center gap-1.5 px-2 py-1 rounded-sm text-xs font-mono whitespace-nowrap transition-colors ${
                  active
                    ? 'bg-surface-container text-primary font-medium'
                    : 'text-on-surface-variant hover:text-on-surface hover:bg-surface-container/50'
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
          <div className="relative flex-1 sm:w-60">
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

      {/* Full-Width Flat File Catalog */}
      <div className="flex-1 overflow-y-auto">
        <div className="w-full px-5 md:px-7 py-5 md:py-6 space-y-3">
          <div className="flex flex-wrap items-baseline justify-between gap-2 pb-3 border-b border-outline-variant/60">
            <h1 className="font-headline text-headline-md font-semibold text-on-surface">
              Indexed Files
            </h1>
            <span className="font-mono text-xs text-on-surface-variant tabular-nums">
              {filteredFiles.length} of {files.length} files ·{' '}
              {exposedFilesCount} MCP exposed
            </span>
          </div>

          {filteredFiles.length === 0 ? (
            <div className="py-14 px-4 text-center text-xs text-on-surface-variant space-y-2.5">
              <div>
                {files.length === 0
                  ? 'No files are indexed in this workspace yet. Mount a local directory or add files to your workspace folder.'
                  : 'No indexed files match your current search or format filter.'}
              </div>
              {files.length > 0 &&
                (formatFilter !== 'all' || fileSearch.trim() !== '') && (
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
            <div className="divide-y divide-outline-variant/50 border-b border-outline-variant/50">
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

                const telemetryParts: string[] = [];
                if (file.row_count !== undefined && file.row_count > 0) {
                  telemetryParts.push(
                    `${file.row_count.toLocaleString()} rows`,
                  );
                }
                if ((file.sheets_count ?? 0) > 0) {
                  telemetryParts.push(
                    `${file.sheets_count} ${file.sheets_count === 1 ? 'sheet' : 'sheets'}`,
                  );
                }
                if ((file.tables_count ?? 0) > 0) {
                  telemetryParts.push(
                    `${file.tables_count} ${file.tables_count === 1 ? 'table' : 'tables'}`,
                  );
                }
                if (file.has_formulas) telemetryParts.push('fx');
                if (file.is_binary) telemetryParts.push('binary');

                return (
                  <div
                    key={file.path}
                    onDoubleClick={() => onOpenFile(file.path)}
                    className="group py-2.5 px-2 -mx-2 flex flex-col md:flex-row md:items-center justify-between gap-2 hover:bg-surface-container-low/70 transition-colors"
                  >
                    {/* Format Dot+Label + Path + Source + Inline Telemetry */}
                    <div className="flex items-start md:items-center gap-3 min-w-0 flex-1">
                      <span className="shrink-0 mt-0.5 md:mt-0 w-16 inline-flex items-center gap-1.5 font-mono text-[10.5px] uppercase text-on-surface-variant">
                        <span
                          className="w-1.5 h-1.5 rounded-full shrink-0"
                          style={{ backgroundColor: formatDotColor(file.format) }}
                        />
                        <span className="truncate">
                          {formatLabel(file.format)}
                        </span>
                      </span>

                      <div className="min-w-0 flex-1 flex flex-col sm:flex-row sm:items-baseline gap-x-3 gap-y-0.5">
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

                        <span className="text-[11px] text-on-surface-variant/75 shrink-0 truncate">
                          {srcDisplay}
                        </span>

                        {telemetryParts.length > 0 && (
                          <span className="font-mono text-[11px] text-on-surface-variant tabular-nums truncate">
                            {telemetryParts.join(' · ')}
                          </span>
                        )}
                      </div>
                    </div>

                    {/* Size + Access + Quick Actions */}
                    <div className="flex flex-wrap items-center justify-between md:justify-end gap-3 shrink-0">
                      <div className="w-20 flex flex-col items-start md:items-end gap-1">
                        <span className="font-mono text-[11px] text-on-surface-variant tabular-nums">
                          {formatBytes(file.size)}
                        </span>
                        <div className="w-full h-0.5 rounded-full bg-surface-container overflow-hidden">
                          <div
                            className="h-full rounded-full transition-all"
                            style={{
                              width: `${sizeRatio}%`,
                              backgroundColor: formatDotColor(file.format),
                              opacity: 0.75,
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
                        className="inline-flex items-center gap-1.5 w-24 text-[11px] text-on-surface-variant hover:text-on-surface whitespace-nowrap disabled:opacity-60 disabled:cursor-not-allowed transition-colors"
                      >
                        <span
                          className={`w-1.5 h-1.5 rounded-full shrink-0 ${accessDotClass(file.access)}`}
                        />
                        <span>{accessLabel(file.access)}</span>
                      </button>

                      <div className="flex items-center gap-1 opacity-100 md:opacity-0 md:group-hover:opacity-100 md:focus-within:opacity-100 transition-opacity">
                        <button
                          type="button"
                          onClick={() => onOpenFile(file.path)}
                          className="btn-press inline-flex items-center gap-1 px-2 py-1 rounded-xs text-[11px] font-medium text-primary hover:bg-surface-container transition-colors"
                        >
                          <FolderOpen className="w-3 h-3" />
                          <span>Open</span>
                        </button>
                        <button
                          type="button"
                          onClick={() => onQueryFile(file.path)}
                          className="btn-press inline-flex items-center gap-1 px-2 py-1 rounded-xs text-[11px] font-medium text-on-surface-variant hover:text-on-surface hover:bg-surface-container transition-colors"
                        >
                          <Terminal className="w-3 h-3" />
                          <span>Query</span>
                        </button>
                        <button
                          type="button"
                          onClick={() => onValidateFile(file.path)}
                          className="btn-press inline-flex items-center gap-1 px-2 py-1 rounded-xs text-[11px] font-medium text-on-surface-variant hover:text-on-surface hover:bg-surface-container transition-colors"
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
