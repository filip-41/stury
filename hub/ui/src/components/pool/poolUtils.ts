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

export function accessBadgeClass(access: AccessLevel): string {
  switch (access) {
    case 'read_write':
      return 'bg-success-container/80 text-on-success-container border-success/35';
    case 'read_only':
      return 'bg-primary-container/80 text-on-primary-container border-primary/35';
    case 'excluded':
      return 'bg-surface-container-high text-on-surface-variant border-outline-variant';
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
