import type { ConvertResponse } from './types';

export interface SpecMeta {
  id: string;
  label: string;
  ext: string;
  isBinary?: boolean;
}

export interface FormatGroup {
  id: string;
  label: string;
  specs: SpecMeta[];
}

export const FORMAT_GROUPS: FormatGroup[] = [
  {
    id: 'json',
    label: 'JSON',
    specs: [
      { id: 'json', label: 'JSON', ext: 'json' },
      { id: 'jsonc', label: 'JSONC', ext: 'jsonc' },
      { id: 'json5', label: 'JSON5', ext: 'json5' },
      { id: 'ndjson', label: 'NDJSON', ext: 'ndjson' },
      { id: 'json-seq', label: 'JSON-seq', ext: 'jsonseq' },
    ],
  },
  {
    id: 'yaml',
    label: 'YAML',
    specs: [
      { id: 'yaml', label: 'YAML 1.2', ext: 'yaml' },
      { id: 'yaml:merge', label: 'YAML 1.2 (merge)', ext: 'yaml' },
    ],
  },
  {
    id: 'toml',
    label: 'TOML',
    specs: [
      { id: 'toml1.1', label: 'TOML 1.1', ext: 'toml' },
      { id: 'toml1.0', label: 'TOML 1.0', ext: 'toml' },
    ],
  },
  {
    id: 'dsv',
    label: 'DSV',
    specs: [
      { id: 'csv', label: 'CSV', ext: 'csv' },
      { id: 'tsv', label: 'TSV', ext: 'tsv' },
      { id: 'plain', label: 'Plain DSV', ext: 'dsv' },
    ],
  },
  {
    id: 'sheet',
    label: 'Sheet',
    specs: [
      { id: 'xlsx', label: 'Excel (XLSX)', ext: 'xlsx', isBinary: true },
      { id: 'ods', label: 'ODS', ext: 'ods', isBinary: true },
    ],
  },
  {
    id: 'columnar',
    label: 'Columnar',
    specs: [
      { id: 'parquet', label: 'Parquet', ext: 'parquet', isBinary: true },
      { id: 'arrow', label: 'Arrow IPC', ext: 'arrow', isBinary: true },
      { id: 'arrow:stream', label: 'Arrow Stream', ext: 'arrows', isBinary: true },
    ],
  },
  {
    id: 'markup',
    label: 'Markup',
    specs: [
      { id: 'xml', label: 'XML', ext: 'xml' },
      { id: 'html', label: 'HTML5', ext: 'html' },
      { id: 'html:fragment', label: 'HTML Fragment', ext: 'html' },
    ],
  },
  {
    id: 'binary',
    label: 'Binary',
    specs: [
      { id: 'cbor', label: 'CBOR', ext: 'cbor', isBinary: true },
      { id: 'cbor:preferred', label: 'CBOR (preferred)', ext: 'cbor', isBinary: true },
      { id: 'cbor:deterministic', label: 'CBOR (deterministic)', ext: 'cbor', isBinary: true },
      { id: 'cbor:length-first', label: 'CBOR (length-first)', ext: 'cbor', isBinary: true },
      { id: 'msgpack', label: 'MessagePack', ext: 'msgpack', isBinary: true },
      { id: 'msgpack:compact', label: 'MsgPack (compact)', ext: 'msgpack', isBinary: true },
    ],
  },
  {
    id: 'config',
    label: 'Config',
    specs: [
      { id: 'dotenv', label: 'dotenv', ext: 'env' },
      { id: 'ini', label: 'INI', ext: 'ini' },
      { id: 'hcl', label: 'HCL', ext: 'hcl' },
    ],
  },
];

export const ALL_SPECS: SpecMeta[] = FORMAT_GROUPS.flatMap((g) => g.specs);

