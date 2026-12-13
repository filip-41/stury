import {
  FolderOpen,
  Network,
  Radio,
  Terminal,
  Workflow,
  type LucideIcon,
} from 'lucide-react';

export type NavSection = 'pool' | 'explorer' | 'query' | 'schema' | 'mcp';

export interface SectionMeta {
  id: NavSection;
  label: string;
  shortLabel: string;
  description: string;
  icon: LucideIcon;
}

export const SECTIONS: SectionMeta[] = [
  {
    id: 'pool',
    label: 'Knowledge Pool',
    shortLabel: 'Pool',
    description: 'Dashboard, Sources & Indexed Files',
    icon: Network,
  },
  {
    id: 'explorer',
    label: 'Workspace Files',
    shortLabel: 'Files',
    description: 'Native · Table · Preview · Convert',
    icon: FolderOpen,
  },
  {
    id: 'query',
    label: 'Query Workbench',
    shortLabel: 'Query',
    description: 'SQL · jq · JSONPath · XPath · CSS',
    icon: Terminal,
  },
  {
    id: 'schema',
    label: 'Schemas',
    shortLabel: 'Schemas',
    description: 'Validate · Infer · Diff',
    icon: Workflow,
  },
  {
    id: 'mcp',
    label: 'MCP',
    shortLabel: 'MCP',
    description: 'Gateway, Tools & Agent Activity',
    icon: Radio,
  },
];
