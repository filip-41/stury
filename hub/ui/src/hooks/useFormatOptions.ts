import { useCallback, useEffect, useMemo, useState } from 'react';
import type { ConvertRequest, FormatRequest } from '../types';
import {
  defaultInferForSource,
  groupOfSpec,
  isDsvSpec,
  isFlatIndentSpec,
  isPrettyIndentSpec,
  isSheetSpec,
  isYamlSpec,
  sourceSupportsInfer,
  supportsAscii,
  supportsSortKeys,
  type FormatGroup,
} from '../formats';

export type LayoutMode = 'pretty2' | 'pretty4' | 'tab' | 'compact';
export type FlatIndentMode = '0' | '2' | '4' | 'tab';
export type YamlDialect = 'core' | 'json' | 'failsafe' | '1.1';
export type DelimPreset = ',' | '|' | ';' | ':' | ' ' | 'custom';

export interface UseFormatOptionsInit {
  initialTarget?: string;
  sourceFormat?: string;
  defaultXmlRoot?: string;
}

export function useFormatOptions({
  initialTarget = 'json',
  sourceFormat,
  defaultXmlRoot = '',
}: UseFormatOptionsInit = {}) {
  const [target, setTarget] = useState<string>(initialTarget);
  const [layout, setLayout] = useState<LayoutMode>('pretty2');
  const [flatIndent, setFlatIndent] = useState<FlatIndentMode>('0');
  const [sortKeys, setSortKeys] = useState(false);
  const [ascii, setAscii] = useState(false);

  const [delimPreset, setDelimPreset] = useState<DelimPreset>('|');
  const [customDelim, setCustomDelim] = useState('|');
  const [noHeader, setNoHeader] = useState(false);
  const [crlf, setCrlf] = useState(false);
  const [growHeader, setGrowHeader] = useState(false);

  const [xmlRoot, setXmlRoot] = useState(defaultXmlRoot);
  const [debouncedXmlRoot, setDebouncedXmlRoot] = useState(defaultXmlRoot);
  const [allowMixed, setAllowMixed] = useState(false);

  const [yamlDialect, setYamlDialect] = useState<YamlDialect>('core');

  const [outSheet, setOutSheet] = useState('');
  const [debouncedOutSheet, setDebouncedOutSheet] = useState('');

  const [inferTypes, setInferTypes] = useState<boolean>(() =>
    sourceFormat ? defaultInferForSource(sourceFormat) : false,
  );

  useEffect(() => {
    if (sourceFormat !== undefined) {
      setInferTypes(defaultInferForSource(sourceFormat));
    }
  }, [sourceFormat]);

  useEffect(() => {
    const t = window.setTimeout(() => setDebouncedXmlRoot(xmlRoot), 180);
    return () => window.clearTimeout(t);
  }, [xmlRoot]);

  useEffect(() => {
    const t = window.setTimeout(() => setDebouncedOutSheet(outSheet), 180);
    return () => window.clearTimeout(t);
  }, [outSheet]);

  const setXmlRootImmediate = useCallback((val: string) => {
    setXmlRoot(val);
    setDebouncedXmlRoot(val);
  }, []);

  const activeGroup = useMemo(() => groupOfSpec(target), [target]);

  const selectGroup = useCallback(
    (group: FormatGroup) => {
      if (group.id === activeGroup.id) return;
      setTarget(group.specs[0].id);
    },
    [activeGroup.id],
  );

  const effectiveDelim = useMemo(() => {
    if (target !== 'plain') return undefined;
    if (delimPreset === 'custom') {
      return customDelim.length === 1 ? customDelim : undefined;
    }
    return delimPreset;
  }, [target, delimPreset, customDelim]);

  const sharedWriteFields = useMemo(() => {
    const fields: Omit<FormatRequest, 'value' | 'to'> = {};

    if (isPrettyIndentSpec(target)) {
      if (layout === 'compact') {
        fields.compact = true;
      } else if (layout === 'tab' && !isYamlSpec(target)) {
        fields.tab = true;
      } else if (layout === 'pretty4') {
        fields.indent = 4;
      } else {
        fields.indent = 2;
      }
    } else if (isFlatIndentSpec(target)) {
      if (flatIndent === 'tab') fields.tab = true;
      else if (flatIndent === '2') fields.indent = 2;
      else if (flatIndent === '4') fields.indent = 4;
    }

    if (supportsSortKeys(target) && sortKeys) fields.sort_keys = true;
    if (supportsAscii(target) && ascii) fields.ascii = true;

    if (isDsvSpec(target)) {
      if (effectiveDelim) fields.delim = effectiveDelim;
      if (noHeader) fields.no_header = true;
      if (crlf) fields.crlf = true;
      if (growHeader) fields.grow_header = true;
    }

    if (target === 'xml') {
      const trimmedRoot = debouncedXmlRoot.trim();
      if (trimmedRoot) fields.xml_root = trimmedRoot;
      if (allowMixed) fields.allow_mixed = true;
    }

    if (isYamlSpec(target) && yamlDialect !== 'core') {
      fields.yaml_dialect = yamlDialect;
    }

    if (isSheetSpec(target)) {
      const trimmedSheet = debouncedOutSheet.trim();
      if (trimmedSheet) fields.out_sheet = trimmedSheet;
      if (noHeader) fields.no_header = true;
    }

    return fields;
  }, [
    target,
    layout,
    flatIndent,
    sortKeys,
    ascii,
    effectiveDelim,
    noHeader,
    crlf,
    growHeader,
    debouncedXmlRoot,
    allowMixed,
    yamlDialect,
    debouncedOutSheet,
  ]);

  const buildConvertRequest = useCallback(
    (base: {
      path: string;
      sheet?: string;
      table?: string;
      sourceFormat?: string;
    }): ConvertRequest => {
      const req: ConvertRequest = {
        path: base.path,
        sheet: base.table ? undefined : base.sheet,
        table: base.table,
        to: target,
        ...sharedWriteFields,
      };
      const fmt = base.sourceFormat ?? sourceFormat;
      if (fmt && sourceSupportsInfer(fmt)) {
        req.infer = inferTypes;
      }
      return req;
    },
    [target, sharedWriteFields, sourceFormat, inferTypes],
  );

  const buildFormatRequest = useCallback(
    (value: unknown): FormatRequest => ({
      value,
      to: target,
      ...sharedWriteFields,
    }),
    [target, sharedWriteFields],
  );

  return {
    target,
    setTarget,
    activeGroup,
    selectGroup,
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
    effectiveDelim,
    noHeader,
    setNoHeader,
    crlf,
    setCrlf,
    growHeader,
    setGrowHeader,
    xmlRoot,
    setXmlRoot,
    debouncedXmlRoot,
    setXmlRootImmediate,
    allowMixed,
    setAllowMixed,
    yamlDialect,
    setYamlDialect,
    outSheet,
    setOutSheet,
    debouncedOutSheet,
    inferTypes,
    setInferTypes,
    sharedWriteFields,
    buildConvertRequest,
    buildFormatRequest,
  };
}

export type FormatOptionsState = ReturnType<typeof useFormatOptions>;
