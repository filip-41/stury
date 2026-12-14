import { useEffect, useMemo, useRef, useState } from 'react';
import type {
  AccessLevel,
  ExposureRule,
  FileEntry,
  McpConfigResponse,
  SourceInfo,
  WorkspaceInfo,
} from '../types';
import type { SourceTypeFilter } from '../connectors/registry';
import { IndexedFilesCatalog } from './pool/IndexedFilesCatalog';
import { PoolDashboard } from './pool/PoolDashboard';
import { SourceConfigView } from './pool/SourceConfigView';
import { SourcesList } from './pool/SourcesList';
import {
  ruleSourceKey,
  type FormatDistributionItem,
  type PoolViewId,
} from './pool/poolUtils';

export type { PoolViewId };

interface KnowledgePoolViewProps {
  workspace: WorkspaceInfo | null;
  workspaceError?: string | null;
  files: FileEntry[];
  schemaFiles: FileEntry[];
  sources: SourceInfo[];
  rules: ExposureRule[];
  mcpConfig: McpConfigResponse | null;
  poolView: PoolViewId;
  selectedSourceId: string | null;
  onNavigatePool: (view: PoolViewId, sourceId?: string | null) => void;
  onJumpMcp: (sub: 'gateway' | 'activity') => void;
  onOpenConnectModal: () => void;
  sseConnected: boolean;
  onSyncAll: () => Promise<void> | void;
  onSyncSource: (id: string) => Promise<void> | void;
  onToggleSourcePause: (source: SourceInfo) => Promise<void> | void;
  onRemoveSource: (id: string) => Promise<boolean>;
  onToggleAutoSync: () => Promise<void> | void;
  onCycleRuleAccess: (rule: ExposureRule) => Promise<void> | void;
  onAddRule: (body: {
    pattern: string;
    source: string;
    source_id?: string | null;
    access: AccessLevel;
    schema?: string;
  }) => Promise<void> | void;
  onUpdateRule: (
    id: string,
    body: {
      pattern?: string;
      source?: string;
      source_id?: string | null;
      access?: AccessLevel;
      schema?: string | null;
    },
  ) => Promise<void> | void;
  onDeleteRule: (id: string) => Promise<void> | void;
  onToggleFileAccess: (file: FileEntry) => Promise<void> | void;
  onOpenFile: (path: string) => void;
  onQueryFile: (path: string) => void;
  onValidateFile: (path: string) => void;
  onBrowseSource: (sourceId: string) => void;
  onQuerySource: (sourceId: string) => void;
  onNotify: (title: string, detail?: string) => void;
}

