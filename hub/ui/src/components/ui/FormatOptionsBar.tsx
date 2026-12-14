import type { ReactNode } from 'react';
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

function OptionCheck({
  label,
  checked,
  onChange,
  popover = false,
  className = '',
}: {
  label: string;
  checked: boolean;
  onChange: (next: boolean) => void;
  popover?: boolean;
  className?: string;
}) {
  const input = (
    <input
      type="checkbox"
      checked={checked}
      onChange={(e) => onChange(e.target.checked)}
      className={`accent-primary ${popover ? 'rounded-xs' : 'rounded-sm'}`}
    />
  );
  return (
    <label
      className={`${
        popover
          ? 'flex items-center justify-between gap-2'
          : 'inline-flex items-center gap-1.5'
      } cursor-pointer select-none ${className}`}
    >
      {popover ? (
        <>
          <span>{label}</span>
          {input}
        </>
      ) : (
        <>
          {input}
          <span>{label}</span>
        </>
      )}
    </label>
  );
}

function OptionField({
  label,
  popover,
  children,
}: {
  label: string;
  popover: boolean;
  children: ReactNode;
}) {
  return (
    <label
      className={
        popover
          ? 'flex items-center justify-between gap-2'
          : 'inline-flex items-center gap-1.5'
      }
    >
      <span>{label}</span>
      {children}
    </label>
  );
}