export const QUICK_PREVIEW_FORMATS: SpecMeta[] = [
  { id: 'json', label: 'JSON', ext: 'json' },
  { id: 'json5', label: 'JSON5', ext: 'json5' },
  { id: 'ndjson', label: 'NDJSON', ext: 'ndjson' },
  { id: 'yaml', label: 'YAML', ext: 'yaml' },
  { id: 'toml1.1', label: 'TOML', ext: 'toml' },
  { id: 'csv', label: 'CSV', ext: 'csv' },
  { id: 'tsv', label: 'TSV', ext: 'tsv' },
  { id: 'plain', label: 'Plain DSV', ext: 'dsv' },
  { id: 'xml', label: 'XML', ext: 'xml' },
  { id: 'html', label: 'HTML', ext: 'html' },
  { id: 'dotenv', label: 'dotenv', ext: 'env' },
  { id: 'ini', label: 'INI', ext: 'ini' },
  { id: 'hcl', label: 'HCL', ext: 'hcl' },
];

export function groupOfSpec(specId: string): FormatGroup {
  return (
    FORMAT_GROUPS.find((g) => g.specs.some((s) => s.id === specId)) ??
    FORMAT_GROUPS[0]
  );
}

export function specMetaOf(specId: string): SpecMeta | undefined {
  return ALL_SPECS.find((s) => s.id === specId);
}

export function isPrettyIndentSpec(spec: string): boolean {
  return [
    'json',
    'jsonc',
    'json5',
    'yaml',
    'yaml:merge',
    'xml',
    'html',
    'html:fragment',
    'hcl',
  ].includes(spec);
}

export function isFlatIndentSpec(spec: string): boolean {
  return ['toml1.1', 'toml1.0', 'ini'].includes(spec);
}

export function isYamlSpec(spec: string): boolean {
  return spec === 'yaml' || spec === 'yaml:merge';
}

export function isDsvSpec(spec: string): boolean {
  return spec === 'csv' || spec === 'tsv' || spec === 'plain';
}

export function isSheetSpec(spec: string): boolean {
  return spec === 'xlsx' || spec === 'ods';
}

export function supportsSortKeys(spec: string): boolean {
  return spec !== 'xml' && spec !== 'html' && spec !== 'html:fragment';
}

export function supportsAscii(spec: string): boolean {
  return [
    'json',
    'jsonc',
    'json5',
    'ndjson',
    'json-seq',
    'yaml',
    'yaml:merge',
    'toml1.1',
    'toml1.0',
    'xml',
    'html',
    'html:fragment',
    'dotenv',
    'ini',
    'hcl',
  ].includes(spec);
}

export function sourceSupportsInfer(fmt: string): boolean {
  return ['csv', 'tsv', 'plain', 'xml', 'html', 'html:fragment'].includes(
    fmt.split(':')[0].toLowerCase(),
  );
}

export function defaultInferForSource(fmt: string): boolean {
  const base = fmt.split(':')[0].toLowerCase();
  return base === 'csv' || base === 'tsv';
}

const BADGE_STYLES: Record<string, string> = {
  xlsx: 'bg-success-container/90 text-on-success-container border-success/35',
  xlsm: 'bg-success-container/90 text-on-success-container border-success/35',
  ods: 'bg-success-container/90 text-on-success-container border-success/35',
  csv: 'bg-primary-container/90 text-on-primary-container border-primary/35',
  tsv: 'bg-primary-container/90 text-on-primary-container border-primary/35',
  parquet: 'bg-primary-container/75 text-primary border-primary/35',
  arrow: 'bg-primary-container/75 text-primary border-primary/35',
  json: 'bg-warning-container/90 text-on-warning-container border-warning/35',
  jsonc: 'bg-warning-container/90 text-on-warning-container border-warning/35',
  json5: 'bg-warning-container/90 text-on-warning-container border-warning/35',
  ndjson: 'bg-warning-container/80 text-on-warning-container border-warning/30',
  yaml: 'bg-secondary-container/90 text-on-secondary-container border-secondary/35',
  toml: 'bg-warning-container/75 text-warning border-warning/35',
  hcl: 'bg-secondary-container/80 text-on-secondary-container border-secondary/35',
  xml: 'bg-error-container/80 text-on-error-container border-error/35',
  html: 'bg-error-container/90 text-on-error-container border-error/35',
  cbor: 'bg-secondary-container/90 text-secondary border-secondary/35',
  msgpack: 'bg-secondary-container/90 text-secondary border-secondary/35',
  ini: 'bg-surface-container-high text-on-surface-variant border-outline-variant',
  dotenv: 'bg-surface-container-high text-on-surface-variant border-outline-variant',
  plain: 'bg-surface-container-high text-on-surface-variant border-outline-variant',
};

