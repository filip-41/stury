import { useState } from 'react';
import { ExternalLink, GitCompare, ShieldCheck, Wand2 } from 'lucide-react';
import type { FileEntry, SaveFileResponse } from '../types';
import { DiffTab } from './schema/DiffTab';
import { InferTab } from './schema/InferTab';
import {
  ValidateTab,
  type SchemaValidationStatus,
} from './schema/ValidateTab';

export type SchemaMode = 'validate' | 'infer' | 'diff';
export type { SchemaValidationStatus };

interface SchemaViewProps {
  mode: SchemaMode;
  onModeChange: (mode: SchemaMode) => void;
  files: FileEntry[];
  schemaFiles: FileEntry[];
  activeFile: FileEntry | null;
  onSelectTargetFile: (path: string) => void;
  activeSheet: string | undefined;
  activeTable: string | undefined;
  selectedSchemaPath: string;
  onSelectSchemaPath: (path: string) => void;
  readOnly: boolean;
  onOpenFileInEditor: (path: string) => void;
  onFileSaved: (res: SaveFileResponse, openInTab: boolean) => void;
  onStatusChange: (status: SchemaValidationStatus) => void;
  onNotify: (title: string, detail?: string) => void;
}

export function SchemaView({
  mode,
  onModeChange,
  files,
  schemaFiles,
  activeFile,
  onSelectTargetFile,
  activeSheet,
  activeTable,
  selectedSchemaPath,
  onSelectSchemaPath,
  readOnly,
  onOpenFileInEditor,
  onFileSaved,
  onStatusChange,
  onNotify,
}: SchemaViewProps) {
  const [schemaLang, setSchemaLang] = useState<'json' | 'ddl' | 'xsd' | 'dtd'>(
    'json',
  );
  const [schemaText, setSchemaText] = useState('');

  return (
    <div className="flex flex-col h-full bg-surface overflow-hidden">
      {/* Main Schema Tabs Bar (Validate | Infer | Diff) */}
      <div className="px-4 md:px-6 py-2.5 border-b border-outline-variant bg-surface-container-low/60 flex flex-wrap items-center justify-between gap-2 shrink-0">
        <div
          role="tablist"
          aria-label="Schema workbench mode"
          className="inline-flex items-center rounded-sm border border-outline-variant bg-surface p-0.5"
        >
          {(
            [
              {
                id: 'validate' as SchemaMode,
                label: 'Validate',
                icon: ShieldCheck,
              },
              { id: 'infer' as SchemaMode, label: 'Infer', icon: Wand2 },
              { id: 'diff' as SchemaMode, label: 'Diff', icon: GitCompare },
            ] as const
          ).map((t) => {
            const Icon = t.icon;
            const active = mode === t.id;
            return (
              <button
                key={t.id}
                type="button"
                role="tab"
                aria-selected={active}
                onClick={() => onModeChange(t.id)}
                className={`inline-flex items-center gap-1.5 px-3 py-1 rounded-xs text-xs font-medium transition-colors ${
                  active
                    ? 'bg-surface-container-high text-primary font-semibold'
                    : 'text-on-surface-variant hover:text-on-surface'
                }`}
              >
                <Icon className="w-3.5 h-3.5" />
                <span>{t.label}</span>
              </button>
            );
          })}
        </div>

        {activeFile && mode !== 'diff' && (
          <div className="flex items-center gap-2 text-xs">
            <span className="font-mono text-on-surface-variant truncate max-w-[220px]">
              {activeFile.path}
            </span>
            <button
              type="button"
              onClick={() => onOpenFileInEditor(activeFile.path)}
              className="inline-flex items-center gap-1 text-primary hover:underline shrink-0"
            >
              <span>Open in Editor</span>
              <ExternalLink className="w-3 h-3" />
            </button>
          </div>
        )}
      </div>

      {/* Active Mode Canvas */}
      <div className="flex-1 overflow-y-auto">
        <div className="max-w-5xl px-4 md:px-8 py-6 space-y-5">
          {mode === 'validate' && (
            <ValidateTab
              files={files}
              schemaFiles={schemaFiles}
              activeFile={activeFile}
              activeSheet={activeSheet}
              activeTable={activeTable}
              selectedSchemaPath={selectedSchemaPath}
              onSelectSchemaPath={onSelectSchemaPath}
              schemaLang={schemaLang}
              onSchemaLangChange={setSchemaLang}
              schemaText={schemaText}
              onSchemaTextChange={setSchemaText}
              onOpenFileInEditor={onOpenFileInEditor}
              onStatusChange={onStatusChange}
            />
          )}

          {mode === 'infer' && (
            <InferTab
              files={files}
              activeFile={activeFile}
              activeSheet={activeSheet}
              activeTable={activeTable}
              readOnly={readOnly}
              onSelectTargetFile={onSelectTargetFile}
              onUseInValidate={(lang, text) => {
                onSelectSchemaPath('');
                setSchemaLang(lang);
                setSchemaText(text);
                onModeChange('validate');
              }}
              onFileSaved={onFileSaved}
              onNotify={onNotify}
            />
          )}

          {mode === 'diff' && <DiffTab schemaFiles={schemaFiles} />}
        </div>
      </div>
    </div>
  );
}
