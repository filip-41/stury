import type { AccessLevel, ExposureRule } from '../../types';

export type PoolViewId = 'dashboard' | 'sources' | 'files' | 'source_config';

export interface FormatDistributionItem {
  fmt: string;
  count: number;
  bytes: number;
}

export function accessLabel(access: AccessLevel): string {
  switch (access) {
    case 'read_write':
      return 'Read & Write';
    case 'read_only':
      return 'Read-only';
    case 'excluded':
      return 'Excluded';
  }
}

export function accessDotClass(access: AccessLevel): string {
  switch (access) {
    case 'read_write':
      return 'bg-success';
    case 'read_only':
      return 'bg-primary';
    case 'excluded':
      return 'bg-outline';
  }
}

export function ruleSourceKey(rule: ExposureRule): string {
  if (
    rule.source_id !== undefined &&
    rule.source_id !== null &&
    rule.source_id !== ''
  ) {
    return rule.source_id;
  }
  return rule.source || '*';
}