const DOT_COLORS: Record<string, string> = {
  xlsx: '#34D399',
  xlsm: '#34D399',
  ods: '#34D399',
  csv: '#04F2F6',
  tsv: '#22D3EE',
  parquet: '#38BDF8',
  arrow: '#0EA5E9',
  json: '#FBBF24',
  jsonc: '#F59E0B',
  json5: '#F59E0B',
  ndjson: '#FBBF24',
  yaml: '#818CF8',
  toml: '#FB923C',
  hcl: '#A78BFA',
  xml: '#FB7185',
  html: '#F43F5E',
  cbor: '#C084FC',
  msgpack: '#A855F7',
  ini: '#94A3B8',
  dotenv: '#64748B',
  plain: '#94A3B8',
};

export function formatBadgeClass(fmt: string): string {
  const base = fmt.split(':')[0].toLowerCase();
  return (
    BADGE_STYLES[base] ??
    'bg-surface-container-high text-on-surface-variant border-outline-variant'
  );
}

export function formatDotColor(fmt: string): string {
  const base = fmt.split(':')[0].toLowerCase();
  return DOT_COLORS[base] ?? '#94A3B8';
}

export function formatLabel(fmt: string): string {
  return fmt.split(':')[0].toUpperCase();
}

export function suggestSaveFilename(sourcePath: string, targetSpec: string): string {
  const meta = specMetaOf(targetSpec);
  const ext = meta?.ext ?? targetSpec.split(':')[0];
  const lastSlash = sourcePath.lastIndexOf('/');
  const dir = lastSlash >= 0 ? sourcePath.slice(0, lastSlash + 1) : '';
  const name = lastSlash >= 0 ? sourcePath.slice(lastSlash + 1) : sourcePath;
  const stem = name.replace(/\.[^.]+$/, '') || 'output';
  return `${dir}${stem}.${ext}`;
}

export function downloadConvertResponse(
  res: ConvertResponse,
  filename: string,
): void {
  let blob: Blob;
  if (res.is_binary && res.base64) {
    const bin = atob(res.base64);
    const arr = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i += 1) arr[i] = bin.charCodeAt(i);
    blob = new Blob([arr], { type: 'application/octet-stream' });
  } else {
    blob = new Blob([res.content ?? ''], {
      type: 'text/plain;charset=utf-8',
    });
  }
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = filename;
  a.click();
  window.setTimeout(() => URL.revokeObjectURL(url), 1000);
}

export function downloadTextFile(text: string, filename: string): void {
  const blob = new Blob([text], { type: 'text/plain;charset=utf-8' });
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = filename;
  a.click();
  window.setTimeout(() => URL.revokeObjectURL(url), 1000);
}

/** Identify schema definition files by path/extension. */
export function isSchemaFile(path: string): boolean {
  const l = path.toLowerCase();
  return (
    l.includes('schema') ||
    l.endsWith('.xsd') ||
    l.endsWith('.dtd') ||
    l.endsWith('.sql') ||
    l.endsWith('.ddl')
  );
}

const GLOB_CACHE_MAX = 200;
const globCache = new Map<string, (path: string) => boolean>();

