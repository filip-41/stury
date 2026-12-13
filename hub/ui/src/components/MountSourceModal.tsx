import { useEffect, useState } from 'react';
import { X } from 'lucide-react';
import type { SourceInfo, SourceKind } from '../types';
import {
  CONNECTOR_LIST,
  CONNECTOR_REGISTRY,
} from '../connectors/registry';
import { Modal } from './ui/Modal';

export interface MountSourceModalProps {
  open: boolean;
  workspaceName: string;
  readOnly: boolean;
  onClose: () => void;
  onMountLocal: (body: {
    path: string;
    id?: string;
    schema?: string;
  }) => Promise<SourceInfo>;
  onMounted: (source: SourceInfo) => void;
}

export function MountSourceModal({
  open,
  workspaceName,
  readOnly,
  onClose,
  onMountLocal,
  onMounted,
}: MountSourceModalProps) {
  const [provider, setProvider] = useState<SourceKind>('local');
  const [pathInput, setPathInput] = useState('');
  const [idInput, setIdInput] = useState('');
  const [schemaInput, setSchemaInput] = useState('');
  const [error, setError] = useState<string | null>(null);
  const [connecting, setConnecting] = useState(false);

  useEffect(() => {
    if (!open) return;
    setProvider('local');
    setError(null);
    setConnecting(false);
  }, [open]);

  const activeConnector = CONNECTOR_REGISTRY[provider];

  const handleSubmit = async () => {
    if (readOnly || !activeConnector.supported || connecting) return;
    const rawPath = pathInput.trim();
    if (!rawPath) return;
    setConnecting(true);
    setError(null);
    try {
      const src = await onMountLocal({
        path: rawPath,
        id: idInput.trim() || undefined,
        schema: schemaInput.trim() || undefined,
      });
      setPathInput('');
      setIdInput('');
      setSchemaInput('');
      onMounted(src);
      onClose();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setConnecting(false);
    }
  };

  return (
    <Modal
      open={open}
      onClose={onClose}
      ariaLabelledBy="mount-modal-title"
      maxWidthClassName="max-w-lg"
    >
      <header className="px-4 py-3 border-b border-outline-variant flex items-center justify-between gap-2 shrink-0">
        <h2
          id="mount-modal-title"
          className="font-headline text-title-md font-semibold text-on-surface"
        >
          Mount Source
        </h2>
        <button
          type="button"
          aria-label="Close modal"
          onClick={onClose}
          className="w-8 h-8 rounded-sm text-on-surface-variant hover:text-on-surface hover:bg-surface-container-high flex items-center justify-center transition-colors shrink-0"
        >
          <X className="w-4 h-4" />
        </button>
      </header>

      <div className="p-4 flex flex-col gap-4 overflow-y-auto">
        {readOnly && (
          <div className="p-2.5 rounded-sm bg-warning-container border border-warning/40 text-xs text-on-warning-container">
            Workspace is mounted in read-only mode. Mounting new sources is disabled.
          </div>
        )}

        <div className="flex flex-wrap items-center gap-1">
          {CONNECTOR_LIST.map((conn) => {
            const active = provider === conn.id;
            return (
              <button
                key={conn.id}
                type="button"
                onClick={() => {
                  setProvider(conn.id);
                  setError(null);
                }}
                className={`px-2.5 py-1 rounded-sm text-xs font-medium transition-colors inline-flex items-center gap-1.5 ${
                  active
                    ? 'bg-surface-container-high text-on-surface'
                    : 'text-on-surface-variant hover:text-on-surface'
                }`}
              >
                <span>{conn.label}</span>
                {!conn.supported && (
                  <span className="font-mono text-[10px] text-on-surface-variant/80">
                    soon
                  </span>
                )}
              </button>
            );
          })}
        </div>

        {activeConnector.supported ? (
          <>
            <div className="flex flex-col gap-1">
              <label className="text-xs font-medium text-on-surface-variant">
                Directory Path
              </label>
              <input
                type="text"
                autoFocus
                disabled={readOnly || connecting}
                value={pathInput}
                onChange={(e) => setPathInput(e.target.value)}
                onKeyDown={(e) => {
                  if (e.key === 'Enter') void handleSubmit();
                }}
                placeholder={activeConnector.placeholder}
                aria-label="Local folder path"
                className="w-full bg-surface-container-low border border-outline-variant rounded-sm px-3 py-2 font-mono text-xs text-on-surface focus:outline-none focus:border-primary disabled:opacity-50"
              />
            </div>

            <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
              <div className="flex flex-col gap-1">
                <label className="text-xs font-medium text-on-surface-variant">
                  Virtual Mount ID (optional)
                </label>
                <input
                  type="text"
                  disabled={readOnly || connecting}
                  value={idInput}
                  onChange={(e) => setIdInput(e.target.value)}
                  onKeyDown={(e) => {
                    if (e.key === 'Enter') void handleSubmit();
                  }}
                  placeholder="e.g. finance"
                  className="w-full bg-surface-container-low border border-outline-variant rounded-sm px-2.5 py-1.5 font-mono text-xs text-on-surface focus:outline-none focus:border-primary disabled:opacity-50"
                />
              </div>
              <div className="flex flex-col gap-1">
                <label className="text-xs font-medium text-on-surface-variant">
                  Default Schema (optional)
                </label>
                <input
                  type="text"
                  disabled={readOnly || connecting}
                  value={schemaInput}
                  onChange={(e) => setSchemaInput(e.target.value)}
                  onKeyDown={(e) => {
                    if (e.key === 'Enter') void handleSubmit();
                  }}
                  placeholder="e.g. schemas/budget.json"
                  className="w-full bg-surface-container-low border border-outline-variant rounded-sm px-2.5 py-1.5 font-mono text-xs text-on-surface focus:outline-none focus:border-primary disabled:opacity-50"
                />
              </div>
            </div>

            {error && (
              <div className="px-3 py-2 rounded-sm bg-error-container border border-error/40 text-xs text-on-error-container">
                {error}
              </div>
            )}

            <p className="text-[11px] text-on-surface-variant leading-relaxed">
              {activeConnector.description}
            </p>
          </>
        ) : (
          <div className="py-5 px-3 rounded-sm bg-surface-container-low border border-outline-variant text-center flex flex-col gap-1">
            <span className="text-xs font-medium text-on-surface">
              {activeConnector.label} connector
            </span>
            <span className="text-xs text-on-surface-variant">
              {activeConnector.description}
            </span>
          </div>
        )}
      </div>

      <footer className="px-4 py-3 border-t border-outline-variant bg-surface-container-low flex items-center justify-between gap-2 shrink-0">
        <span className="font-mono text-xs text-secondary truncate">
          {workspaceName}
        </span>
        <div className="flex items-center gap-2 shrink-0">
          <button
            type="button"
            onClick={onClose}
            className="px-3 py-1.5 rounded-sm text-xs text-on-surface-variant hover:text-on-surface font-medium"
          >
            Cancel
          </button>
          <button
            type="button"
            disabled={
              readOnly ||
              connecting ||
              !activeConnector.supported ||
              !pathInput.trim()
            }
            onClick={() => void handleSubmit()}
            className="btn-press px-3.5 py-1.5 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90 disabled:opacity-40"
          >
            {connecting ? 'Mounting...' : 'Mount Folder'}
          </button>
        </div>
      </footer>
    </Modal>
  );
}
