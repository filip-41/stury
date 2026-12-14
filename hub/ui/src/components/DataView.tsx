import { memo, useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { ChevronDown, ChevronLeft, ChevronRight, Search } from 'lucide-react';
import type { FileDataResponse, InspectInfo, StagedOp } from '../types';
import { escapeJsonPointer } from '../api';

interface DataViewProps {
  data: FileDataResponse | null;
  inspect: InspectInfo | null;
  loading: boolean;
  error: string | null;
  readOnly: boolean;
  hasPendingEdits?: boolean;
  activeSheet: string | undefined;
  activeTable: string | undefined;
  onSelectSheet: (sheet: string) => void;
  onSelectTable: (table: string) => void;
  offset: number;
  limit: number;
  onPageChange: (nextOffset: number) => void;
  stagedOps: StagedOp[];
  onStageOp: (op: StagedOp) => void;
  onUnstageOp: (pointer: string) => void;
  onPickPointer?: (pointer: string) => void;
}

function parseCellInput(raw: string, original: unknown): unknown {
  if (raw === '' && (original === null || original === undefined)) {
    return null;
  }
  if (typeof original === 'number') {
    const n = Number(raw);
    if (raw.trim() !== '' && !Number.isNaN(n)) return n;
  }
  if (typeof original === 'boolean') {
    if (raw.trim() === 'true') return true;
    if (raw.trim() === 'false') return false;
  }
  if (original !== null && typeof original === 'object') {
    try {
      const parsed = JSON.parse(raw) as unknown;
      if (parsed !== null && typeof parsed === 'object') {
        return parsed;
      }
    } catch {
      // Fall through to string literal
    }
  }
  if (raw.trim() === 'null') return null;
  return raw;
}

function formatCellValue(val: unknown): string {
  if (val === null || val === undefined) return '';
  if (typeof val === 'object') return JSON.stringify(val);
  return String(val);
}

/** Local uncontrolled-draft input so keystrokes never re-render the 100-row table. */
const CellInput = memo(function CellInput({
  initialValue,
  onCommit,
  onCancel,
}: {
  initialValue: string;
  onCommit: (draft: string) => void;
  onCancel: () => void;
}) {
  const [draft, setDraft] = useState(initialValue);
  const doneRef = useRef(false);

  return (
    <input
      autoFocus
      value={draft}
      onChange={(e) => setDraft(e.target.value)}
      onBlur={() => {
        if (doneRef.current) return;
        doneRef.current = true;
        onCommit(draft);
      }}
      onKeyDown={(e) => {
        if (e.key === 'Enter') {
          if (doneRef.current) return;
          doneRef.current = true;
          e.preventDefault();
          onCommit(draft);
        } else if (e.key === 'Escape') {
          if (doneRef.current) return;
          doneRef.current = true;
          e.preventDefault();
          e.stopPropagation();
          onCancel();
        }
      }}
      className="w-full bg-surface-container-high px-1 py-0.5 -mx-1 -my-0.5 rounded-xs border border-primary outline-none text-on-surface font-mono text-[12px]"
    />
  );
});

export function DataView({
  data,
  inspect,
  loading,
  error,
  readOnly,
  hasPendingEdits = false,
  activeSheet,
  activeTable,
  onSelectSheet,
  onSelectTable,
  offset,
  limit,
  onPageChange,
  stagedOps,
  onStageOp,
  onUnstageOp,
  onPickPointer,
}: DataViewProps) {
  const [editingCell, setEditingCell] = useState<{
    pointer: string;
    initialValue: string;
    original: unknown;
  } | null>(null);
  const [rowSearch, setRowSearch] = useState('');

  // Reset inline edit & search filter whenever path, sheet, table, or page changes
  useEffect(() => {
    setEditingCell(null);
    setRowSearch('');
  }, [data?.path, activeSheet, activeTable, offset]);

  // Close inline cell editor if underlying file ETag reloads (preserving rowSearch)
  useEffect(() => {
    setEditingCell(null);
  }, [data?.etag]);

  const stagedByPointer = useMemo(() => {
    const map = new Map<string, StagedOp>();
    for (const op of stagedOps) map.set(op.pointer, op);
    return map;
  }, [stagedOps]);

  const pageRows = data?.kind === 'table' ? data.page?.rows : undefined;

  const indexedRows = useMemo(() => {
    if (!pageRows) return [];
    const q = rowSearch.trim().toLowerCase();
    return pageRows
      .map((row, idx) => ({ row, rowNum: offset + idx }))
      .filter(({ row }) => {
        if (!q) return true;
        try {
          return JSON.stringify(row).toLowerCase().includes(q);
        } catch {
          return String(row).toLowerCase().includes(q);
        }
      });
  }, [pageRows, offset, rowSearch]);

  const commitCell = useCallback(
    (draftValue: string) => {
      if (!editingCell) return;
      const { pointer, initialValue, original } = editingCell;
      setEditingCell(null);

      // No text change from initial editor value -> close cleanly, stage nothing
      if (draftValue === initialValue) {
        return;
      }

      // Reverted back to original formatted text -> unstage if previously staged
      if (draftValue === formatCellValue(original)) {
        if (stagedByPointer.has(pointer)) onUnstageOp(pointer);
        return;
      }

      const parsed = parseCellInput(draftValue, original);
      if (JSON.stringify(parsed) === JSON.stringify(original)) {
        if (stagedByPointer.has(pointer)) onUnstageOp(pointer);
      } else {
        onStageOp({
          id: pointer,
          op: 'set',
          pointer,
          value: parsed,
          label: `${pointer} = ${JSON.stringify(parsed)}`,
        });
      }
    },
    [editingCell, stagedByPointer, onStageOp, onUnstageOp],
  );

  const cancelCell = useCallback(() => {
    setEditingCell(null);
  }, []);

  if (loading && !data) {
    return (
      <div className="p-6 space-y-2.5 max-w-2xl">
        <div className="h-4 rounded-xs animate-shimmer w-1/3" />
        <div className="h-8 rounded-xs animate-shimmer w-full" />
        <div className="h-8 rounded-xs animate-shimmer w-full" />
        <div className="h-8 rounded-xs animate-shimmer w-4/5" />
      </div>
    );
  }
  if (error) {
    return (
      <div className="p-5">
        <div className="p-4 rounded-md border border-error/40 bg-error-container text-xs font-mono text-on-error-container">
          {error}
        </div>
      </div>
    );
  }
  if (!data) return null;

  // ---- Tabular / Spreadsheet View
  if (data.kind === 'table' && data.page) {
    const { headers, rows, total_rows, cell_facts } = data.page;
    const sheets = inspect?.sheets ?? [];
    const tables = sheets.flatMap((sh) =>
      (sh.tables ?? []).map((t) => ({ ...t, sheetName: sh.name })),
    );
    const currentSheet = activeTable
      ? undefined
      : (activeSheet ?? sheets[0]?.name);
    const startRow = total_rows === 0 ? 0 : offset + 1;
    const endRow = Math.min(offset + rows.length, total_rows);
    const hasPrev = offset > 0;
    const hasNext = offset + limit < total_rows;
    const q = rowSearch.trim();

    return (
      <div className="animate-view-in flex flex-col h-full bg-surface">
        {/* Sheet / Table Selector & Row Filter Bar */}
        <div className="px-4 py-2 border-b border-outline-variant bg-surface-container-low/70 flex flex-wrap items-center justify-between gap-2">
          <div className="flex flex-wrap items-center gap-1.5 overflow-x-auto no-scrollbar">
            {sheets.length > 0 && (
              <>
                <span className="text-[11px] font-medium text-on-surface-variant mr-0.5">
                  Sheets
                </span>
                {sheets.map((sh) => {
                  const active = !activeTable && sh.name === currentSheet;
                  return (
                    <button
                      key={`sheet:${sh.name}`}
                      type="button"
                      onClick={() => onSelectSheet(sh.name)}
                      className={`px-2.5 py-1 rounded-sm text-xs font-medium transition-colors whitespace-nowrap flex items-center gap-1.5 ${
                        active
                          ? 'bg-surface-container-high text-primary ring-1 ring-primary/35'
                          : 'text-on-surface-variant hover:bg-surface-container hover:text-on-surface'
                      }`}
                    >
                      <span>{sh.name}</span>
                      <span className="text-[10px] font-mono text-on-surface-variant tabular-nums">
                        {sh.row_count}
                      </span>
                      {sh.has_formulas && (
                        <span className="text-[9px] font-mono px-1 py-[1px] rounded-xs bg-secondary-container text-on-secondary-container border border-secondary/35">
                          fx
                        </span>
                      )}
                      {sh.hidden && (
                        <span className="text-[9px] uppercase px-1 py-[1px] rounded-xs bg-warning-container text-on-warning-container border border-warning/30">
                          hidden
                        </span>
                      )}
                    </button>
                  );
                })}
              </>
            )}

            {tables.length > 0 && (
              <>
                <span className="text-outline mx-1">|</span>
                <span className="text-[11px] font-medium text-on-surface-variant mr-0.5">
                  Tables
                </span>
                {tables.map((tbl) => {
                  const active = activeTable === tbl.name;
                  return (
                    <button
                      key={`table:${tbl.name}`}
                      type="button"
                      onClick={() => onSelectTable(tbl.name)}
                      title={`${tbl.sheetName}!${tbl.ref}`}
                      className={`px-2.5 py-1 rounded-sm text-xs font-medium transition-colors whitespace-nowrap flex items-center gap-1.5 ${
                        active
                          ? 'bg-secondary text-on-secondary font-semibold'
                          : 'bg-secondary-container/70 text-on-secondary-container border border-secondary/35 hover:bg-secondary-container'
                      }`}
                    >
                      <span>{tbl.display_name ?? tbl.name}</span>
                      <span
                        className={`text-[10px] font-mono ${
                          active ? 'text-on-secondary/80' : 'text-secondary'
                        }`}
                      >
                        {tbl.ref}
                      </span>
                    </button>
                  );
                })}
              </>
            )}

            {sheets.length === 0 && tables.length === 0 && (
              <span className="text-[11px] font-mono text-on-surface-variant tabular-nums">
                {headers.length} columns · {total_rows.toLocaleString()} rows
              </span>
            )}
          </div>

          <div className="relative w-full sm:w-48">
            <Search className="w-3.5 h-3.5 text-on-surface-variant absolute left-2.5 top-1/2 -translate-y-1/2 pointer-events-none" />
            <input
              type="text"
              value={rowSearch}
              onChange={(e) => setRowSearch(e.target.value)}
              placeholder="Filter rows on page..."
              className="w-full pl-8 pr-2.5 py-1 text-xs bg-surface border border-outline-variant rounded-sm text-on-surface placeholder:text-on-surface-variant/70 focus:outline-none focus:border-primary"
            />
          </div>
        </div>

        {/* Table grid */}
        <div className="flex-1 overflow-auto bg-surface">
          <table className="w-full border-collapse text-xs">
            <thead className="sticky top-0 z-10 bg-surface-container-low shadow-[inset_0_-1px_0_var(--color-outline-variant)]">
              <tr>
                <th className="w-12 px-3 py-2 text-right font-mono text-[10px] font-medium text-on-surface-variant border-r border-outline-variant/70 select-none">
                  #
                </th>
                {headers.map((col, colIdx) => (
                  <th
                    key={`${colIdx}:${col}`}
                    className="px-3 py-2 text-left font-semibold text-on-surface border-r border-outline-variant/70 whitespace-nowrap"
                  >
                    {col}
                  </th>
                ))}
              </tr>
            </thead>
            <tbody className="divide-y divide-outline-variant/50 bg-surface">
              {indexedRows.length === 0 ? (
                <tr>
                  <td
                    colSpan={headers.length + 1}
                    className="px-4 py-12 text-center text-on-surface-variant"
                  >
                    {q
                      ? 'No rows match your filter on this page'
                      : 'No rows in this range'}
                  </td>
                </tr>
              ) : (
                indexedRows.map(({ row, rowNum }) => {
                  const isObj =
                    row !== null &&
                    typeof row === 'object' &&
                    !Array.isArray(row);
                  const isArr = Array.isArray(row);
                  const rowObj = isObj
                    ? (row as Record<string, unknown>)
                    : null;

                  return (
                    <tr
                      key={rowNum}
                      className="hover:bg-surface-container-low/75 transition-colors"
                    >
                      <td className="px-3 py-1.5 text-right font-mono text-[10px] text-on-surface-variant/80 border-r border-outline-variant/50 bg-surface-container-low/40 select-none tabular-nums">
                        {rowNum + 1}
                      </td>
                      {headers.map((col, colIdx) => {
                        const rawVal = rowObj
                          ? rowObj[col]
                          : isArr
                            ? row[colIdx]
                            : colIdx === 0
                              ? row
                              : undefined;
                        const pointer = isObj
                          ? `/${rowNum}/${escapeJsonPointer(col)}`
                          : `/${rowNum}/${colIdx}`;
                        const staged = stagedByPointer.get(pointer);
                        const fact = cell_facts?.[pointer];
                        const displayVal = staged ? staged.value : rawVal;
                        const isEditing = editingCell?.pointer === pointer;
                        const formulaDisplay = fact?.formula
                          ? fact.formula.startsWith('=')
                            ? fact.formula
                            : `=${fact.formula}`
                          : undefined;
                        const tooltip = formulaDisplay
                          ? `Formula: ${formulaDisplay}${
                              fact?.comment ? `\nComment: ${fact.comment}` : ''
                            }`
                          : fact?.comment
                            ? `Comment: ${fact.comment}`
                            : readOnly
                              ? formatCellValue(displayVal)
                              : 'Click to edit cell';

                        return (
                          <td
                            key={`${colIdx}:${col}`}
                            onClick={() => {
                              if (!readOnly && !isEditing) {
                                setEditingCell({
                                  pointer,
                                  initialValue: formatCellValue(displayVal),
                                  original: rawVal,
                                });
                              }
                            }}
                            className={`px-3 py-1.5 border-r border-outline-variant/40 max-w-xs truncate font-mono text-[12px] ${
                              !readOnly ? 'cursor-text' : ''
                            } ${
                              staged
                                ? 'bg-warning-container/80 text-on-warning-container ring-1 ring-inset ring-warning/60'
                                : fact?.formula
                                  ? 'bg-secondary-container/35 text-on-surface'
                                  : 'text-on-surface'
                            }`}
                            title={tooltip}
                          >
                            {isEditing ? (
                              <CellInput
                                initialValue={editingCell.initialValue}
                                onCommit={commitCell}
                                onCancel={cancelCell}
                              />
                            ) : (
                              <span className="inline-flex items-center gap-1.5 max-w-full">
                                {formulaDisplay && (
                                  <span
                                    className="text-[9px] font-semibold px-1 py-[1px] rounded-xs bg-secondary-container text-secondary border border-secondary/35 shrink-0"
                                    title={formulaDisplay}
                                  >
                                    fx
                                  </span>
                                )}
                                <span className="truncate">
                                  {displayVal === null ||
                                  displayVal === undefined ? (
                                    <span className="text-outline italic">
                                      null
                                    </span>
                                  ) : typeof displayVal === 'boolean' ? (
                                    <span className="text-secondary">
                                      {String(displayVal)}
                                    </span>
                                  ) : typeof displayVal === 'number' ? (
                                    <span className="text-primary tabular-nums">
                                      {String(displayVal)}
                                    </span>
                                  ) : (
                                    formatCellValue(displayVal)
                                  )}
                                </span>
                              </span>
                            )}
                          </td>
                        );
                      })}
                    </tr>
                  );
                })
              )}
            </tbody>
          </table>
        </div>

        {/* Pagination Footer (adds clearance when floating DiffDrawer pill is visible) */}
        <div
          className={`px-4 py-2 border-t border-outline-variant bg-surface-container-low flex flex-wrap items-center justify-between gap-2 text-xs text-on-surface-variant ${
            hasPendingEdits ? 'pb-16 md:pb-14' : ''
          }`}
        >
          <div className="flex items-center gap-3">
            <span className="tabular-nums">
              Showing <strong className="text-on-surface">{startRow}</strong>–
              <strong className="text-on-surface">{endRow}</strong> of{' '}
              <strong className="text-on-surface">
                {total_rows.toLocaleString()}
              </strong>{' '}
              rows
            </span>
            {!readOnly && (
              <span className="hidden sm:inline text-[11px] text-on-surface-variant/80">
                Click any cell to edit inline
              </span>
            )}
          </div>
          <div className="flex items-center gap-1.5">
            <button
              type="button"
              disabled={!hasPrev}
              onClick={() => onPageChange(Math.max(0, offset - limit))}
              className="btn-press inline-flex items-center gap-1 px-2.5 py-1 rounded-sm border border-outline-variant bg-surface-container text-on-surface hover:bg-surface-container-high disabled:opacity-40"
            >
              <ChevronLeft className="w-3.5 h-3.5" />
              <span>Prev</span>
            </button>
            <button
              type="button"
              disabled={!hasNext}
              onClick={() => onPageChange(offset + limit)}
              className="btn-press inline-flex items-center gap-1 px-2.5 py-1 rounded-sm border border-outline-variant bg-surface-container text-on-surface hover:bg-surface-container-high disabled:opacity-40"
            >
              <span>Next</span>
              <ChevronRight className="w-3.5 h-3.5" />
            </button>
          </div>
        </div>
      </div>
    );
  }

  // ---- Non-tabular Structured Tree View
  if (data.parsed !== undefined && data.parsed !== null) {
    return (
      <div
        className={`animate-view-in h-full overflow-auto bg-surface p-5 ${
          hasPendingEdits ? 'pb-20' : ''
        }`}
      >
        <div className="mb-3 flex items-center justify-between gap-2 pb-2 border-b border-outline-variant/70 text-xs text-on-surface-variant">
          <span>
            {readOnly
              ? 'Structured tree view (read-only).'
              : 'Structured tree view — click any key to select its JSON Pointer for editing.'}
          </span>
          <span className="font-mono uppercase">{data.format}</span>
        </div>
        <StructuredTree
          value={data.parsed}
          pointer=""
          readOnly={readOnly}
          onPickPointer={(p) => {
            if (!readOnly) onPickPointer?.(p);
          }}
        />
      </div>
    );
  }

  return (
    <div className="h-full flex items-center justify-center p-8 text-xs text-on-surface-variant bg-surface">
      This file is not tabular. Switch to Native or Preview As to view its contents.
    </div>
  );
}

const DEFAULT_NODE_BUDGET = 400;

function renderScalar(value: unknown) {
  if (value === null || value === undefined) {
    return <span className="font-mono text-xs text-outline italic">null</span>;
  }
  const cls =
    typeof value === 'number'
      ? 'text-primary'
      : typeof value === 'boolean'
        ? 'text-secondary'
        : 'text-success';
  return (
    <span className={`font-mono text-xs ${cls}`}>
      {typeof value === 'string' ? JSON.stringify(value) : String(value)}
    </span>
  );
}

function summarizeContainer(val: unknown): string {
  if (Array.isArray(val)) return `[${val.length}]`;
  if (val && typeof val === 'object') {
    const keys = Object.keys(val as Record<string, unknown>);
    return `{${keys.length}}`;
  }
  return '';
}

function TreeBranch({
  value,
  pointer,
  depth,
  readOnly,
  visibleCounts,
  expandedMap,
  onToggleExpand,
  onPickPointer,
}: {
  value: unknown;
  pointer: string;
  depth: number;
  readOnly: boolean;
  visibleCounts: ReadonlyMap<string, number>;
  expandedMap: Record<string, boolean>;
  onToggleExpand: (ptr: string, currentlyOpen: boolean) => void;
  onPickPointer: (p: string) => void;
}) {
  if (value === null || value === undefined || typeof value !== 'object') {
    return renderScalar(value);
  }

  const entries = Array.isArray(value)
    ? value.map((v, i) => [String(i), v] as const)
    : Object.entries(value as Record<string, unknown>);

  const visibleCount = visibleCounts.get(pointer) ?? 0;
  const renderedEntries = entries.slice(0, visibleCount);
  const omittedHere = entries.length - renderedEntries.length;

  return (
    <div className="space-y-1 border-l border-outline-variant/80 pl-3.5">
      {renderedEntries.map(([k, v]) => {
        const nextPtr = `${pointer}/${escapeJsonPointer(k)}`;
        const isComplex = v !== null && typeof v === 'object';
        const defaultOpen = depth < 2;
        const isOpen =
          nextPtr in expandedMap ? expandedMap[nextPtr] : defaultOpen;

        return (
          <div key={k} className="text-xs">
            <div className="flex items-baseline gap-1.5">
              {isComplex ? (
                <button
                  type="button"
                  aria-label={isOpen ? `Collapse ${k}` : `Expand ${k}`}
                  onClick={() => onToggleExpand(nextPtr, isOpen)}
                  className="p-0.5 -ml-1 rounded-xs text-on-surface-variant hover:text-on-surface hover:bg-surface-container shrink-0 self-center"
                >
                  {isOpen ? (
                    <ChevronDown className="w-3 h-3" />
                  ) : (
                    <ChevronRight className="w-3 h-3" />
                  )}
                </button>
              ) : (
                <span className="w-3 shrink-0" aria-hidden="true" />
              )}

              {readOnly ? (
                <span className="font-mono font-medium text-on-surface shrink-0">
                  {k}
                </span>
              ) : (
                <button
                  type="button"
                  onClick={() => onPickPointer(nextPtr)}
                  title={`Select pointer ${nextPtr}`}
                  className="font-mono font-medium text-on-surface hover:text-primary hover:underline shrink-0"
                >
                  {k}
                </button>
              )}
              <span className="text-outline">:</span>

              {!isComplex ? (
                renderScalar(v)
              ) : !isOpen ? (
                <button
                  type="button"
                  onClick={() => onToggleExpand(nextPtr, isOpen)}
                  className="font-mono text-[11px] text-on-surface-variant hover:text-primary px-1 rounded-xs bg-surface-container/60"
                >
                  {summarizeContainer(v)}
                </button>
              ) : (
                <span className="font-mono text-[10.5px] text-outline">
                  {summarizeContainer(v)}
                </span>
              )}
            </div>

            {isComplex && isOpen && (
              <div className="mt-1">
                <TreeBranch
                  value={v}
                  pointer={nextPtr}
                  depth={depth + 1}
                  readOnly={readOnly}
                  visibleCounts={visibleCounts}
                  expandedMap={expandedMap}
                  onToggleExpand={onToggleExpand}
                  onPickPointer={onPickPointer}
                />
              </div>
            )}
          </div>
        );
      })}

      {omittedHere > 0 && (
        <div className="text-[11px] font-mono text-on-surface-variant italic pl-4">
          … {omittedHere.toLocaleString()} more hidden by node budget
        </div>
      )}
    </div>
  );
}

export function StructuredTree({
  value,
  pointer,
  readOnly = false,
  onPickPointer,
}: {
  value: unknown;
  pointer: string;
  readOnly?: boolean;
  onPickPointer: (p: string) => void;
}) {
  const [expandedMap, setExpandedMap] = useState<Record<string, boolean>>({});
  const [nodeBudget, setNodeBudget] = useState(DEFAULT_NODE_BUDGET);

  useEffect(() => {
    setExpandedMap({});
    setNodeBudget(DEFAULT_NODE_BUDGET);
  }, [value]);

  const handleToggleExpand = useCallback(
    (ptr: string, currentlyOpen: boolean) => {
      setExpandedMap((prev) => ({ ...prev, [ptr]: !currentlyOpen }));
    },
    [],
  );

  // Pure precomputation of per-branch node limits (StrictMode-safe)
  const { visibleCounts, truncatedCount, renderedCount } = useMemo(() => {
    const counts = new Map<string, number>();
    let remaining = nodeBudget;
    let truncated = 0;

    const visit = (val: unknown, ptr: string, depth: number) => {
      if (val === null || val === undefined || typeof val !== 'object') return;
      const entries = Array.isArray(val)
        ? val.map((v, i) => [String(i), v] as const)
        : Object.entries(val as Record<string, unknown>);

      const take = Math.min(entries.length, remaining);
      counts.set(ptr, take);
      remaining -= take;
      if (take < entries.length) {
        truncated += entries.length - take;
      }

      const defaultOpen = depth < 2;
      for (let i = 0; i < take; i += 1) {
        const [k, v] = entries[i];
        if (v !== null && typeof v === 'object') {
          const nextPtr = `${ptr}/${escapeJsonPointer(k)}`;
          const isOpen =
            nextPtr in expandedMap ? expandedMap[nextPtr] : defaultOpen;
          if (isOpen) {
            visit(v, nextPtr, depth + 1);
          }
        }
      }
    };

    visit(value, pointer, 0);
    return {
      visibleCounts: counts,
      truncatedCount: truncated,
      renderedCount: nodeBudget - remaining,
    };
  }, [value, pointer, expandedMap, nodeBudget]);

  return (
    <div className="space-y-3">
      <TreeBranch
        value={value}
        pointer={pointer}
        depth={0}
        readOnly={readOnly}
        visibleCounts={visibleCounts}
        expandedMap={expandedMap}
        onToggleExpand={handleToggleExpand}
        onPickPointer={onPickPointer}
      />
      {truncatedCount > 0 && (
        <div className="pt-2 flex items-center gap-2.5 text-xs">
          <span className="font-mono text-[11px] text-on-surface-variant">
            Rendered {renderedCount.toLocaleString()} nodes ({truncatedCount.toLocaleString()} more collapsed)
          </span>
          <button
            type="button"
            onClick={() => setNodeBudget((b) => b + DEFAULT_NODE_BUDGET)}
            className="btn-press px-2.5 py-1 rounded-xs bg-surface-container border border-outline-variant text-primary hover:bg-surface-container-high font-medium text-[11px]"
          >
            Show +{DEFAULT_NODE_BUDGET} nodes
          </button>
        </div>
      )}
    </div>
  );
}