export function KnowledgePoolView({
  workspace,
  workspaceError = null,
  files,
  schemaFiles,
  sources,
  rules,
  mcpConfig,
  poolView,
  selectedSourceId,
  onNavigatePool,
  onJumpMcp,
  onOpenConnectModal,
  sseConnected,
  onSyncAll,
  onSyncSource,
  onToggleSourcePause,
  onRemoveSource,
  onToggleAutoSync,
  onCycleRuleAccess,
  onAddRule,
  onUpdateRule,
  onDeleteRule,
  onToggleFileAccess,
  onOpenFile,
  onQueryFile,
  onValidateFile,
  onBrowseSource,
  onQuerySource,
  onNotify,
}: KnowledgePoolViewProps) {
  const [syncingAll, setSyncingAll] = useState(false);
  const [syncingIds, setSyncingIds] = useState<Record<string, boolean>>({});
  const [sourceFilter, setSourceFilter] = useState<SourceTypeFilter>('all');
  const [formatFilter, setFormatFilter] = useState<string>('all');
  const timersRef = useRef<number[]>([]);

  const readOnly = workspace?.read_only ?? false;
  const autoSync = mcpConfig?.auto_sync ?? workspace?.auto_sync ?? true;

  const scheduleTimeout = (fn: () => void, ms: number) => {
    const id = window.setTimeout(() => {
      timersRef.current = timersRef.current.filter((t) => t !== id);
      fn();
    }, ms);
    timersRef.current.push(id);
  };

  useEffect(() => {
    return () => {
      for (const id of timersRef.current) window.clearTimeout(id);
      timersRef.current = [];
    };
  }, []);

  const sizeBySource = useMemo(() => {
    const map = new Map<string, number>();
    for (const f of files) {
      map.set(f.source_id, (map.get(f.source_id) ?? 0) + (f.size || 0));
    }
    return map;
  }, [files]);

  const ruleCountBySource = useMemo(() => {
    const counts = new Map<string, number>();
    for (const r of rules) {
      const sk = ruleSourceKey(r);
      counts.set(sk, (counts.get(sk) ?? 0) + 1);
    }
    return counts;
  }, [rules]);

  const formatDistribution = useMemo<FormatDistributionItem[]>(() => {
    const counts = new Map<string, { count: number; bytes: number }>();
    for (const f of files) {
      const base = f.format.split(':')[0].toLowerCase();
      const prev = counts.get(base) ?? { count: 0, bytes: 0 };
      prev.count += 1;
      prev.bytes += f.size || 0;
      counts.set(base, prev);
    }
    return Array.from(counts.entries())
      .map(([fmt, stats]) => ({ fmt, ...stats }))
      .sort((a, b) => b.count - a.count || a.fmt.localeCompare(b.fmt));
  }, [files]);

  const enabledMcpTools =
    workspace?.mcp_enabled_tools ?? mcpConfig?.enabled_tools.length ?? 0;
  const totalMcpTools =
    workspace?.mcp_total_tools ?? mcpConfig?.tools.length ?? enabledMcpTools;

  const activeSource = useMemo(
    () =>
      selectedSourceId
        ? (sources.find((s) => s.id === selectedSourceId) ?? null)
        : null,
    [sources, selectedSourceId],
  );

  const triggerSyncAll = () => {
    setSyncingAll(true);
    void Promise.resolve(onSyncAll()).finally(() => {
      scheduleTimeout(() => setSyncingAll(false), 450);
    });
  };

  const triggerSourceSync = (id: string) => {
    setSyncingIds((prev) => ({ ...prev, [id]: true }));
    void Promise.resolve(onSyncSource(id)).finally(() => {
      scheduleTimeout(() => {
        setSyncingIds((prev) => ({ ...prev, [id]: false }));
      }, 450);
    });
  };

  if (poolView === 'dashboard') {
    return (
      <PoolDashboard
        initialLoading={workspace === null && !workspaceError}
        workspace={workspace}
        mcpConfig={mcpConfig}
        files={files}
        schemaFiles={schemaFiles}
        sources={sources}
        rules={rules}
        formatDistribution={formatDistribution}
        sizeBySource={sizeBySource}
        ruleCountBySource={ruleCountBySource}
        enabledMcpTools={enabledMcpTools}
        totalMcpTools={totalMcpTools}
        readOnly={readOnly}
        autoSync={autoSync}
        sseConnected={sseConnected}
        syncingAll={syncingAll}
        onTriggerSyncAll={triggerSyncAll}
        onOpenConnectModal={onOpenConnectModal}
        onNavigatePool={onNavigatePool}
        onSelectFormatFilter={setFormatFilter}
        onJumpMcp={onJumpMcp}
      />
    );
  }

  if (poolView === 'sources') {
    return (
      <SourcesList
        sources={sources}
        fileCount={files.length}
        sizeBySource={sizeBySource}
        ruleCountBySource={ruleCountBySource}
        sourceFilter={sourceFilter}
        readOnly={readOnly}
        autoSync={autoSync}
        sseConnected={sseConnected}
        syncingAll={syncingAll}
        syncingIds={syncingIds}
        onSourceFilterChange={setSourceFilter}
        onToggleAutoSync={onToggleAutoSync}
        onTriggerSyncAll={triggerSyncAll}
        onTriggerSourceSync={triggerSourceSync}
        onToggleSourcePause={onToggleSourcePause}
        onRemoveSource={onRemoveSource}
        onOpenConnectModal={onOpenConnectModal}
        onNavigatePool={onNavigatePool}
      />
    );
  }

  if (poolView === 'files') {
    return (
      <IndexedFilesCatalog
        files={files}
        sources={sources}
        formatDistribution={formatDistribution}
        formatFilter={formatFilter}
        readOnly={readOnly}
        onFormatFilterChange={setFormatFilter}
        onToggleFileAccess={onToggleFileAccess}
        onOpenFile={onOpenFile}
        onQueryFile={onQueryFile}
        onValidateFile={onValidateFile}
      />
    );
  }

  return (
    <SourceConfigView
      activeSource={activeSource}
      files={files}
      schemaFiles={schemaFiles}
      rules={rules}
      sizeBySource={sizeBySource}
      readOnly={readOnly}
      syncingAll={syncingAll}
      syncingIds={syncingIds}
      onNavigatePool={onNavigatePool}
      onTriggerSourceSync={triggerSourceSync}
      onToggleSourcePause={onToggleSourcePause}
      onRemoveSource={onRemoveSource}
      onBrowseSource={onBrowseSource}
      onQuerySource={onQuerySource}
      onCycleRuleAccess={onCycleRuleAccess}
      onAddRule={onAddRule}
      onUpdateRule={onUpdateRule}
      onDeleteRule={onDeleteRule}
      onOpenFile={onOpenFile}
      onNotify={onNotify}
    />
  );
}
