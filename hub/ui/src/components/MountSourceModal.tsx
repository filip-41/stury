import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  ArrowUp,
  ChevronRight,
  Eye,
  EyeOff,
  Folder,
  FolderRoot,
  Home,
  Loader2,
  X,
} from 'lucide-react';
import type {
  DirectoryBrowseResponse,
  SourceInfo,
  SourceKind,
} from '../types';
import { browseDirectories } from '../api';
import {
  CONNECTOR_LIST,
  CONNECTOR_REGISTRY,
} from '../connectors/registry';
import { Modal } from './ui/Modal';

export interface MountSourceModalProps {
  open: boolean;
  workspaceName: string;
  workspaceRoot?: string;
  readOnly: boolean;
  onClose: () => void;
  onMountLocal: (body: {
    path: string;
    id?: string;
    schema?: string;
  }) => Promise<SourceInfo>;
  onMounted: (source: SourceInfo) => void;
}

interface BreadcrumbSegment {
  label: string;
  path: string;
}

function parsePathBreadcrumbs(dirPath: string): BreadcrumbSegment[] {
  if (!dirPath) return [];
  const isWindows = /^[A-Za-z]:[\\/]/.test(dirPath);
  if (isWindows) {
    const drive = dirPath.slice(0, 2);
    const rest = dirPath.slice(2).replace(/^[/\\]+/, '');
    const parts = rest ? rest.split(/[/\\]+/).filter(Boolean) : [];
    const segs: BreadcrumbSegment[] = [{ label: `${drive}\\`, path: `${drive}\\` }];
    let acc = drive;
    for (const part of parts) {
      acc = `${acc}\\${part}`;
      segs.push({ label: part, path: acc });
    }
    return segs;
  }

  const normalized = dirPath.replace(/\/+/g, '/');
  if (normalized === '/') return [{ label: '/', path: '/' }];
  const parts = normalized.replace(/^\/|\/$/g, '').split('/').filter(Boolean);
  const segs: BreadcrumbSegment[] = [{ label: '/', path: '/' }];
  let acc = '';
  for (const part of parts) {
    acc += `/${part}`;
    segs.push({ label: part, path: acc });
  }
  return segs;
}

