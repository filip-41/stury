import { useEffect, useMemo, useState } from 'react';
import { ChevronLeft, ChevronRight, Search } from 'lucide-react';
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
  if (typeof original === 'number') {
    const n = Number(raw);
    if (raw.trim() !== '' && !Number.isNaN(n)) return n;
  }
  if (typeof original === 'boolean') {
    if (raw.trim() === 'true') return true;
    if (raw.trim() === 'false') return false;
  }
  if (raw.trim() === 'null') return null;
  return raw;
}

function formatCellValue(val: unknown): string {
  if (val === null || val === undefined) return '';
  if (typeof val === 'object') return JSON.stringify(val);
  return String(val);
}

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
    value: string;
    original: unknown;
  } | null>(null);
  const [rowSearch, setRowSearch] = useState('');

  // Reset inline edit & search filter whenever path, sheet, table, or page changes
  useEffect(() => {
    setEditingCell(null);
    setRowSearch('');
  }, [data?.path, activeSheet, activeTable, offset]);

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

    const commitCell = () => {
      if (!editingCell) return;
      const parsed = parseCellInput(editingCell.value, editingCell.original);
      if (JSON.stringify(parsed) === JSON.stringify(editingCell.original)) {
        onUnstageOp(editingCell.pointer);
      } else {
        onStageOp({
          id: editingCell.pointer,
          op: 'set',
          pointer: editingCell.pointer,
          value: parsed,
          label: `${editingCell.pointer} = ${JSON.stringify(parsed)}`,
        });
      }
      setEditingCell(null);
    };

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
                        <span className="text-[9px] font-mono px-1 rounded-xs bg-secondary-container text-on-secondary-container border border-secondary/35">
                          fx
                        </span>
                      )}
                      {sh.hidden && (
                        <span className="text-[9px] uppercase px-1 rounded-xs bg-warning-container text-on-warning-container border border-warning/30">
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
            <thead className="sticky top-0 z-10 bg-surface-container-low border-b border-outline-variant">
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
                                  value: formatCellValue(displayVal),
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
                              <input
                                autoFocus
                                value={editingCell.value}
                                onChange={(e) =>
                                  setEditingCell({
                                    ...editingCell,
                                    value: e.target.value,
                                  })
                                }
                                onBlur={commitCell}
                                onKeyDown={(e) => {
                                  if (e.key === 'Enter') commitCell();
                                  if (e.key === 'Escape') setEditingCell(null);
                                }}
                                className="w-full bg-surface-container-high px-1 py-0.5 -mx-1 -my-0.5 rounded-xs border border-primary outline-none text-on-surface font-mono text-[12px]"
                              />
                            ) : (
                              <span className="inline-flex items-center gap-1.5 max-w-full">
                                {formulaDisplay && (
                                  <span
                                    className="text-[9px] font-semibold px-1 py-0.2 rounded-xs bg-secondary-container text-secondary border border-secondary/35 shrink-0"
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
              className="btn-press inline-flex items-center gap-1 px-2.5 py-1 rounded-sm border border-outline-variant bg-surface-container text-on-surface hover:bg-surface-container-high disabled:opacity-40 disabled:cursor-not-allowed"
            >
              <ChevronLeft className="w-3.5 h-3.5" />
              <span>Prev</span>
            </button>
            <button
              type="button"
              disabled={!hasNext}
              onClick={() => onPageChange(offset + limit)}
              className="btn-press inline-flex items-center gap-1 px-2.5 py-1 rounded-sm border border-outline-variant bg-surface-container text-on-surface hover:bg-surface-container-high disabled:opacity-40 disabled:cursor-not-allowed"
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
  if (value === null || value === undefined) {
    return (
      <span className="font-mono text-xs text-outline italic">null</span>
    );
  }
  if (typeof value !== 'object') {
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
  const entries = Array.isArray(value)
    ? value.map((v, i) => [String(i), v] as const)
    : Object.entries(value as Record<string, unknown>);
  const MAX_PREVIEW_ITEMS = 200;
  const visible = entries.slice(0, MAX_PREVIEW_ITEMS);
  const hiddenCount = entries.length - visible.length;

  return (
    <div className="space-y-1.5 border-l border-outline-variant pl-3.5">
      {visible.map(([k, v]) => {
        const nextPtr = `${pointer}/${escapeJsonPointer(k)}`;
        const isComplex = v !== null && typeof v === 'object';
        return (
          <div key={k} className="text-xs">
            <div className="flex items-baseline gap-2">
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
              {!isComplex && (
                <StructuredTree
                  value={v}
                  pointer={nextPtr}
                  readOnly={readOnly}
                  onPickPointer={onPickPointer}
                />
              )}
            </div>
            {isComplex && (
              <div className="mt-1">
                <StructuredTree
                  value={v}
                  pointer={nextPtr}
                  readOnly={readOnly}
                  onPickPointer={onPickPointer}
                />
              </div>
            )}
          </div>
        );
      })}
      {hiddenCount > 0 && (
        <div className="text-[11px] font-mono text-on-surface-variant italic">
          ... {hiddenCount.toLocaleString()} more
        </div>
      )}
    </div>
  );
}
