import { useEffect, useMemo, useState } from 'react';
import { Plus, Trash2 } from 'lucide-react';
import type {
  AccessLevel,
  ExposureRule,
  FileEntry,
  SourceInfo,
} from '../../types';
import { compileGlob } from '../../formats';
import { ConfirmButton } from '../ui/ConfirmButton';
import { accessBadgeClass, accessLabel, ruleSourceKey } from './poolUtils';

interface ExposureRulesPanelProps {
  activeSource: SourceInfo;
  files: FileEntry[];
  activeSourceFiles: FileEntry[];
  schemaFiles: FileEntry[];
  rules: ExposureRule[];
  readOnly: boolean;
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
  onOpenFile: (path: string) => void;
  onNotify: (title: string, detail?: string) => void;
}

export function ExposureRulesPanel({
  activeSource,
  files,
  activeSourceFiles,
  schemaFiles,
  rules,
  readOnly,
  onCycleRuleAccess,
  onAddRule,
  onUpdateRule,
  onDeleteRule,
  onOpenFile,
  onNotify,
}: ExposureRulesPanelProps) {
  const [includeGlobalRules, setIncludeGlobalRules] = useState(true);
  const [addingRule, setAddingRule] = useState(false);
  const [submittingRule, setSubmittingRule] = useState(false);
  const [newRulePattern, setNewRulePattern] = useState('');
  const [newRuleScope, setNewRuleScope] = useState<'source' | 'global'>(
    'source',
  );
  const [newRuleAccess, setNewRuleAccess] = useState<AccessLevel>('read_only');
  const [newRuleSchema, setNewRuleSchema] = useState('');
  const [editingRuleId, setEditingRuleId] = useState<string | null>(null);
  const [editPattern, setEditPattern] = useState('');
  const [editAccess, setEditAccess] = useState<AccessLevel>('read_only');
  const [editSchema, setEditSchema] = useState('');
  const [expandedRuleId, setExpandedRuleId] = useState<string | null>(null);

  useEffect(() => {
    setAddingRule(false);
    setEditingRuleId(null);
    setExpandedRuleId(null);
  }, [activeSource.id]);

  const scopedRules = useMemo(() => {
    return rules.filter((r) => {
      const sk = ruleSourceKey(r);
      if (sk === activeSource.id) return true;
      if (includeGlobalRules && sk === '*') return true;
      return false;
    });
  }, [rules, activeSource.id, includeGlobalRules]);

  const ruleMatches = useMemo(() => {
    const map = new Map<string, FileEntry[]>();
    for (const rule of scopedRules) {
      const isGlobal = ruleSourceKey(rule) === '*';
      const pool = isGlobal ? files : activeSourceFiles;
      const matcher = compileGlob(rule.pattern);
      map.set(
        rule.id,
        pool.filter((f) => matcher(f.path)),
      );
    }
    return map;
  }, [scopedRules, files, activeSourceFiles]);

  const newRulePreviewMatches = useMemo(() => {
    const pat = newRulePattern.trim();
    if (!pat) return [];
    const matcher = compileGlob(pat);
    const pool = newRuleScope === 'global' ? files : activeSourceFiles;
    return pool.filter((f) => matcher(f.path));
  }, [newRulePattern, newRuleScope, activeSourceFiles, files]);

  const submitNewRule = async () => {
    if (readOnly || submittingRule) return;
    const pat = newRulePattern.trim();
    if (!pat) return;
    setSubmittingRule(true);
    const scopeTarget = newRuleScope === 'global' ? '*' : activeSource.id;
    try {
      await onAddRule({
        pattern: pat,
        source: scopeTarget,
        source_id: newRuleScope === 'global' ? null : activeSource.id,
        access: newRuleAccess,
        schema: newRuleSchema.trim() || undefined,
      });
      setNewRulePattern('');
      setNewRuleSchema('');
      setAddingRule(false);
      onNotify('Exposure rule added', `${pat} (${accessLabel(newRuleAccess)})`);
    } catch {
      // Error surfaced via toast in HubContext
    } finally {
      setSubmittingRule(false);
    }
  };

  const submitEditRule = async (rule: ExposureRule) => {
    if (readOnly || !editPattern.trim()) return;
    try {
      await onUpdateRule(rule.id, {
        pattern: editPattern.trim(),
        access: editAccess,
        schema: editSchema.trim() || null,
      });
      setEditingRuleId(null);
      onNotify('Exposure rule updated', editPattern.trim());
    } catch {
      // Error surfaced via toast in HubContext
    }
  };

  return (
    <section className="space-y-3.5">
      <div className="flex flex-wrap items-center justify-between gap-3 pb-2 border-b border-outline-variant">
        <div>
          <h2 className="font-headline text-headline-md font-semibold text-on-surface">
            Exposure Rules
          </h2>
          <p className="text-xs text-on-surface-variant mt-0.5">
            Control which files in{' '}
            <span className="font-mono text-on-surface">
              {activeSource.name}
            </span>{' '}
            MCP agents can read, edit, or must exclude, and attach optional schema gates.
          </p>
        </div>

        <div className="flex flex-wrap items-center gap-2.5">
          <label className="inline-flex items-center gap-1.5 text-xs text-on-surface-variant cursor-pointer select-none">
            <input
              type="checkbox"
              checked={includeGlobalRules}
              onChange={(e) => setIncludeGlobalRules(e.target.checked)}
              className="accent-primary rounded-xs"
            />
            <span>Show global (*) rules</span>
          </label>

          <button
            type="button"
            disabled={readOnly}
            onClick={() => setAddingRule((prev) => !prev)}
            className="btn-press inline-flex items-center gap-1 px-3 py-1.5 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90 disabled:opacity-40"
          >
            <Plus className="w-3.5 h-3.5" />
            <span>{addingRule ? 'Cancel' : 'Add Rule'}</span>
          </button>
        </div>
      </div>

      {/* Inline Add Rule Form with Live Matching-File Preview */}
      {addingRule && !readOnly && (
        <div className="animate-view-in rounded-md border border-primary/40 bg-surface-container-low p-4 space-y-3">
          <div className="grid grid-cols-1 md:grid-cols-12 gap-2.5">
            <div className="md:col-span-4 space-y-1">
              <label className="text-[11px] font-medium text-on-surface-variant">
                Glob Pattern
              </label>
              <input
                type="text"
                autoFocus
                value={newRulePattern}
                onChange={(e) => setNewRulePattern(e.target.value)}
                onKeyDown={(e) => {
                  if (e.key === 'Enter') void submitNewRule();
                  if (e.key === 'Escape') {
                    e.stopPropagation();
                    setAddingRule(false);
                  }
                }}
                placeholder="e.g. **/*.yaml or secrets/*"
                className="w-full px-2.5 py-1.5 rounded-sm bg-surface border border-outline-variant font-mono text-xs text-on-surface placeholder:text-on-surface-variant/60 focus:outline-none focus:border-primary"
              />
            </div>

            <div className="md:col-span-2 space-y-1">
              <label className="text-[11px] font-medium text-on-surface-variant">
                Scope
              </label>
              <select
                value={newRuleScope}
                onChange={(e) =>
                  setNewRuleScope(e.target.value as 'source' | 'global')
                }
                className="w-full px-2 py-1.5 rounded-sm bg-surface border border-outline-variant text-xs text-on-surface focus:outline-none focus:border-primary"
              >
                <option value="source">This source ({activeSource.id})</option>
                <option value="global">Global (*)</option>
              </select>
            </div>

            <div className="md:col-span-3 space-y-1">
              <label className="text-[11px] font-medium text-on-surface-variant">
                Access Level
              </label>
              <select
                value={newRuleAccess}
                onChange={(e) =>
                  setNewRuleAccess(e.target.value as AccessLevel)
                }
                className="w-full px-2 py-1.5 rounded-sm bg-surface border border-outline-variant text-xs text-on-surface focus:outline-none focus:border-primary"
              >
                <option value="read_write">Read &amp; Write</option>
                <option value="read_only">Read-only</option>
                <option value="excluded">Excluded (Deny)</option>
              </select>
            </div>

            <div className="md:col-span-3 space-y-1">
              <label className="text-[11px] font-medium text-on-surface-variant">
                Schema Gate (optional)
              </label>
              <input
                type="text"
                list="source-schema-options"
                value={newRuleSchema}
                onChange={(e) => setNewRuleSchema(e.target.value)}
                placeholder="e.g. schemas/config.json"
                className="w-full px-2.5 py-1.5 rounded-sm bg-surface border border-outline-variant font-mono text-xs text-on-surface placeholder:text-on-surface-variant/60 focus:outline-none focus:border-primary"
              />
              <datalist id="source-schema-options">
                {schemaFiles.map((sf) => (
                  <option key={sf.path} value={sf.path} />
                ))}
              </datalist>
            </div>
          </div>

          {/* Live Matching Files Preview */}
          <div className="rounded-sm bg-surface border border-outline-variant/80 px-3 py-2 space-y-1.5">
            <div className="flex items-center justify-between text-[11px]">
              <span className="text-on-surface-variant">
                Live matching preview
              </span>
              <span
                className={`font-mono font-medium tabular-nums ${
                  newRulePreviewMatches.length > 0
                    ? 'text-primary'
                    : 'text-on-surface-variant'
                }`}
              >
                {newRulePattern.trim()
                  ? `${newRulePreviewMatches.length} ${
                      newRulePreviewMatches.length === 1 ? 'file' : 'files'
                    } matched`
                  : 'Enter a glob pattern to preview matches'}
              </span>
            </div>
            {newRulePreviewMatches.length > 0 && (
              <div className="flex flex-wrap gap-1">
                {newRulePreviewMatches.slice(0, 8).map((f) => (
                  <span
                    key={f.path}
                    className="font-mono text-[10.5px] px-1.5 py-0.5 rounded-xs bg-surface-container text-on-surface"
                  >
                    {f.path}
                  </span>
                ))}
                {newRulePreviewMatches.length > 8 && (
                  <span className="font-mono text-[10.5px] text-on-surface-variant self-center">
                    +{newRulePreviewMatches.length - 8} more
                  </span>
                )}
              </div>
            )}
          </div>

          <div className="flex items-center justify-end gap-2">
            <button
              type="button"
              onClick={() => setAddingRule(false)}
              className="px-3 py-1 rounded-sm text-xs text-on-surface-variant hover:text-on-surface"
            >
              Cancel
            </button>
            <button
              type="button"
              disabled={submittingRule || !newRulePattern.trim()}
              onClick={() => void submitNewRule()}
              className="btn-press px-3.5 py-1.5 rounded-sm bg-primary text-on-primary text-xs font-semibold hover:opacity-90 disabled:opacity-40"
            >
              {submittingRule ? 'Saving...' : 'Save Rule'}
            </button>
          </div>
        </div>
      )}

      {/* Rules List */}
      {scopedRules.length === 0 ? (
        <div className="py-10 rounded-md border border-dashed border-outline-variant text-center text-xs text-on-surface-variant">
          No exposure rules configured for this source yet. All files inherit default workspace permissions.
        </div>
      ) : (
        <div className="rounded-md border border-outline-variant bg-surface-container-low/60 divide-y divide-outline-variant/60 overflow-hidden">
          {scopedRules.map((rule) => {
            const isGlobal = ruleSourceKey(rule) === '*';
            const matched = ruleMatches.get(rule.id) ?? [];
            const isEditing = editingRuleId === rule.id;
            const isExpanded = expandedRuleId === rule.id;

            return (
              <div key={rule.id} className="px-3.5 py-3 space-y-2">
                {isEditing ? (
                  <div className="flex flex-wrap items-center gap-2">
                    <input
                      type="text"
                      value={editPattern}
                      onChange={(e) => setEditPattern(e.target.value)}
                      onKeyDown={(e) => {
                        if (e.key === 'Enter') void submitEditRule(rule);
                        if (e.key === 'Escape') {
                          e.stopPropagation();
                          setEditingRuleId(null);
                        }
                      }}
                      className="flex-1 min-w-[160px] px-2.5 py-1 rounded-sm bg-surface border border-primary font-mono text-xs text-on-surface focus:outline-none"
                    />
                    <select
                      value={editAccess}
                      onChange={(e) =>
                        setEditAccess(e.target.value as AccessLevel)
                      }
                      className="px-2 py-1 rounded-sm bg-surface border border-outline-variant text-xs text-on-surface"
                    >
                      <option value="read_write">Read &amp; Write</option>
                      <option value="read_only">Read-only</option>
                      <option value="excluded">Excluded</option>
                    </select>
                    <input
                      type="text"
                      value={editSchema}
                      onChange={(e) => setEditSchema(e.target.value)}
                      placeholder="Optional schema"
                      className="w-40 px-2 py-1 rounded-sm bg-surface border border-outline-variant font-mono text-xs text-on-surface"
                    />
                    <button
                      type="button"
                      onClick={() => void submitEditRule(rule)}
                      className="px-2.5 py-1 rounded-sm bg-primary text-on-primary text-xs font-semibold"
                    >
                      Save
                    </button>
                    <button
                      type="button"
                      onClick={() => setEditingRuleId(null)}
                      className="px-2 py-1 text-xs text-on-surface-variant hover:text-on-surface"
                    >
                      Cancel
                    </button>
                  </div>
                ) : (
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <div className="flex flex-wrap items-center gap-2 min-w-0">
                      <code className="font-mono text-xs font-semibold text-on-surface">
                        {rule.pattern}
                      </code>
                      <span
                        className={`font-mono text-[10px] px-1.5 py-0.5 rounded-xs border ${
                          isGlobal
                            ? 'bg-surface border-outline-variant text-on-surface-variant'
                            : 'bg-secondary-container/70 border-secondary/30 text-on-secondary-container'
                        }`}
                      >
                        {isGlobal ? 'global (*)' : activeSource.id}
                      </span>
                      {rule.schema && (
                        <span className="font-mono text-[10.5px] px-1.5 py-0.5 rounded-xs bg-warning-container/70 border border-warning/35 text-on-warning-container">
                          schema: {rule.schema}
                        </span>
                      )}
                      <button
                        type="button"
                        onClick={() =>
                          setExpandedRuleId(isExpanded ? null : rule.id)
                        }
                        className="font-mono text-[10.5px] text-primary hover:underline tabular-nums"
                      >
                        {matched.length}{' '}
                        {matched.length === 1 ? 'match' : 'matches'}
                      </button>
                    </div>

                    <div className="flex items-center gap-1.5 shrink-0">
                      <button
                        type="button"
                        disabled={readOnly}
                        onClick={() => void onCycleRuleAccess(rule)}
                        title="Click to cycle access level"
                        className={`text-[11px] font-medium px-2 py-0.5 rounded-xs border disabled:opacity-60 disabled:cursor-not-allowed hover:opacity-85 transition-opacity ${accessBadgeClass(
                          rule.access,
                        )}`}
                      >
                        {accessLabel(rule.access)}
                      </button>
                      {!readOnly && (
                        <>
                          <button
                            type="button"
                            onClick={() => {
                              setEditingRuleId(rule.id);
                              setEditPattern(rule.pattern);
                              setEditAccess(rule.access);
                              setEditSchema(rule.schema ?? '');
                            }}
                            className="px-2 py-1 rounded-xs text-[11px] text-on-surface-variant hover:text-on-surface hover:bg-surface-container transition-colors"
                          >
                            Edit
                          </button>
                          <ConfirmButton
                            title="Delete rule"
                            ariaLabel={`Delete rule ${rule.pattern}`}
                            confirmLabel="Delete?"
                            onConfirm={() => onDeleteRule(rule.id)}
                            className="min-w-[32px] min-h-[32px] md:min-w-0 md:min-h-0 p-1.5 md:p-1 rounded-xs text-on-surface-variant hover:text-error hover:bg-error-container/50 transition-colors flex items-center justify-center"
                          >
                            <Trash2 className="w-3.5 h-3.5" />
                          </ConfirmButton>
                        </>
                      )}
                    </div>
                  </div>
                )}

                {/* Expandable Matched Files Preview */}
                {isExpanded && (
                  <div className="animate-view-in pt-2 border-t border-outline-variant/50 flex flex-wrap gap-1.5">
                    {matched.length === 0 ? (
                      <span className="text-[11px] text-on-surface-variant italic">
                        No files currently match this pattern.
                      </span>
                    ) : (
                      matched.slice(0, 20).map((f) => (
                        <button
                          key={f.path}
                          type="button"
                          onClick={() => onOpenFile(f.path)}
                          className="font-mono text-[10.5px] px-2 py-0.5 rounded-xs bg-surface border border-outline-variant text-on-surface hover:text-primary hover:border-primary/40 transition-colors"
                        >
                          {f.path}
                        </button>
                      ))
                    )}
                    {matched.length > 20 && (
                      <span className="font-mono text-[10.5px] text-on-surface-variant self-center">
                        +{matched.length - 20} more
                      </span>
                    )}
                  </div>
                )}
              </div>
            );
          })}
        </div>
      )}
    </section>
  );
}