/** Memoized glob compiler (*, **, ?) for Exposure Rule previews & matching. */
export function compileGlob(pattern: string): (path: string) => boolean {
  const trimmed = pattern.trim();
  if (!trimmed) return () => false;

  // Collapse repeated '*' (*** -> **) and repeated '**/' to avoid catastrophic regex backtracking
  const normalized = trimmed
    .replace(/\*{3,}/g, '**')
    .replace(/(?:\*\*\/)+/g, '**/')
    .replace(/(?:\*\*\/)+\*\*/g, '**');

  if (normalized === '*' || normalized === '**' || normalized === '**/*') {
    return () => true;
  }

  const cached = globCache.get(normalized);
  if (cached) {
    // Refresh LRU order
    globCache.delete(normalized);
    globCache.set(normalized, cached);
    return cached;
  }

  let re = '^';
  let i = 0;
  while (i < normalized.length) {
    const ch = normalized[i];
    if (ch === '*') {
      if (normalized[i + 1] === '*') {
        if (normalized[i + 2] === '/') {
          re += '(?:.*/)?';
          i += 3;
          continue;
        }
        re += '.*';
        i += 2;
        continue;
      }
      re += '[^/]*';
      i += 1;
    } else if (ch === '?') {
      re += '[^/]';
      i += 1;
    } else if ('\\^$.|+()[]{}'.includes(ch)) {
      re += `\\${ch}`;
      i += 1;
    } else {
      re += ch;
      i += 1;
    }
  }
  re += '$';

  let matcher: (path: string) => boolean;
  try {
    const compiled = new RegExp(re);
    matcher = (path: string) => compiled.test(path);
  } catch {
    matcher = () => false;
  }

  if (globCache.size >= GLOB_CACHE_MAX) {
    const oldest = globCache.keys().next().value;
    if (oldest !== undefined) globCache.delete(oldest);
  }
  globCache.set(normalized, matcher);
  return matcher;
}

/** Lightweight glob matcher (*, **, ?) for live Exposure Rule file previews. */
export function globMatch(pattern: string, path: string): boolean {
  return compileGlob(pattern)(path);
}

export interface CodeToken {
  text: string;
  cls: string;
}

const MAX_TOKENIZE_LINE_LEN = 4000;

/** O(1) whitespace scan from startIdx to check if the next non-ws char is ':'. */
function isFollowedByColon(line: string, startIdx: number): boolean {
  let k = startIdx;
  const len = line.length;
  while (k < len) {
    const code = line.charCodeAt(k);
    if (code === 32 || code === 9 || code === 10 || code === 13) {
      k += 1;
      continue;
    }
    return code === 58; // ':'
  }
  return false;
}

