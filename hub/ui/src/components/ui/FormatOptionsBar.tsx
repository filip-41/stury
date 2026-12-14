import {
  isDsvSpec,
  isFlatIndentSpec,
  isPrettyIndentSpec,
  isSheetSpec,
  isYamlSpec,
  sourceSupportsInfer,
  supportsAscii,
  supportsSortKeys,
} from '../../formats';
import type {
  DelimPreset,
  FlatIndentMode,
  FormatOptionsState,
  LayoutMode,
  YamlDialect,
} from '../../hooks/useFormatOptions';

export interface FormatOptionsBarProps {
  options: FormatOptionsState;
  sourceFormat?: string;
  variant?: 'bar' | 'popover' | 'inline';
}

export function FormatOptionsBar({
  options,
  sourceFormat,
  variant = 'bar',
}: FormatOptionsBarProps) {
  const {
    target,
    layout,
    setLayout,
    flatIndent,
    setFlatIndent,
    sortKeys,
    setSortKeys,
    ascii,
    setAscii,
    delimPreset,
    setDelimPreset,
    customDelim,
    setCustomDelim,
    noHeader,
    setNoHeader,
    crlf,
    setCrlf,
    growHeader,
    setGrowHeader,
    xmlRoot,
    setXmlRoot,
    allowMixed,
    setAllowMixed,
    yamlDialect,
    setYamlDialect,
    outSheet,
    setOutSheet,
    inferTypes,
    setInferTypes,
  } = options;

  if (variant === 'inline') {
    return (
      <div className="flex flex-wrap items-center gap-1.5 text-[11px] text-on-surface-variant">
        {target === 'plain' && (
          <input
            type="text"
            maxLength={1}
            value={delimPreset === 'custom' ? customDelim : delimPreset}
            onChange={(e) => {
              setDelimPreset('custom');
              setCustomDelim(e.target.value);
            }}
            placeholder="|"
            title="Plain DSV delimiter"
            aria-label="Plain DSV delimiter"
            className="w-8 text-center px-1 py-1 rounded-sm bg-surface border border-outline-variant font-mono text-[11px] text-on-surface placeholder:text-on-surface-variant/50 focus:outline-none focus:border-primary"
          />
        )}
        {target === 'xml' && (
          <input
            type="text"
            value={xmlRoot}
            onChange={(e) => setXmlRoot(e.target.value)}
            placeholder="results"
            title="XML root element"
            aria-label="XML root element"
            className="w-20 px-1.5 py-1 rounded-sm bg-surface border border-outline-variant font-mono text-[11px] text-on-surface focus:outline-none focus:border-primary"
          />
        )}
        {isSheetSpec(target) && (
          <input
            type="text"
            value={outSheet}
            onChange={(e) => setOutSheet(e.target.value)}
            placeholder="Sheet1"
            title="Output sheet name"
            aria-label="Output sheet name"
            className="w-20 px-1.5 py-1 rounded-sm bg-surface border border-outline-variant font-mono text-[11px] text-on-surface focus:outline-none focus:border-primary"
          />
        )}
        {isPrettyIndentSpec(target) && (
          <label className="inline-flex items-center gap-1 cursor-pointer select-none">
            <input
              type="checkbox"
              checked={layout === 'compact'}
              onChange={(e) =>
                setLayout(e.target.checked ? 'compact' : 'pretty2')
              }
              className="accent-primary rounded-xs"
            />
            <span>Compact</span>
          </label>
        )}
        {isDsvSpec(target) && (
          <label className="inline-flex items-center gap-1 cursor-pointer select-none">
            <input
              type="checkbox"
              checked={noHeader}
              onChange={(e) => setNoHeader(e.target.checked)}
              className="accent-primary rounded-xs"
            />
            <span>No header</span>
          </label>
        )}
      </div>
    );
  }

  if (variant === 'popover') {
    return (
      <div className="space-y-2.5 text-xs text-on-surface-variant">
        {isPrettyIndentSpec(target) && (
          <label className="flex items-center justify-between gap-2">
            <span>Layout</span>
            <select
              value={isYamlSpec(target) && layout === 'tab' ? 'pretty2' : layout}
              onChange={(e) => setLayout(e.target.value as LayoutMode)}
              className="bg-surface border border-outline-variant rounded-xs px-2 py-0.5 text-xs text-on-surface"
            >
              <option value="pretty2">Pretty (2)</option>
              <option value="pretty4">Pretty (4)</option>
              {!isYamlSpec(target) && <option value="tab">Tabs</option>}
              <option value="compact">Compact</option>
            </select>
          </label>
        )}

        {isFlatIndentSpec(target) && (
          <label className="flex items-center justify-between gap-2">
            <span>Indent</span>
            <select
              value={flatIndent}
              onChange={(e) => setFlatIndent(e.target.value as FlatIndentMode)}
              className="bg-surface border border-outline-variant rounded-xs px-2 py-0.5 text-xs text-on-surface"
            >
              <option value="0">Standard (0)</option>
              <option value="2">2 spaces</option>
              <option value="4">4 spaces</option>
              <option value="tab">Tabs</option>
            </select>
          </label>
        )}

        {isYamlSpec(target) && (
          <label className="flex items-center justify-between gap-2">
            <span>Dialect</span>
            <select
              value={yamlDialect}
              onChange={(e) => setYamlDialect(e.target.value as YamlDialect)}
              className="bg-surface border border-outline-variant rounded-xs px-2 py-0.5 text-xs text-on-surface"
            >
              <option value="core">Core 1.2</option>
              <option value="json">JSON</option>
              <option value="failsafe">Failsafe</option>
              <option value="1.1">YAML 1.1</option>
            </select>
          </label>
        )}

        {target === 'plain' && (
          <label className="flex items-center justify-between gap-2">
            <span>Delimiter</span>
            <input
              type="text"
              maxLength={1}
              value={delimPreset === 'custom' ? customDelim : delimPreset}
              onChange={(e) => {
                setDelimPreset('custom');
                setCustomDelim(e.target.value);
              }}
              placeholder="|"
              className="w-12 text-center font-mono bg-surface border border-outline-variant rounded-xs px-1.5 py-0.5 text-xs text-on-surface placeholder:text-on-surface-variant/50"
            />
          </label>
        )}

        {target === 'xml' && (
          <label className="flex items-center justify-between gap-2">
            <span>XML Root</span>
            <input
              type="text"
              value={xmlRoot}
              onChange={(e) => setXmlRoot(e.target.value)}
              placeholder="rows"
              className="w-24 font-mono bg-surface border border-outline-variant rounded-xs px-1.5 py-0.5 text-xs text-on-surface"
            />
          </label>
        )}

        {supportsSortKeys(target) && (
          <label className="flex items-center justify-between gap-2 cursor-pointer select-none">
            <span>Sort keys</span>
            <input
              type="checkbox"
              checked={sortKeys}
              onChange={(e) => setSortKeys(e.target.checked)}
              className="accent-primary rounded-xs"
            />
          </label>
        )}

        {isDsvSpec(target) && (
          <label className="flex items-center justify-between gap-2 cursor-pointer select-none">
            <span>No header</span>
            <input
              type="checkbox"
              checked={noHeader}
              onChange={(e) => setNoHeader(e.target.checked)}
              className="accent-primary rounded-xs"
            />
          </label>
        )}
      </div>
    );
  }

  // Full horizontal bar (ConvertView)
  return (
    <div className="px-4 md:px-5 py-2 border-b border-outline-variant bg-surface-container-low/50 flex flex-wrap items-center gap-x-4 gap-y-2 text-xs text-on-surface-variant">
      {isPrettyIndentSpec(target) && (
        <label className="inline-flex items-center gap-1.5">
          <span>Layout</span>
          <select
            value={isYamlSpec(target) && layout === 'tab' ? 'pretty2' : layout}
            onChange={(e) => setLayout(e.target.value as LayoutMode)}
            className="bg-surface-container border border-outline-variant rounded-sm px-2 py-0.5 text-xs text-on-surface focus:outline-none focus:border-primary"
          >
            <option value="pretty2">Pretty (2)</option>
            <option value="pretty4">Pretty (4)</option>
            {!isYamlSpec(target) && <option value="tab">Tabs</option>}
            <option value="compact">Compact</option>
          </select>
        </label>
      )}

      {isFlatIndentSpec(target) && (
        <label className="inline-flex items-center gap-1.5">
          <span>Indent</span>
          <select
            value={flatIndent}
            onChange={(e) => setFlatIndent(e.target.value as FlatIndentMode)}
            className="bg-surface-container border border-outline-variant rounded-sm px-2 py-0.5 text-xs text-on-surface focus:outline-none focus:border-primary"
          >
            <option value="0">Standard (0)</option>
            <option value="2">2 spaces</option>
            <option value="4">4 spaces</option>
            <option value="tab">Tabs</option>
          </select>
        </label>
      )}

      {isYamlSpec(target) && (
        <label className="inline-flex items-center gap-1.5">
          <span>Dialect</span>
          <select
            value={yamlDialect}
            onChange={(e) => setYamlDialect(e.target.value as YamlDialect)}
            className="bg-surface-container border border-outline-variant rounded-sm px-2 py-0.5 text-xs text-on-surface focus:outline-none focus:border-primary"
          >
            <option value="core">Core 1.2</option>
            <option value="json">JSON</option>
            <option value="failsafe">Failsafe</option>
            <option value="1.1">YAML 1.1</option>
          </select>
        </label>
      )}

      {target === 'plain' && (
        <div className="inline-flex items-center gap-1.5">
          <span>Delimiter</span>
          <select
            value={delimPreset}
            onChange={(e) => setDelimPreset(e.target.value as DelimPreset)}
            className="bg-surface-container border border-outline-variant rounded-sm px-2 py-0.5 text-xs font-mono text-on-surface focus:outline-none focus:border-primary"
          >
            <option value="|">| (pipe)</option>
            <option value=";">; (semicolon)</option>
            <option value=":">: (colon)</option>
            <option value=",">, (comma)</option>
            <option value=" ">space</option>
            <option value="custom">Custom</option>
          </select>
          {delimPreset === 'custom' && (
            <input
              type="text"
              maxLength={1}
              value={customDelim}
              onChange={(e) => setCustomDelim(e.target.value)}
              placeholder="|"
              aria-label="Custom single-character delimiter"
              className="w-10 bg-surface-container border border-outline-variant rounded-sm px-1.5 py-0.5 text-xs font-mono text-center text-on-surface focus:outline-none focus:border-primary"
            />
          )}
        </div>
      )}

      {isDsvSpec(target) && (
        <>
          <label className="inline-flex items-center gap-1.5 cursor-pointer select-none">
            <input
              type="checkbox"
              checked={noHeader}
              onChange={(e) => setNoHeader(e.target.checked)}
              className="accent-primary rounded-sm"
            />
            <span>No header</span>
          </label>
          <label className="inline-flex items-center gap-1.5 cursor-pointer select-none">
            <input
              type="checkbox"
              checked={crlf}
              onChange={(e) => setCrlf(e.target.checked)}
              className="accent-primary rounded-sm"
            />
            <span>CRLF</span>
          </label>
          <label className="inline-flex items-center gap-1.5 cursor-pointer select-none">
            <input
              type="checkbox"
              checked={growHeader}
              onChange={(e) => setGrowHeader(e.target.checked)}
              className="accent-primary rounded-sm"
            />
            <span>Grow header</span>
          </label>
        </>
      )}

      {target === 'xml' && (
        <>
          <label className="inline-flex items-center gap-1.5">
            <span>Root element</span>
            <input
              type="text"
              value={xmlRoot}
              onChange={(e) => setXmlRoot(e.target.value)}
              placeholder="e.g. rows"
              className="w-28 bg-surface-container border border-outline-variant rounded-sm px-2 py-0.5 text-xs font-mono text-on-surface placeholder:text-on-surface-variant/50 focus:outline-none focus:border-primary"
            />
          </label>
          <label className="inline-flex items-center gap-1.5 cursor-pointer select-none">
            <input
              type="checkbox"
              checked={allowMixed}
              onChange={(e) => setAllowMixed(e.target.checked)}
              className="accent-primary rounded-sm"
            />
            <span>Allow mixed</span>
          </label>
        </>
      )}

      {isSheetSpec(target) && (
        <>
          <label className="inline-flex items-center gap-1.5">
            <span>Sheet name</span>
            <input
              type="text"
              value={outSheet}
              onChange={(e) => setOutSheet(e.target.value)}
              placeholder="Sheet1"
              className="w-28 bg-surface-container border border-outline-variant rounded-sm px-2 py-0.5 text-xs font-mono text-on-surface placeholder:text-on-surface-variant/50 focus:outline-none focus:border-primary"
            />
          </label>
          <label className="inline-flex items-center gap-1.5 cursor-pointer select-none">
            <input
              type="checkbox"
              checked={noHeader}
              onChange={(e) => setNoHeader(e.target.checked)}
              className="accent-primary rounded-sm"
            />
            <span>No header</span>
          </label>
        </>
      )}

      {supportsSortKeys(target) && (
        <label className="inline-flex items-center gap-1.5 cursor-pointer select-none">
          <input
            type="checkbox"
            checked={sortKeys}
            onChange={(e) => setSortKeys(e.target.checked)}
            className="accent-primary rounded-sm"
          />
          <span>Sort keys</span>
        </label>
      )}

      {supportsAscii(target) && (
        <label className="inline-flex items-center gap-1.5 cursor-pointer select-none">
          <input
            type="checkbox"
            checked={ascii}
            onChange={(e) => setAscii(e.target.checked)}
            className="accent-primary rounded-sm"
          />
          <span>ASCII</span>
        </label>
      )}

      {sourceFormat && sourceSupportsInfer(sourceFormat) && (
        <label className="inline-flex items-center gap-1.5 cursor-pointer select-none ml-auto pl-3 border-l border-outline-variant">
          <input
            type="checkbox"
            checked={inferTypes}
            onChange={(e) => setInferTypes(e.target.checked)}
            className="accent-primary rounded-sm"
          />
          <span>Infer types ({sourceFormat.toUpperCase()})</span>
        </label>
      )}
    </div>
  );
}
