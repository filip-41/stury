import type { DragEvent } from 'react';

export type ShortcutKind =
  | 'pool_view'
  | 'source'
  | 'mcp_view'
  | 'schema_mode'
  | 'saved_query'
  | 'file';

export interface PinnedShortcut {
  id: string;
  kind: ShortcutKind;
  target: string;
  label: string;
  subtitle?: string;
}

export const SHORTCUT_MIME = 'application/x-stury-shortcut';
export const SHORTCUT_REORDER_MIME = 'application/x-stury-shortcut-reorder';

const VALID_KINDS = new Set<ShortcutKind>([
  'pool_view',
  'source',
  'mcp_view',
  'schema_mode',
  'saved_query',
  'file',
]);

function makeShortcutId(kind: ShortcutKind, target: string): string {
  return `${kind}:${target}`;
}

export function createShortcut(
  kind: ShortcutKind,
  target: string,
  label: string,
  subtitle?: string,
): PinnedShortcut {
  return {
    id: makeShortcutId(kind, target),
    kind,
    target,
    label,
    ...(subtitle ? { subtitle } : {}),
  };
}

function storageKey(workspaceKey: string): string {
  return `stury-hub:shortcuts:${workspaceKey}`;
}

function isPinnedShortcut(value: unknown): value is PinnedShortcut {
  if (!value || typeof value !== 'object') return false;
  const obj = value as Record<string, unknown>;
  return (
    typeof obj.id === 'string' &&
    obj.id.length > 0 &&
    typeof obj.kind === 'string' &&
    VALID_KINDS.has(obj.kind as ShortcutKind) &&
    typeof obj.target === 'string' &&
    obj.target.length > 0 &&
    typeof obj.label === 'string' &&
    obj.label.length > 0 &&
    (obj.subtitle === undefined || typeof obj.subtitle === 'string')
  );
}

export function loadPinnedShortcuts(workspaceKey: string): PinnedShortcut[] {
  if (typeof window === 'undefined' || !window.localStorage) return [];
  try {
    const raw = window.localStorage.getItem(storageKey(workspaceKey));
    if (!raw) return [];
    const parsed = JSON.parse(raw) as unknown;
    if (!Array.isArray(parsed)) return [];
    const seen = new Set<string>();
    const valid: PinnedShortcut[] = [];
    for (const item of parsed) {
      if (isPinnedShortcut(item) && !seen.has(item.id)) {
        seen.add(item.id);
        valid.push(item);
      }
    }
    return valid;
  } catch {
    return [];
  }
}

export function savePinnedShortcuts(
  workspaceKey: string,
  shortcuts: PinnedShortcut[],
): void {
  if (typeof window === 'undefined' || !window.localStorage) return;
  try {
    window.localStorage.setItem(
      storageKey(workspaceKey),
      JSON.stringify(shortcuts),
    );
  } catch {
    // Ignore storage quota or private-mode errors
  }
}

export function serializeShortcutDrag(
  dataTransfer: DataTransfer,
  shortcut: PinnedShortcut,
): void {
  dataTransfer.effectAllowed = 'copyMove';
  dataTransfer.setData(SHORTCUT_MIME, JSON.stringify(shortcut));
  dataTransfer.setData('text/plain', shortcut.label);
}

export function parseShortcutDrag(
  dataTransfer: DataTransfer,
): PinnedShortcut | null {
  try {
    const raw = dataTransfer.getData(SHORTCUT_MIME);
    if (!raw) return null;
    const parsed = JSON.parse(raw) as unknown;
    return isPinnedShortcut(parsed) ? parsed : null;
  } catch {
    return null;
  }
}

export function shortcutDragProps(
  enabled: boolean,
  shortcut: PinnedShortcut,
  onDragStateChange?: (dragging: boolean) => void,
  onBeforeDrag?: () => void,
) {
  if (!enabled) return {};
  return {
    draggable: true,
    onDragStart: (e: DragEvent) => {
      onBeforeDrag?.();
      serializeShortcutDrag(e.dataTransfer, shortcut);
      onDragStateChange?.(true);
    },
    onDragEnd: () => onDragStateChange?.(false),
  };
}

const SHORTCUT_SECTION_LABELS: Record<ShortcutKind, string> = {
  pool_view: 'Pool',
  source: 'Source',
  mcp_view: 'MCP',
  schema_mode: 'Schemas',
  saved_query: 'Query',
  file: 'File',
};

export function shortcutTooltip(shortcut: PinnedShortcut): string {
  const ctx = SHORTCUT_SECTION_LABELS[shortcut.kind];
  const base =
    shortcut.subtitle && shortcut.subtitle !== shortcut.label
      ? `${shortcut.label} (${shortcut.subtitle})`
      : `${shortcut.label} (${ctx})`;
  return `${base} — right-click to unpin`;
}