export function MountSourceModal({
  open,
  workspaceName,
  workspaceRoot,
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

  const [showHidden, setShowHidden] = useState(false);
  const [browseData, setBrowseData] = useState<DirectoryBrowseResponse | null>(
    null,
  );
  const [browseLoading, setBrowseLoading] = useState(false);
  const [browseError, setBrowseError] = useState<string | null>(null);

  const browseAbortRef = useRef<AbortController | null>(null);
  const browseSeqRef = useRef(0);
  const debounceRef = useRef<number | null>(null);

  const clearPendingBrowse = useCallback(() => {
    if (debounceRef.current !== null) {
      window.clearTimeout(debounceRef.current);
      debounceRef.current = null;
    }
    browseAbortRef.current?.abort();
    browseAbortRef.current = null;
  }, []);

  const loadDirectory = useCallback(
    async (
      targetPath?: string,
      hidden = false,
    ): Promise<DirectoryBrowseResponse | null> => {
      browseAbortRef.current?.abort();
      const ctrl = new AbortController();
      browseAbortRef.current = ctrl;
      const seq = ++browseSeqRef.current;

      setBrowseLoading(true);
      setBrowseError(null);
      try {
        const res = await browseDirectories(targetPath, hidden, ctrl.signal);
        if (ctrl.signal.aborted || seq !== browseSeqRef.current) return null;
        setBrowseData(res);
        return res;
      } catch (e) {
        if (ctrl.signal.aborted || seq !== browseSeqRef.current) return null;
        setBrowseError(e instanceof Error ? e.message : String(e));
        return null;
      } finally {
        if (!ctrl.signal.aborted && seq === browseSeqRef.current) {
          setBrowseLoading(false);
        }
      }
    },
    [],
  );

  // Reset & auto-fetch default directory when modal opens for local provider
  useEffect(() => {
    if (!open) {
      clearPendingBrowse();
      setBrowseData(null);
      setBrowseError(null);
      return;
    }
    setProvider('local');
    setError(null);
    setConnecting(false);
    setBrowseError(null);
    if (!readOnly) {
      void loadDirectory(undefined, showHidden);
    }
    return clearPendingBrowse;
    // Intentionally only trigger initial browse on open state change
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open, readOnly]);

  const handlePathTyping = (nextValue: string) => {
    setPathInput(nextValue);
    setError(null);
    if (debounceRef.current !== null) {
      window.clearTimeout(debounceRef.current);
    }
    debounceRef.current = window.setTimeout(() => {
      debounceRef.current = null;
      void loadDirectory(nextValue.trim() || undefined, showHidden);
    }, 160);
  };

  const handleNavigateDirectory = (
    targetPath: string,
    updateInput = true,
  ) => {
    if (debounceRef.current !== null) {
      window.clearTimeout(debounceRef.current);
      debounceRef.current = null;
    }
    setError(null);
    if (updateInput) setPathInput(targetPath);
    void loadDirectory(targetPath, showHidden).then((res) => {
      if (res && !updateInput) setPathInput(res.current);
    });
  };

  const handleToggleHidden = () => {
    const next = !showHidden;
    setShowHidden(next);
    if (debounceRef.current !== null) {
      window.clearTimeout(debounceRef.current);
      debounceRef.current = null;
    }
    const lookupPath = pathInput.trim() || browseData?.current || undefined;
    void loadDirectory(lookupPath, next);
  };

  const activeConnector = CONNECTOR_REGISTRY[provider];

  const resolvedWorkspaceRoot = browseData?.workspace_root || workspaceRoot || '';
  const resolvedHome = browseData?.home || '';
  const resolvedParent = browseData?.parent ?? null;
  const breadcrumbs = useMemo(
    () => parsePathBreadcrumbs(browseData?.current ?? ''),
    [browseData?.current],
  );
  const entries = browseData?.entries ?? [];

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
      maxWidthClassName="max-w-xl"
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

      <div className="p-4 flex flex-col gap-3.5 overflow-y-auto">
        {readOnly && (
          <div className="p-2.5 rounded-sm bg-warning-container border border-warning/40 text-xs text-on-warning-container">
            Workspace is mounted in read-only mode. Mounting new sources is
            disabled.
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
                  if (
                    conn.id === 'local' &&
                    !readOnly &&
                    !browseData &&
                    !browseError &&
                    !browseLoading
                  ) {
                    void loadDirectory(pathInput.trim() || undefined, showHidden);
                  }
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
              <div className="flex items-center justify-between gap-2">
                <label
                  htmlFor="mount-directory-path"
                  className="text-xs font-medium text-on-surface-variant"
                >
                  Directory Path
                </label>
                {browseLoading && (
                  <span className="inline-flex items-center gap-1 text-[11px] text-on-surface-variant">
                    <Loader2 className="w-3 h-3 animate-spin" />
                    <span>Browsing</span>
                  </span>
                )}
              </div>
              <input
                id="mount-directory-path"
                type="text"
                autoFocus
                disabled={readOnly || connecting}
                value={pathInput}
                onChange={(e) => handlePathTyping(e.target.value)}
                onKeyDown={(e) => {
                  if (e.key === 'Enter') void handleSubmit();
                }}
                placeholder={activeConnector.placeholder}
                aria-label="Local folder path"
                className="w-full bg-surface-container-low border border-outline-variant rounded-sm px-3 py-2 font-mono text-xs text-on-surface focus:outline-none focus:border-primary disabled:opacity-50"
              />
            </div>

            {/* Embedded Interactive Directory Lookup Panel */}
            <div className="rounded-sm border border-outline-variant bg-surface overflow-hidden flex flex-col">
              {/* Top Bar: Quick Jumps + Breadcrumb + Hidden Toggle */}
              <div className="px-2.5 py-2 border-b border-outline-variant/70 bg-surface-container-low/60 space-y-1.5">
                <div className="flex flex-wrap items-center justify-between gap-1.5">
                  <div className="flex items-center gap-1">
                    <button
                      type="button"
                      disabled={readOnly || connecting}
                      onClick={() =>
                        handleNavigateDirectory(resolvedHome || '~', Boolean(resolvedHome))
                      }
                      className="inline-flex items-center gap-1 px-2 py-0.5 rounded-xs text-[11px] text-on-surface-variant hover:text-on-surface hover:bg-surface-container transition-colors disabled:opacity-40"
                    >
                      <Home className="w-3 h-3" />
                      <span>Home</span>
                    </button>
                    <button
                      type="button"
                      disabled={readOnly || connecting || !resolvedWorkspaceRoot}
                      onClick={() =>
                        resolvedWorkspaceRoot &&
                        handleNavigateDirectory(resolvedWorkspaceRoot, true)
                      }
                      className="inline-flex items-center gap-1 px-2 py-0.5 rounded-xs text-[11px] text-on-surface-variant hover:text-on-surface hover:bg-surface-container transition-colors disabled:opacity-40"
                    >
                      <FolderRoot className="w-3 h-3" />
                      <span>Workspace</span>
                    </button>
                    <button
                      type="button"
                      disabled={readOnly || connecting || !resolvedParent}
                      onClick={() =>
                        resolvedParent &&
                        handleNavigateDirectory(resolvedParent, true)
                      }
                      className="inline-flex items-center gap-1 px-2 py-0.5 rounded-xs text-[11px] text-on-surface-variant hover:text-on-surface hover:bg-surface-container transition-colors disabled:opacity-40"
                    >
                      <ArrowUp className="w-3 h-3" />
                      <span>Up ..</span>
                    </button>
                  </div>

                  <button
                    type="button"
                    disabled={readOnly || connecting}
                    onClick={handleToggleHidden}
                    aria-pressed={showHidden}
                    className={`inline-flex items-center gap-1 px-2 py-0.5 rounded-xs text-[11px] transition-colors disabled:opacity-40 ${
                      showHidden
                        ? 'bg-surface-container text-on-surface'
                        : 'text-on-surface-variant hover:text-on-surface hover:bg-surface-container'
                    }`}
                  >
                    {showHidden ? (
                      <Eye className="w-3 h-3 text-primary" />
                    ) : (
                      <EyeOff className="w-3 h-3" />
                    )}
                    <span>Hidden</span>
                  </button>
                </div>

                {/* Clickable Breadcrumb Trail */}
                {breadcrumbs.length > 0 && (
                  <nav
                    aria-label="Directory path"
                    className="flex items-center gap-0.5 overflow-x-auto no-scrollbar font-mono text-[11px] text-on-surface-variant pt-0.5"
                  >
                    {breadcrumbs.map((seg, i) => {
                      const isLast = i === breadcrumbs.length - 1;
                      return (
                        <span
                          key={seg.path}
                          className="inline-flex items-center gap-0.5 shrink-0"
                        >
                          {i > 0 && (
                            <ChevronRight className="w-3 h-3 text-outline shrink-0" />
                          )}
                          <button
                            type="button"
                            disabled={readOnly || connecting}
                            onClick={() =>
                              handleNavigateDirectory(seg.path, true)
                            }
                            className={`px-1 py-0.5 rounded-xs transition-colors ${
                              isLast
                                ? 'text-on-surface font-medium hover:bg-surface-container'
                                : 'text-on-surface-variant hover:text-on-surface hover:bg-surface-container'
                            }`}
                          >
                            {seg.label}
                          </button>
                        </span>
                      );
                    })}
                  </nav>
                )}
              </div>

              {/* Scrollable Directory Entries */}
              <div className="max-h-56 min-h-[120px] overflow-y-auto divide-y divide-outline-variant/40">
                {browseError ? (
                  <div className="px-3 py-6 text-center text-xs text-on-surface-variant space-y-1">
                    <div className="text-error/90 font-mono text-[11px]">
                      {browseError}
                    </div>
                    <div className="text-[11px] text-on-surface-variant/80">
                      Continue typing a valid directory path or jump back to
                      Home / Workspace.
                    </div>
                  </div>
                ) : browseLoading && !browseData ? (
                  <div className="p-3 space-y-2">
                    <div className="h-4 w-1/2 rounded-xs animate-shimmer" />
                    <div className="h-4 w-2/3 rounded-xs animate-shimmer" />
                    <div className="h-4 w-2/5 rounded-xs animate-shimmer" />
                  </div>
                ) : entries.length === 0 ? (
                  <div className="px-3 py-8 text-center text-xs text-on-surface-variant">
                    {browseData?.prefix_filter
                      ? `No folders matching "${browseData.prefix_filter}"`
                      : 'No subdirectories in this folder'}
                  </div>
                ) : (
                  <>
                    {entries.map((entry) => {
                      const selected = pathInput.trim() === entry.path;
                      return (
                        <button
                          key={entry.path}
                          type="button"
                          disabled={readOnly || connecting}
                          onClick={() =>
                            handleNavigateDirectory(entry.path, true)
                          }
                          title={entry.path}
                          className={`w-full px-3 py-2 flex items-center justify-between gap-2 text-left text-xs transition-colors disabled:opacity-50 ${
                            selected
                              ? 'bg-surface-container text-primary'
                              : 'text-on-surface hover:bg-surface-container-low/80'
                          }`}
                        >
                          <span className="flex items-center gap-2 min-w-0">
                            <Folder
                              className={`w-3.5 h-3.5 shrink-0 ${
                                selected
                                  ? 'text-primary'
                                  : 'text-on-surface-variant'
                              }`}
                            />
                            <span className="font-mono text-xs truncate">
                              {entry.name}
                            </span>
                          </span>
                          {entry.is_mounted && (
                            <span className="font-mono text-[10.5px] text-on-surface-variant shrink-0">
                              mounted
                            </span>
                          )}
                        </button>
                      );
                    })}
                    {browseData?.truncated && (
                      <div className="px-3 py-2 text-[11px] font-mono text-on-surface-variant/80 text-center bg-surface-container-low/40">
                        Showing first {entries.length} folders — type above to
                        filter
                      </div>
                    )}
                  </>
                )}
              </div>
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
        <span className="font-mono text-xs text-on-surface-variant truncate">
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