export function FormatOptionsBar({
  options: o,
  sourceFormat,
  variant = 'bar',
}: FormatOptionsBarProps) {
  const { target } = o;

  if (variant === 'inline') {
    const inputCls =
      'px-1.5 py-1 rounded-sm bg-surface border border-outline-variant font-mono text-[11px] text-on-surface focus:outline-none focus:border-primary';
    return (
      <div className="flex flex-wrap items-center gap-1.5 text-[11px] text-on-surface-variant">
        {target === 'plain' && (
          <input
            type="text"
            maxLength={1}
            value={o.delimPreset === 'custom' ? o.customDelim : o.delimPreset}
            onChange={(e) => {
              o.setDelimPreset('custom');
              o.setCustomDelim(e.target.value);
            }}
            placeholder="|"
            title="Plain DSV delimiter"
            aria-label="Plain DSV delimiter"
            className={`w-8 text-center px-1 placeholder:text-on-surface-variant/50 ${inputCls}`}
          />
        )}
        {target === 'xml' && (
          <input
            type="text"
            value={o.xmlRoot}
            onChange={(e) => o.setXmlRoot(e.target.value)}
            placeholder="results"
            title="XML root element"
            aria-label="XML root element"
            className={`w-20 ${inputCls}`}
          />
        )}
        {isSheetSpec(target) && (
          <input
            type="text"
            value={o.outSheet}
            onChange={(e) => o.setOutSheet(e.target.value)}
            placeholder="Sheet1"
            title="Output sheet name"
            aria-label="Output sheet name"
            className={`w-20 ${inputCls}`}
          />
        )}
        {isPrettyIndentSpec(target) && (
          <OptionCheck
            label="Compact"
            checked={o.layout === 'compact'}
            onChange={(v) => o.setLayout(v ? 'compact' : 'pretty2')}
            className="gap-1"
          />
        )}
        {isDsvSpec(target) && (
          <OptionCheck
            label="No header"
            checked={o.noHeader}
            onChange={o.setNoHeader}
            className="gap-1"
          />
        )}
      </div>
    );
  }

  const isPop = variant === 'popover';
  const selectCls = isPop
    ? 'bg-surface border border-outline-variant rounded-xs px-2 py-0.5 text-xs text-on-surface'
    : 'bg-surface-container border border-outline-variant rounded-sm px-2 py-0.5 text-xs text-on-surface focus:outline-none focus:border-primary';
  const textCls = isPop
    ? 'font-mono bg-surface border border-outline-variant rounded-xs px-1.5 py-0.5 text-xs text-on-surface'
    : 'bg-surface-container border border-outline-variant rounded-sm px-2 py-0.5 text-xs font-mono text-on-surface placeholder:text-on-surface-variant/50 focus:outline-none focus:border-primary';

  return (
    <div
      className={
        isPop
          ? 'space-y-2.5 text-xs text-on-surface-variant'
          : 'px-4 md:px-5 py-2 border-b border-outline-variant bg-surface-container-low/50 flex flex-wrap items-center gap-x-4 gap-y-2 text-xs text-on-surface-variant'
      }
    >
      {isPrettyIndentSpec(target) && (
        <OptionField label="Layout" popover={isPop}>
          <select
            value={isYamlSpec(target) && o.layout === 'tab' ? 'pretty2' : o.layout}
            onChange={(e) => o.setLayout(e.target.value as LayoutMode)}
            className={selectCls}
          >
            <option value="pretty2">Pretty (2)</option>
            <option value="pretty4">Pretty (4)</option>
            {!isYamlSpec(target) && <option value="tab">Tabs</option>}
            <option value="compact">Compact</option>
          </select>
        </OptionField>
      )}

      {isFlatIndentSpec(target) && (
        <OptionField label="Indent" popover={isPop}>
          <select
            value={o.flatIndent}
            onChange={(e) => o.setFlatIndent(e.target.value as FlatIndentMode)}
            className={selectCls}
          >
            <option value="0">Standard (0)</option>
            <option value="2">2 spaces</option>
            <option value="4">4 spaces</option>
            <option value="tab">Tabs</option>
          </select>
        </OptionField>
      )}

      {isYamlSpec(target) && (
        <OptionField label="Dialect" popover={isPop}>
          <select
            value={o.yamlDialect}
            onChange={(e) => o.setYamlDialect(e.target.value as YamlDialect)}
            className={selectCls}
          >
            <option value="core">Core 1.2</option>
            <option value="json">JSON</option>
            <option value="failsafe">Failsafe</option>
            <option value="1.1">YAML 1.1</option>
          </select>
        </OptionField>
      )}

      {target === 'plain' &&
        (isPop ? (
          <OptionField label="Delimiter" popover>
            <input
              type="text"
              maxLength={1}
              value={o.delimPreset === 'custom' ? o.customDelim : o.delimPreset}
              onChange={(e) => {
                o.setDelimPreset('custom');
                o.setCustomDelim(e.target.value);
              }}
              placeholder="|"
              className={`w-12 text-center placeholder:text-on-surface-variant/50 ${textCls}`}
            />
          </OptionField>
        ) : (
          <div className="inline-flex items-center gap-1.5">
            <span>Delimiter</span>
            <select
              value={o.delimPreset}
              onChange={(e) => o.setDelimPreset(e.target.value as DelimPreset)}
              className={`${selectCls} font-mono`}
            >
              <option value="|">| (pipe)</option>
              <option value=";">; (semicolon)</option>
              <option value=":">: (colon)</option>
              <option value=",">, (comma)</option>
              <option value=" ">space</option>
              <option value="custom">Custom</option>
            </select>
            {o.delimPreset === 'custom' && (
              <input
                type="text"
                maxLength={1}
                value={o.customDelim}
                onChange={(e) => o.setCustomDelim(e.target.value)}
                placeholder="|"
                aria-label="Custom single-character delimiter"
                className={`w-10 px-1.5 text-center ${textCls}`}
              />
            )}
          </div>
        ))}

      {!isPop && isDsvSpec(target) && (
        <>
          <OptionCheck label="No header" checked={o.noHeader} onChange={o.setNoHeader} />
          <OptionCheck label="CRLF" checked={o.crlf} onChange={o.setCrlf} />
          <OptionCheck label="Grow header" checked={o.growHeader} onChange={o.setGrowHeader} />
        </>
      )}

      {target === 'xml' && (
        <>
          <OptionField label={isPop ? 'XML Root' : 'Root element'} popover={isPop}>
            <input
              type="text"
              value={o.xmlRoot}
              onChange={(e) => o.setXmlRoot(e.target.value)}
              placeholder={isPop ? 'rows' : 'e.g. rows'}
              className={`${isPop ? 'w-24' : 'w-28'} ${textCls}`}
            />
          </OptionField>
          {!isPop && (
            <OptionCheck
              label="Allow mixed"
              checked={o.allowMixed}
              onChange={o.setAllowMixed}
            />
          )}
        </>
      )}

      {!isPop && isSheetSpec(target) && (
        <>
          <OptionField label="Sheet name" popover={false}>
            <input
              type="text"
              value={o.outSheet}
              onChange={(e) => o.setOutSheet(e.target.value)}
              placeholder="Sheet1"
              className={`w-28 ${textCls}`}
            />
          </OptionField>
          <OptionCheck label="No header" checked={o.noHeader} onChange={o.setNoHeader} />
        </>
      )}

      {supportsSortKeys(target) && (
        <OptionCheck
          label="Sort keys"
          checked={o.sortKeys}
          onChange={o.setSortKeys}
          popover={isPop}
        />
      )}

      {isPop && isDsvSpec(target) && (
        <OptionCheck
          label="No header"
          checked={o.noHeader}
          onChange={o.setNoHeader}
          popover
        />
      )}

      {!isPop && supportsAscii(target) && (
        <OptionCheck label="ASCII" checked={o.ascii} onChange={o.setAscii} />
      )}

      {!isPop && sourceFormat && sourceSupportsInfer(sourceFormat) && (
        <OptionCheck
          label={`Infer types (${sourceFormat.toUpperCase()})`}
          checked={o.inferTypes}
          onChange={o.setInferTypes}
          className="ml-auto pl-3 border-l border-outline-variant"
        />
      )}
    </div>
  );
}
