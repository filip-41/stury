import type { SourceKind } from '../types';

export interface ConnectorDescriptor {
  id: SourceKind;
  label: string;
  filterLabel: string;
  kindLabel: string;
  placeholder: string;
  supported: boolean;
  description: string;
}

export const CONNECTOR_REGISTRY: Record<SourceKind, ConnectorDescriptor> = {
  local: {
    id: 'local',
    label: 'Local',
    filterLabel: 'Local',
    kindLabel: 'Local Folder',
    placeholder: '/path/to/folder (e.g. ~/Documents/finance)',
    supported: true,
    description:
      'Mounts a local directory live into your Knowledge Pool under a virtual prefix, indexed immediately and queryable across sources via SQL and MCP.',
  },
  git: {
    id: 'git',
    label: 'Git',
    filterLabel: 'Git',
    kindLabel: 'Git',
    placeholder: 'https://github.com/org/infra.git',
    supported: false,
    description: 'Coming soon — mount remote Git repositories on a branch or ref.',
  },
  s3: {
    id: 's3',
    label: 'Amazon S3',
    filterLabel: 'Object Storage',
    kindLabel: 'Object Storage',
    placeholder: 's3://bucket/prefix/',
    supported: false,
    description:
      'Coming soon — mount S3-compatible object storage buckets and prefixes.',
  },
};

export const CONNECTOR_LIST: ConnectorDescriptor[] = Object.values(
  CONNECTOR_REGISTRY,
);

export type SourceTypeFilter = 'all' | SourceKind;

export const SOURCE_FILTER_TABS: Array<{
  id: SourceTypeFilter;
  label: string;
}> = [
  { id: 'all', label: 'All' },
  ...CONNECTOR_LIST.map((c) => ({ id: c.id, label: c.filterLabel })),
];

export function getConnectorDescriptor(kind: SourceKind): ConnectorDescriptor {
  return CONNECTOR_REGISTRY[kind] ?? CONNECTOR_REGISTRY.local;
}