/** Lightweight, zero-dependency O(N) syntax tokenizer for monospace file preview lines. */
export function tokenizeCodeLine(line: string, fmt: string): CodeToken[] {
  if (!line || line.length > MAX_TOKENIZE_LINE_LEN) {
    return [{ text: line, cls: 'text-on-surface' }];
  }
  const base = fmt.split(':')[0].toLowerCase();

  // Comments for YAML, TOML, INI, dotenv, HCL
  if (
    ['yaml', 'toml', 'toml1.1', 'toml1.0', 'ini', 'dotenv', 'hcl'].includes(
      base,
    ) &&
    /^\s*[#;]/.test(line)
  ) {
    return [{ text: line, cls: 'text-outline italic' }];
  }
  if (['jsonc', 'json5', 'hcl'].includes(base) && /^\s*\/\//.test(line)) {
    return [{ text: line, cls: 'text-outline italic' }];
  }

  // XML / HTML tags
  if (base === 'xml' || base === 'html') {
    const parts: CodeToken[] = [];
    const regex = /(<\/?[\w:-]+|\/?>|[\w:-]+(?==)|"[^"]*"|'[^']*'|<!--.*?-->)/g;
    let last = 0;
    let m: RegExpExecArray | null;
    while ((m = regex.exec(line)) !== null) {
      if (m.index > last) {
        parts.push({ text: line.slice(last, m.index), cls: 'text-on-surface' });
      }
      const tok = m[0];
      if (tok.startsWith('<!--')) {
        parts.push({ text: tok, cls: 'text-outline italic' });
      } else if (tok.startsWith('<') || tok === '>' || tok === '/>') {
        parts.push({ text: tok, cls: 'text-primary' });
      } else if (tok.startsWith('"') || tok.startsWith("'")) {
        parts.push({ text: tok, cls: 'text-success' });
      } else {
        parts.push({ text: tok, cls: 'text-secondary' });
      }
      last = regex.lastIndex;
    }
    if (last < line.length) {
      parts.push({ text: line.slice(last), cls: 'text-on-surface' });
    }
    return parts;
  }

  // TOML / INI section headers
  if (['toml', 'toml1.1', 'toml1.0', 'ini'].includes(base) && /^\s*\[.*\]\s*$/.test(line)) {
    return [{ text: line, cls: 'text-secondary font-semibold' }];
  }

  // YAML key: value
  if (base === 'yaml') {
    const m = /^(\s*(?:-\s+)?)([^:#\s][^:#]*?)(:)(\s*)(.*)$/.exec(line);
    if (m) {
      const [, indent, key, colon, space, val] = m;
      const tokens: CodeToken[] = [];
      if (indent) tokens.push({ text: indent, cls: 'text-outline' });
      tokens.push({ text: key, cls: 'text-primary' });
      tokens.push({ text: colon + space, cls: 'text-outline' });
      if (val) {
        tokens.push(...tokenizeScalar(val));
      }
      return tokens;
    }
  }

  // TOML / dotenv / INI key = value
  if (['toml', 'toml1.1', 'toml1.0', 'dotenv', 'ini', 'hcl'].includes(base)) {
    const m = /^(\s*)([^=\s#][^=]*?)(\s*=\s*)(.*)$/.exec(line);
    if (m) {
      const [, indent, key, eq, val] = m;
      return [
        ...(indent ? [{ text: indent, cls: 'text-on-surface' }] : []),
        { text: key, cls: 'text-primary' },
        { text: eq, cls: 'text-outline' },
        ...tokenizeScalar(val),
      ];
    }
  }

  // JSON / JSONC / JSON5 / NDJSON (strictly O(N) via charCode colon lookahead)
  if (['json', 'jsonc', 'json5', 'ndjson', 'json-seq'].includes(base)) {
    const parts: CodeToken[] = [];
    const regex =
      /("(?:\\.|[^"\\])*"|\b(?:true|false|null)\b|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)/g;
    let last = 0;
    let m: RegExpExecArray | null;
    while ((m = regex.exec(line)) !== null) {
      if (m.index > last) {
        parts.push({ text: line.slice(last, m.index), cls: 'text-outline' });
      }
      const tok = m[0];
      if (tok.charCodeAt(0) === 34) {
        parts.push({
          text: tok,
          cls: isFollowedByColon(line, regex.lastIndex)
            ? 'text-primary'
            : 'text-success',
        });
      } else if (tok === 'true' || tok === 'false') {
        parts.push({ text: tok, cls: 'text-secondary' });
      } else if (tok === 'null') {
        parts.push({ text: tok, cls: 'text-outline italic' });
      } else {
        parts.push({ text: tok, cls: 'text-warning' });
      }
      last = regex.lastIndex;
    }
    if (last < line.length) {
      parts.push({ text: line.slice(last), cls: 'text-outline' });
    }
    return parts;
  }

  return [{ text: line, cls: 'text-on-surface' }];
}

function tokenizeScalar(val: string): CodeToken[] {
  const trimmed = val.trim();
  if (/^(true|false)$/i.test(trimmed)) {
    return [{ text: val, cls: 'text-secondary' }];
  }
  if (/^(null|~)$/i.test(trimmed)) {
    return [{ text: val, cls: 'text-outline italic' }];
  }
  if (/^-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?$/.test(trimmed)) {
    return [{ text: val, cls: 'text-warning' }];
  }
  if (
    (trimmed.startsWith('"') && trimmed.endsWith('"')) ||
    (trimmed.startsWith("'") && trimmed.endsWith("'"))
  ) {
    return [{ text: val, cls: 'text-success' }];
  }
  return [{ text: val, cls: 'text-on-surface' }];
}
