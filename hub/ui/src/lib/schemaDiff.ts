import { escapeJsonPointer } from '../api';

export interface SchemaDiffChange {
  id: string;
  severity: 'breaking' | 'non_breaking' | 'info';
  pointer: string;
  title: string;
  detail: string;
  before?: string;
  after?: string;
}

function isPlainObject(v: unknown): v is Record<string, unknown> {
  return v !== null && typeof v === 'object' && !Array.isArray(v);
}

/** Deep JSON Schema structural diff engine (Breaking vs Non-Breaking vs Info). */
export function computeJsonSchemaDiff(
  base: Record<string, unknown>,
  cand: Record<string, unknown>,
  pointer = '',
): SchemaDiffChange[] {
  const changes: SchemaDiffChange[] = [];
  const ptrLabel = pointer || '/';
  let seq = 0;
  const push = (
    severity: SchemaDiffChange['severity'],
    p: string,
    title: string,
    detail: string,
    before?: unknown,
    after?: unknown,
  ) => {
    changes.push({
      id: `${p}:${seq++}:${title}`,
      severity,
      pointer: p || '/',
      title,
      detail,
      before: before !== undefined ? JSON.stringify(before) : undefined,
      after: after !== undefined ? JSON.stringify(after) : undefined,
    });
  };

  // 1. Type comparison
  const toTypeSet = (t: unknown): Set<string> => {
    if (typeof t === 'string') return new Set([t]);
    if (Array.isArray(t)) {
      return new Set(t.filter((x): x is string => typeof x === 'string'));
    }
    return new Set();
  };
  const baseTypes = toTypeSet(base.type);
  const candTypes = toTypeSet(cand.type);
  if (baseTypes.size > 0 || candTypes.size > 0) {
    const removed = Array.from(baseTypes).filter((t) => !candTypes.has(t));
    const added = Array.from(candTypes).filter((t) => !baseTypes.has(t));
    if (removed.length > 0) {
      push(
        'breaking',
        ptrLabel,
        'Allowed type narrowed or changed',
        `Removed type(s): ${removed.join(', ')}${added.length ? `; added: ${added.join(', ')}` : ''}`,
        base.type,
        cand.type,
      );
    } else if (added.length > 0 && baseTypes.size > 0) {
      push(
        'non_breaking',
        ptrLabel,
        'Allowed type widened',
        `Added permitted type(s): ${added.join(', ')}`,
        base.type,
        cand.type,
      );
    } else if (baseTypes.size === 0 && candTypes.size > 0) {
      push(
        'breaking',
        ptrLabel,
        'Type constraint introduced',
        `Restricted previously untyped node to ${Array.from(candTypes).join(' | ')}`,
        'any',
        cand.type,
      );
    }
  }

  // 2. Required fields
  const baseReq = new Set(
    Array.isArray(base.required)
      ? base.required.filter((x): x is string => typeof x === 'string')
      : [],
  );
  const candReq = new Set(
    Array.isArray(cand.required)
      ? cand.required.filter((x): x is string => typeof x === 'string')
      : [],
  );
  for (const r of candReq) {
    if (!baseReq.has(r)) {
      push(
        'breaking',
        `${pointer}/${escapeJsonPointer(r)}`,
        'New required field',
        `Property "${r}" is now required.`,
        'optional',
        'required',
      );
    }
  }
  for (const r of baseReq) {
    if (!candReq.has(r)) {
      push(
        'non_breaking',
        `${pointer}/${escapeJsonPointer(r)}`,
        'Required field relaxed',
        `Property "${r}" is no longer required.`,
        'required',
        'optional',
      );
    }
  }

  // 3. additionalProperties
  if (base.additionalProperties !== cand.additionalProperties) {
    if (
      cand.additionalProperties === false &&
      base.additionalProperties !== false
    ) {
      push(
        'breaking',
        ptrLabel,
        'Additional properties disallowed',
        'additionalProperties changed to false — extra keys will now fail validation.',
        base.additionalProperties ?? true,
        false,
      );
    } else if (
      base.additionalProperties === false &&
      cand.additionalProperties !== false
    ) {
      push(
        'non_breaking',
        ptrLabel,
        'Additional properties allowed',
        'Relaxed additionalProperties restriction.',
        false,
        cand.additionalProperties ?? true,
      );
    }
  }

  // 4. Enum comparison
  if (Array.isArray(base.enum) || Array.isArray(cand.enum)) {
    const bArr = Array.isArray(base.enum)
      ? base.enum.map((v) => JSON.stringify(v))
      : null;
    const cArr = Array.isArray(cand.enum)
      ? cand.enum.map((v) => JSON.stringify(v))
      : null;
    if (!bArr && cArr) {
      push(
        'breaking',
        ptrLabel,
        'Enum constraint added',
        `Restricted values to ${cArr.length} enum option(s).`,
        'unrestricted',
        cand.enum,
      );
    } else if (bArr && !cArr) {
      push(
        'non_breaking',
        ptrLabel,
        'Enum constraint removed',
        'Previously restricted enum is now open.',
        base.enum,
        'unrestricted',
      );
    } else if (bArr && cArr) {
      const removed = bArr.filter((v) => !cArr.includes(v));
      const added = cArr.filter((v) => !bArr.includes(v));
      if (removed.length > 0) {
        push(
          'breaking',
          ptrLabel,
          'Enum values removed',
          `Removed allowed value(s): ${removed.join(', ')}`,
          base.enum,
          cand.enum,
        );
      }
      if (added.length > 0) {
        push(
          'non_breaking',
          ptrLabel,
          'Enum values added',
          `Added allowed value(s): ${added.join(', ')}`,
          base.enum,
          cand.enum,
        );
      }
    }
  }

  // 5. Numeric & string bounds
  const lowerBounds: Array<[string, string]> = [
    ['minimum', 'Minimum value'],
    ['minLength', 'Minimum length'],
    ['minItems', 'Minimum items'],
  ];
  for (const [k, label] of lowerBounds) {
    const bv = typeof base[k] === 'number' ? (base[k] as number) : undefined;
    const cv = typeof cand[k] === 'number' ? (cand[k] as number) : undefined;
    if (bv === cv) continue;
    if (cv !== undefined && (bv === undefined || cv > bv)) {
      push(
        'breaking',
        ptrLabel,
        `${label} tightened`,
        `${k} raised from ${bv ?? 'none'} to ${cv}`,
        bv,
        cv,
      );
    } else if (bv !== undefined && (cv === undefined || cv < bv)) {
      push(
        'non_breaking',
        ptrLabel,
        `${label} relaxed`,
        `${k} lowered from ${bv} to ${cv ?? 'none'}`,
        bv,
        cv,
      );
    }
  }

  const upperBounds: Array<[string, string]> = [
    ['maximum', 'Maximum value'],
    ['maxLength', 'Maximum length'],
    ['maxItems', 'Maximum items'],
  ];
  for (const [k, label] of upperBounds) {
    const bv = typeof base[k] === 'number' ? (base[k] as number) : undefined;
    const cv = typeof cand[k] === 'number' ? (cand[k] as number) : undefined;
    if (bv === cv) continue;
    if (cv !== undefined && (bv === undefined || cv < bv)) {
      push(
        'breaking',
        ptrLabel,
        `${label} tightened`,
        `${k} reduced from ${bv ?? 'none'} to ${cv}`,
        bv,
        cv,
      );
    } else if (bv !== undefined && (cv === undefined || cv > bv)) {
      push(
        'non_breaking',
        ptrLabel,
        `${label} relaxed`,
        `${k} raised from ${bv} to ${cv ?? 'none'}`,
        bv,
        cv,
      );
    }
  }

  // 6. Pattern & format
  for (const k of ['pattern', 'format'] as const) {
    if (base[k] !== cand[k]) {
      if (cand[k] && !base[k]) {
        push(
          'breaking',
          ptrLabel,
          `${k} constraint added`,
          `Added ${k}: ${String(cand[k])}`,
          undefined,
          cand[k],
        );
      } else if (base[k] && !cand[k]) {
        push(
          'non_breaking',
          ptrLabel,
          `${k} constraint removed`,
          `Removed ${k}: ${String(base[k])}`,
          base[k],
          undefined,
        );
      } else {
        push(
          'breaking',
          ptrLabel,
          `${k} constraint changed`,
          `${k} changed from ${String(base[k])} to ${String(cand[k])}`,
          base[k],
          cand[k],
        );
      }
    }
  }

  // 7. Properties recursion (strictly guarded against arrays)
  const bProps = isPlainObject(base.properties) ? base.properties : {};
  const cProps = isPlainObject(cand.properties) ? cand.properties : {};
  const allPropKeys = new Set([
    ...Object.keys(bProps),
    ...Object.keys(cProps),
  ]);
  for (const key of allPropKeys) {
    const childPtr = `${pointer}/properties/${escapeJsonPointer(key)}`;
    const bVal = bProps[key];
    const cVal = cProps[key];
    if (bVal !== undefined && cVal === undefined) {
      push(
        cand.additionalProperties === false ? 'breaking' : 'info',
        childPtr,
        `Property "${key}" removed`,
        cand.additionalProperties === false
          ? `Property "${key}" was removed while additionalProperties is false.`
          : `Property "${key}" removed from schema definition.`,
      );
    } else if (bVal === undefined && cVal !== undefined) {
      push(
        candReq.has(key) ? 'breaking' : 'non_breaking',
        childPtr,
        `Property "${key}" added`,
        candReq.has(key)
          ? `Added new required property "${key}".`
          : `Added optional property "${key}".`,
      );
    } else if (isPlainObject(bVal) && isPlainObject(cVal)) {
      changes.push(...computeJsonSchemaDiff(bVal, cVal, childPtr));
    }
  }

  // 8. Array items recursion
  if (isPlainObject(base.items) && isPlainObject(cand.items)) {
    changes.push(
      ...computeJsonSchemaDiff(base.items, cand.items, `${pointer}/items`),
    );
  }

  // 9. Metadata info (description)
  if (
    base.description !== cand.description &&
    (base.description || cand.description)
  ) {
    push(
      'info',
      ptrLabel,
      'Description updated',
      'Schema documentation text changed.',
      base.description,
      cand.description,
    );
  }

  return changes;
}
