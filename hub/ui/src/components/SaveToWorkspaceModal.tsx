import { useEffect, useRef, useState } from 'react';
import { AlertTriangle, FilePlus2, FolderOpen, Save, X } from 'lucide-react';
import { ApiClientError, formatBytes, saveFile } from '../api';
import type { SaveFileResponse } from '../types';
import { Modal } from './ui/Modal';

export interface SaveToWorkspaceModalProps {
  open: boolean;
  title?: string;
  suggestedPath: string;
  content: string;
  isBase64?: boolean;
  byteLen?: number;
  readOnly?: boolean;
  onClose: () => void;
  onSaved: (res: SaveFileResponse, openInTab: boolean) => void;
}

export function SaveToWorkspaceModal({
  open,
  title = 'Save to Workspace',
  suggestedPath,
  content,
  isBase64 = false,
  byteLen,
  readOnly = false,
  onClose,
  onSaved,
}: SaveToWorkspaceModalProps) {
  const [pathInput, setPathInput] = useState(suggestedPath);
  const [saving, setSaving] = useState(false);
  const [conflictMsg, setConflictMsg] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [openAfterSave, setOpenAfterSave] = useState(true);
  const abortRef = useRef<AbortController | null>(null);

  useEffect(() => {
    if (!open) {
      abortRef.current?.abort();
      abortRef.current = null;
      return;
    }
    setPathInput(suggestedPath);
    setConflictMsg(null);
    setError(null);
    setSaving(false);
    return () => {
      abortRef.current?.abort();
      abortRef.current = null;
    };
  }, [open, suggestedPath]);

  const normalizedTarget = pathInput.trim().replace(/^\/+/, '');
  const isInvalidSlashOnly =
    pathInput.trim().length > 0 && normalizedTarget.length === 0;

  const submit = async (overwrite: boolean) => {
    if (!normalizedTarget || readOnly || saving) return;
    abortRef.current?.abort();
    const ctrl = new AbortController();
    abortRef.current = ctrl;

    setSaving(true);
    setError(null);
    try {
      const res = await saveFile(
        {
          path: normalizedTarget,
          content,
          is_base64: isBase64,
          overwrite,
        },
        ctrl.signal,
      );
      if (ctrl.signal.aborted) return;
      setConflictMsg(null);
      onSaved(res, openAfterSave);
      onClose();
    } catch (e) {
      if (ctrl.signal.aborted) return;
      if (e instanceof ApiClientError && e.status === 409) {
        setConflictMsg(
          e.message ||
            `File "${normalizedTarget}" already exists in the workspace.`,
        );
      } else {
        setConflictMsg(null);
        setError(e instanceof Error ? e.message : String(e));
      }
    } finally {
      if (!ctrl.signal.aborted) setSaving(false);
    }
  };

  return (
    <Modal
      open={open}
      onClose={onClose}
      ariaLabelledBy="save-ws-modal-title"
      maxWidthClassName="max-w-md"
    >
      <header className="px-4 py-3 border-b border-outline-variant flex items-center justify-between gap-2 shrink-0">
        <div className="flex items-center gap-2 min-w-0">
          <FilePlus2 className="w-4 h-4 text-primary shrink-0" />
          <h2
            id="save-ws-modal-title"
            className="font-headline text-title-md font-semibold text-on-surface truncate"
          >
            {title}
          </h2>
        </div>
        <button
          type="button"
          aria-label="Close save dialog"
          onClick={onClose}
          className="w-8 h-8 rounded-sm text-on-surface-variant hover:text-on-surface hover:bg-surface-container-high flex items-center justify-center transition-colors shrink-0"
        >
          <X className="w-4 h-4" />
        </button>
      </header>

      <div className="p-4 space-y-3.5 overflow-y-auto">
        {readOnly && (
          <div className="p-2.5 rounded-sm bg-warning-container border border-warning/40 text-xs text-on-warning-container">
            Workspace is mounted in read-only mode. Saving files is disabled.
          </div>
        )}

        <div className="space-y-1.5">
          <label
            htmlFor="save-ws-path"
            className="block font-label text-label-sm text-on-surface-variant"
          >
            Workspace Path
          </label>
          <input
            id="save-ws-path"
            type="text"
            autoFocus
            disabled={readOnly || saving}
            value={pathInput}
            onChange={(e) => {
              setPathInput(e.target.value);
              if (conflictMsg) setConflictMsg(null);
              if (error) setError(null);
            }}
            onKeyDown={(e) => {
              if (e.key === 'Enter' && !conflictMsg && normalizedTarget) {
                void submit(false);
              }
            }}
            placeholder="e.g. exports/cities.yaml"
            className="w-full px-3 py-2 rounded-sm bg-surface-container-low border border-outline-variant font-mono text-xs text-on-surface placeholder:text-on-surface-variant/60 focus:outline-none focus:border-primary"
          />
          {isInvalidSlashOnly && (
            <div className="text-[11px] text-error">
              Please enter a relative file path (cannot be empty or &quot;/&quot;).
            </div>
          )}
          <div className="flex items-center justify-between text-[11px] text-on-surface-variant">
            <span>Relative to workspace root (subfolders created automatically)</span>
            {byteLen !== undefined && (
              <span className="font-mono tabular-nums shrink-0 ml-2">
                {formatBytes(byteLen)}
              </span>
            )}
          </div>
        </div>

        <label className="inline-flex items-center gap-2 text-xs text-on-surface-variant cursor-pointer select-none">
          <input
            type="checkbox"
            checked={openAfterSave}
            onChange={(e) => setOpenAfterSave(e.target.checked)}
            className="accent-primary rounded-xs"
          />
          <FolderOpen className="w-3.5 h-3.5 text-primary/80" />
          <span>Open saved file in Workspace Files tab</span>
        </label>

        {conflictMsg && (
          <div className="p-3 rounded-sm bg-warning-container/90 border border-warning/45 text-xs text-on-warning-container space-y-2">
            <div className="flex items-start gap-2">
              <AlertTriangle className="w-4 h-4 text-warning shrink-0 mt-0.5" />
              <div>
                <div className="font-semibold">File already exists</div>
                <div className="mt-0.5 opacity-90">{conflictMsg}</div>
              </div>
            </div>
            <div className="flex items-center justify-end gap-2 pt-1">
              <button
                type="button"
                onClick={() => setConflictMsg(null)}
                className="px-2.5 py-1 rounded-sm bg-surface/60 text-on-surface hover:bg-surface text-xs font-medium"
              >
                Rename
              </button>
              <button
                type="button"
                disabled={saving || !normalizedTarget}
                onClick={() => void submit(true)}
                className="btn-press px-3 py-1 rounded-sm bg-warning text-on-warning text-xs font-semibold hover:opacity-90 disabled:opacity-40"
              >
                {saving ? 'Overwriting...' : 'Overwrite File'}
              </button>
            </div>
          </div>
        )}

        {error && (
          <div className="p-2.5 rounded-sm bg-error-container border border-error/40 text-xs font-mono text-on-error-container">
            {error}
          </div>
        )}
      </div>

      <footer className="px-4 py-3 border-t border-outline-variant bg-surface-container-low flex items-center justify-end gap-2 shrink-0">
        <button
          type="button"
          onClick={onClose}
          className="px-3 py-1.5 rounded-sm text-xs font-medium text-on-surface-variant hover:text-on-surface transition-colors"
        >
          Cancel
        </button>
        <button
          type="button"
          disabled={
            readOnly || saving || !normalizedTarget || Boolean(conflictMsg)
          }
          onClick={() => void submit(false)}
          className="btn-press inline-flex items-center gap-1.5 px-3.5 py-1.5 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90 disabled:opacity-40"
        >
          <Save className="w-3.5 h-3.5" />
          {saving ? 'Saving...' : 'Save File'}
        </button>
      </footer>
    </Modal>
  );
}
